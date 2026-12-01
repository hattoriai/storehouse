defmodule Storehouse do
  @moduledoc """
  Files for Phoenix: a file checked by its bytes (`Storehouse.Check`),
  stored under a new, safe key through a store of the app's
  (`Storehouse.Adapter`: the local disk, S3, …), and served safely
  (`Storehouse.Local.Plug`).

      {:ok, file} = Storehouse.store("priv/seeds/palette.png")
      file.url
      #=> "/uploads/2026/10/0b6…-palette.png"

  `store/2` gives a `Storehouse.File`, which the app keeps (its key, URL,
  name, type, size, and an image's width and height). A LiveView upload
  goes the same way, with `Storehouse.Live.consume/3`; a file at an
  address of a host the app allows, with `fetch/2`.

  ## The store

      config :storehouse, adapter: Storehouse.Local
      config :storehouse, Storehouse.Local, root: "/var/lib/my_app/uploads"

  `Storehouse.Local` (the default) keeps the files on the local disk;
  `Storehouse.S3` keeps them in S3 or a store that speaks its API, and an
  app can write its own adapter for another store (see
  `Storehouse.Adapter`). Each call takes `adapter:` too.

  ## Keys

  A key is a relative path with segments of ASCII letters, digits, `.`,
  `-` and `_`, separated by `/`. A segment is never `.` or `..`. `key/2`
  makes a new key in the form `yyyy/mm/<uuid>-<safe name><extension>`.
  The extension comes from the checked content type
  (`Storehouse.Check.extension/1`), never from the client's file name, so
  a key never ends in `.html` or `.svg`. An adapter refuses a key that
  `valid_key?/1` refuses.

  ## Telemetry

  Storehouse emits `:telemetry` spans, each a `:start`, then a `:stop`
  (or an `:exception`) event, with the `:duration` of the work:

    * `[:storehouse, :store, ...]` - `store/2`, with `:name` and
      `:adapter`;
    * `[:storehouse, :fetch, ...]` - `fetch/2`, with `:url` (without its
      query) and `:adapter` (its `store/2` has a span of its own);
    * `[:storehouse, :presign_upload, ...]` - `presign_upload/4`, with
      `:name`, `:content_type`, `:bytes` and `:adapter`;
    * `[:storehouse, :verify_upload, ...]` - `verify_upload/2`, with
      `:key` and `:adapter`;
    * `[:storehouse, :delete, ...]` - `delete/2`, with `:key` and
      `:adapter`;
    * `[:storehouse, :promote, ...]` - `promote/2`, with `:key` (the
      temporary one) and `:adapter`;
    * `[:storehouse, :head, ...]`, `[:storehouse, :read, ...]` and
      `[:storehouse, :download, ...]` - `head/2`, `read/2` and
      `download/3`, with `:key` and `:adapter`;
    * `[:storehouse, :stream, ...]` - `stream/2`, with `:key` and
      `:adapter`: the stream's opening, not its reading.

  The `:stop` event's metadata has the outcome: `result: :ok` with the
  `:file` (or the `:key`), or `result: :error` with the `:reason` (a file
  refused: `:not_accepted`, `:too_large`, `:not_allowed`; a store's
  error). For example, to count the files refused:

      :telemetry.attach("storehouse-refused", [:storehouse, :store, :stop], &MyApp.Metrics.file/4, nil)
  """

  require Logger

  alias Storehouse.{Check, Jobs}

  @max_name 100
  @max_display_name 200
  @max_key 255
  @max_redirects 3
  @segment ~r/\A[A-Za-z0-9._\-]+\z/

  @doc """
  Returns the configured adapter (`config :storehouse, adapter:`), by
  default `Storehouse.Local`.
  """
  @spec adapter() :: module()
  def adapter, do: Application.get_env(:storehouse, :adapter, Storehouse.Local)

  @doc """
  The stores by name: `config :storehouse, stores:`, and the default
  store (`adapter/0`) as `"default"` unless the list names it.

      config :storehouse, stores: [videos: MyApp.Bunny, files: MyApp.S3]

  A file records the name of the store it went to (`Storehouse.File`'s
  `:store`), not its module: a module renamed, or another put in its
  place, changes this list and not the records. A store left out of the
  list is used as before, and its files record no store.
  """
  @spec stores() :: %{String.t() => module()}
  def stores do
    listed =
      Map.new(Application.get_env(:storehouse, :stores, []), fn {name, module} ->
        {to_string(name), module}
      end)

    default = adapter()

    if default in Map.values(listed) or Map.has_key?(listed, "default"),
      do: listed,
      else: Map.put(listed, "default", default)
  end

  @doc """
  The name of a store (`stores/0`), or `nil` for a module the list leaves
  out. A name gives itself back, when it is one.
  """
  @spec store_name(module() | String.t() | atom()) :: String.t() | nil
  def store_name(store) do
    stores = stores()

    cond do
      Map.has_key?(stores, to_string(store)) ->
        to_string(store)

      is_atom(store) ->
        Enum.find_value(stores, fn {name, module} -> module == store && name end)

      true ->
        nil
    end
  end

  @doc """
  The module of a store's name (`stores/0`): `{:ok, module}`, or `:error`
  for a name the list does not have. A store module's own name, as a
  library of files kept it before stores had names (`"MyApp.Media"`),
  gives that module, listed or not.
  """
  @spec fetch_store(String.t() | atom()) :: {:ok, module()} | :error
  def fetch_store(name) when is_atom(name) and not is_nil(name), do: fetch_store(to_string(name))

  def fetch_store(name) when is_binary(name) do
    stores = stores()

    case Map.fetch(stores, name) do
      {:ok, module} ->
        {:ok, module}

      :error ->
        Enum.find_value(stores, fn entry -> module_named(entry, name) end) || store_module(name)
    end
  end

  def fetch_store(_name), do: :error

  defp module_named({_name, module}, name),
    do: (inspect(module) == name or Atom.to_string(module) == name) && {:ok, module}

  # A store module of this app by its name: never a new atom.
  defp store_module(name) do
    with {:ok, module} <- Storehouse.Job.module(name),
         true <- Storehouse.Adapter in behaviours(module) do
      {:ok, module}
    else
      _other -> :error
    end
  end

  defp behaviours(module),
    do: module.module_info(:attributes) |> Keyword.get_values(:behaviour) |> List.flatten()

  @doc false
  # The store of a call: its `:store` (a name), its `:adapter` (a module),
  # or the default.
  @spec adapter(keyword()) :: module()
  def adapter(opts) do
    case Keyword.fetch(opts, :store) do
      {:ok, name} when not is_nil(name) -> store!(name)
      _none -> Keyword.get_lazy(opts, :adapter, &adapter/0)
    end
  end

  @doc false
  # The module of a store, given by name or as a module.
  @spec store!(String.t() | atom()) :: module()
  def store!(store) do
    case fetch_store(store) do
      {:ok, module} ->
        module

      :error when is_atom(store) ->
        if Code.ensure_loaded?(store), do: store, else: unknown_store!(store)

      :error ->
        unknown_store!(store)
    end
  end

  defp unknown_store!(store) do
    raise ArgumentError,
          "no store #{inspect(store)}: give it a name in `config :storehouse, stores:` " <>
            "(#{stores() |> Map.keys() |> Enum.sort() |> Enum.map_join(", ", &inspect/1)})"
  end

  @doc """
  Checks the file at `path` and stores it under a new key, through the
  adapter. The file at `path` is left where it is.

  The file's type is the one its bytes prove (`Storehouse.Check`): a file
  that is not of a passive type is stored as `application/octet-stream`,
  with a key that ends in `.bin`, unless `:accept` refuses it. When the
  adapter stores the file but gives a URL that is not safe to show
  (`safe_url?/1`), the stored file is deleted.

  ## Options

    * `:name` - the file's name, for its key and for display. The default
      is the base name of `path`.
    * `:content_type` - the claimed type, as a browser sends it. The
      default is the type of the name's extension. Only the bytes make an
      image an image.
    * `:accept` - the checked types to take, a list; another gives
      `{:error, :not_accepted}`. The default takes every one.
    * `:max_bytes`, `:max_pixels` - as `Storehouse.Check.describe/3`'s.
    * `:min_width`, `:min_height`, `:max_width`, `:max_height`,
      `:aspect_ratio` - an image's sides and shape, as
      `Storehouse.Check.describe/3`'s: an image that misses them gives
      `{:error, :too_small}`, `{:error, :too_large}` or
      `{:error, :wrong_aspect_ratio}`, and is not stored.
    * `:adapter` - the store. The default is `adapter/0`.
    * `:key` - a function of the name and the checked content type that
      gives the key. The default is `&key/2`.
    * `:owner` - whose file it is, for an app whose files belong to
      someone (an account, a workspace): its key is put under the owner's
      prefix, `"<owner>/…"` (`owner_key/2`). A string of key segments
      (`"accounts/42"`) or an integer.
    * `:room` - how many bytes the owner may still store: a larger file
      gives `{:error, :storage_full}`, and is not stored. The default is
      no limit.
    * `:existing` - a function of a checksum (`checksum/1`'s, Base64)
      that gives the file the app has already with it, or `nil`: the same
      file stored again is then that file, `{:existing, file}`, and nothing
      is stored. With `:owner`, a file of another owner is never given
      back. See "The same file again" in the Stores guide.
    * `:analyze` - analysis steps (`Storehouse.Analyzer`) to run once the
      file is stored, from `path`, with no download: the file comes with
      their results. A step that fails keeps why, and the file is stored
      either way. For work out of the request, `analyze_later/3`.
    * `:metadata` - the file's own (`Storehouse.Metadata`): a caption, a
      credit. Metadata that JSON cannot hold gives
      `{:error, {:invalid_metadata, path}}`, and nothing is stored.
    * `:cache` - `true` stores the file under the temporary prefix
      (`cache_prefix/0`), until `promote/2` makes it permanent: an upload
      of a form that may never be saved.
    * `:expires_in` - seconds after which the file is deleted: an export,
      a report, a PDF to download for a week. Its key is an expiring one
      (`expiring_key/2`): a bucket's lifecycle rule deletes it, or
      `Storehouse.Sweeper` does, and `signed_url/2` never signs it past
      then. Not with `:cache`.
    * `:cache_control` - the `Cache-Control` the store serves the file
      with, in place of its own (`Storehouse.S3`'s `:cache_control`).
    * `:preview` - a function of the stored file and `path` that gives
      the URL of a smaller image of it (a thumbnail, a PDF's first page, a
      video's poster), or `nil`. It runs while `path` is still there; the
      app renders and stores the image. A result that is not a safe URL,
      or an exception, gives none and logs a warning.
  """
  @spec store(Path.t(), keyword()) ::
          {:ok, Storehouse.File.t()} | {:existing, Storehouse.File.t()} | {:error, term()}
  def store(path, opts \\ []) when is_binary(path) do
    name = clean_name(Keyword.get_lazy(opts, :name, fn -> Path.basename(path) end))
    adapter = adapter(opts)

    with {:ok, file} <-
           span(:store, %{name: name, adapter: adapter}, fn ->
             do_store(path, name, adapter, opts)
           end) do
      Storehouse.Notify.notify(:stored, %{file: file}, opts)
      analyze_stored(file, path, adapter, opts)
    end
  end

  @doc """
  Checks `bytes`, a file held in memory, and stores it, as `store/2` does
  a file on the disk: an image an API was sent as base64, an email's
  attachment, a file the app made. It takes `store/2`'s options, and
  gives what it gives.

      {:ok, file} = Storehouse.store_bytes(png, name: "chart.png")

  The bytes are written to a temporary file (`tmp_dir/0`) for the check
  and the store, deleted once it is done; bytes past `:max_bytes` give
  `{:error, :too_large}` before any is written.

    * `:name` - the file's name, for display; its key's extension is the
      checked type's. The default is `"file"`.
  """
  @spec store_bytes(binary(), keyword()) ::
          {:ok, Storehouse.File.t()} | {:existing, Storehouse.File.t()} | {:error, term()}
  def store_bytes(bytes, opts \\ []) when is_binary(bytes) do
    with :ok <- within(byte_size(bytes), opts[:max_bytes]) do
      path = tmp_path("bytes")

      try do
        File.write!(path, bytes)
        store(path, Keyword.put_new(opts, :name, "file"))
      after
        File.rm(path)
      end
    end
  end

  @doc """
  Checks and stores the file of a data URL, `"data:image/png;base64,…"`:
  an image a client sent in JSON, a canvas's `toDataURL()`. Its type is
  the claim (`:content_type`), and only the bytes make an image an image,
  as for `store/2`. It takes `store_bytes/2`'s options.

      {:ok, file} = Storehouse.store_data_url(params["image"], name: "drawing.png", accept: Storehouse.Check.images())

  A URL that is not a base64 data URL gives
  `{:error, :invalid_data_url}`; one whose bytes would be past
  `:max_bytes` gives `{:error, :too_large}` before it is decoded.
  """
  @spec store_data_url(String.t(), keyword()) ::
          {:ok, Storehouse.File.t()} | {:existing, Storehouse.File.t()} | {:error, term()}
  def store_data_url(url, opts \\ []) when is_binary(url) do
    with {:ok, type, data} <- data_url(url),
         # Four characters of base64 are three bytes.
         :ok <- within(div(byte_size(data), 4) * 3 - padding(data), opts[:max_bytes]),
         {:ok, bytes} <- decode64(data) do
      store_bytes(bytes, Keyword.put_new(opts, :content_type, type))
    end
  end

  # "data:[<type>][;<parameter>...];base64,<data>", its type in lower case.
  defp data_url("data:" <> rest) do
    with [meta, data] <- String.split(rest, ",", parts: 2),
         [type | params] <- String.split(meta, ";"),
         "base64" <- List.last(params) do
      type = if type == "", do: "application/octet-stream", else: String.downcase(type)
      {:ok, type, String.replace(data, ~r/\s/, "")}
    else
      _other -> {:error, :invalid_data_url}
    end
  end

  defp data_url(_url), do: {:error, :invalid_data_url}

  defp padding(data) do
    cond do
      String.ends_with?(data, "==") -> 2
      String.ends_with?(data, "=") -> 1
      true -> 0
    end
  end

  defp decode64(data) do
    case Base.decode64(data) do
      {:ok, bytes} -> {:ok, bytes}
      :error -> {:error, :invalid_data_url}
    end
  end

  defp within(_bytes, nil), do: :ok
  defp within(bytes, max) when bytes <= max, do: :ok
  defp within(_bytes, _max), do: {:error, :too_large}

  defp do_store(path, name, adapter, opts) do
    claim =
      Keyword.get_lazy(opts, :content_type, fn -> Check.content_type(Path.extname(name)) end)

    with {:ok, metadata} <- initial_metadata(opts),
         {:ok, description} <- Check.describe(path, claim, opts),
         :ok <- fits(description.bytes, opts[:room]),
         :ok <- accepted(description.content_type, Keyword.get(opts, :accept)),
         checksum = checksum(path),
         :new <- known(opts, checksum),
         {:ok, key} <- new_key(opts, name, description.content_type),
         meta =
           cache_control(
             %{
               name: name,
               content_type: description.content_type,
               bytes: description.bytes,
               checksum: checksum
             },
             opts
           ),
         {:ok, url} <- put(adapter, key, path, meta) do
      file = %Storehouse.File{
        key: key,
        store: store_name(adapter),
        url: url,
        name: name,
        content_type: description.content_type,
        bytes: description.bytes,
        width: description.width,
        height: description.height,
        checksum: checksum,
        metadata: metadata
      }

      {:ok, preview(file, path, Keyword.get(opts, :preview))}
    end
  end

  # The `Cache-Control` the store keeps with the file, when one is asked.
  defp cache_control(meta, opts) do
    case opts[:cache_control] do
      nil -> meta
      value when is_binary(value) -> Map.put(meta, :cache_control, value)
    end
  end

  # The analysis store/2 is asked for, from the path it stored.
  defp analyze_stored(file, path, adapter, opts) do
    case Keyword.get(opts, :analyze, []) do
      [] -> {:ok, file}
      steps -> analyzed(file, steps, Keyword.merge(opts, path: path, adapter: adapter))
    end
  end

  # The steps, then :analyzed told, when some ran.
  defp analyzed(file, steps, opts) do
    with {:ok, file, ran} <- Storehouse.Analyzer.run(file, steps, opts) do
      if ran != [], do: Storehouse.Notify.notify(:analyzed, %{file: file, steps: ran}, opts)
      {:ok, file}
    end
  end

  # The metadata a new file starts with.
  defp initial_metadata(opts),
    do: Storehouse.Metadata.normalize(Keyword.get(opts, :metadata, %{}))

  defp accepted(_type, nil), do: :ok

  defp accepted(type, accept) when is_list(accept),
    do: if(type in accept, do: :ok, else: {:error, :not_accepted})

  @doc false
  # For an upload straight to the store, whose `:expires_in` is its URL's.
  def new_key_for(opts, name, content_type),
    do: new_key(Keyword.delete(opts, :expires_in), name, content_type)

  # The key of a new file: the `:key` function's, or `key/2`'s; under the
  # temporary prefix with `cache: true`.
  defp new_key(opts, name, content_type) do
    if opts[:cache] && opts[:expires_in],
      do: raise(ArgumentError, "a file is temporary (:cache) or expiring (:expires_in), not both")

    with key when is_binary(key) <- Keyword.get(opts, :key, &key/2).(name, content_type),
         {:ok, key} <- under_owner(key, opts[:owner]) do
      cond do
        opts[:cache] -> {:ok, cache_prefix() <> key}
        expires_in = opts[:expires_in] -> {:ok, expiring_key(key, expires_in)}
        true -> {:ok, key}
      end
    else
      {:error, _reason} = error -> error
      other -> {:error, {:invalid_key, other}}
    end
  end

  defp under_owner(key, nil), do: {:ok, key}

  defp under_owner(key, owner) do
    with {:ok, prefix} <- owner_prefix(owner), do: {:ok, prefix <> "/" <> key}
  end

  defp owner_prefix(owner) when is_integer(owner) and owner >= 0,
    do: {:ok, Integer.to_string(owner)}

  defp owner_prefix(owner) when is_binary(owner) do
    prefix = String.trim(owner, "/")
    if valid_key?(prefix), do: {:ok, prefix}, else: {:error, :invalid_owner}
  end

  defp owner_prefix(_owner), do: {:error, :invalid_owner}

  @doc """
  The key `key` would have under `owner`'s prefix: `"<owner>/<key>"`, as
  `store/2` and `presign_upload/4` make it with `:owner`.

  ## Examples

      iex> Storehouse.owner_key("accounts/42", "2026/10/a.png")
      {:ok, "accounts/42/2026/10/a.png"}

      iex> Storehouse.owner_key("../42", "a.png")
      {:error, :invalid_owner}

  """
  @spec owner_key(String.t() | non_neg_integer(), Storehouse.Adapter.key()) ::
          {:ok, Storehouse.Adapter.key()} | {:error, :invalid_owner}
  def owner_key(owner, key), do: under_owner(key, owner)

  @doc """
  Whether `key` is one of `owner`'s files: under its prefix, as `:owner`
  puts it, temporary (`cache: true`) or permanent. Check a key a browser
  sends back before you take it, so that no one claims another's file.
  `verify_upload/2` and `Storehouse.Ecto.put_file/4` check it with
  `:owner`.

  ## Examples

      iex> Storehouse.owns?("accounts/42", "accounts/42/2026/10/a.png")
      true

      iex> Storehouse.owns?("accounts/42", "accounts/421/2026/10/a.png")
      false

      iex> Storehouse.owns?(42, "cache/42/2026/10/a.png")
      true

      iex> Storehouse.owns?("accounts/42", "accounts/42/../7/a.png")
      false

  """
  @spec owns?(String.t() | non_neg_integer(), Storehouse.Adapter.key()) :: boolean()
  def owns?(owner, key) when is_binary(key) do
    with {:ok, prefix} <- owner_prefix(owner),
         true <- valid_key?(key) do
      key
      |> String.replace_prefix(cache_prefix(), "")
      |> unexpiring()
      |> String.starts_with?(prefix <> "/")
    else
      _not -> false
    end
  end

  def owns?(_owner, _key), do: false

  @doc """
  What `owner`'s files take in the store, counted from the store itself
  (`list/2`): `{:ok, %{bytes: bytes, files: count}}`. A store of many files
  lists them all: an app that keeps its files in records sums them there,
  and this checks it.
  """
  @spec usage(String.t() | non_neg_integer(), keyword()) ::
          {:ok, %{bytes: non_neg_integer(), files: non_neg_integer()}} | {:error, term()}
  def usage(owner, opts \\ []) do
    with {:ok, prefix} <- owner_prefix(owner),
         {:ok, entries} <- list(prefix <> "/", opts) do
      {:ok,
       Enum.reduce(entries, %{bytes: 0, files: 0}, fn entry, acc ->
         %{bytes: acc.bytes + entry.bytes, files: acc.files + 1}
       end)}
    end
  rescue
    error in Storehouse.ReadError -> {:error, error.reason}
  end

  # The file the app has already with this checksum: `{:existing, file}`,
  # never another owner's, or `:new`.
  defp known(opts, checksum) do
    with fun when is_function(fun, 1) <- opts[:existing],
         true <- is_binary(checksum),
         %Storehouse.File{} = file <- fun.(checksum),
         true <- is_nil(opts[:owner]) or owns?(opts[:owner], file.key) do
      {:existing, file}
    else
      _new -> :new
    end
  end

  @doc """
  A SHA-256 as `checksum/1` gives it (Base64), from hex or Base64, as a
  browser may send it: `{:ok, checksum}`, `{:ok, nil}` for none, or
  `{:error, :invalid_checksum}`.

  ## Examples

      iex> Storehouse.claimed_checksum("e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
      {:ok, "47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU="}

      iex> Storehouse.claimed_checksum("not one")
      {:error, :invalid_checksum}

  """
  @spec claimed_checksum(String.t() | nil) ::
          {:ok, String.t() | nil} | {:error, :invalid_checksum}
  def claimed_checksum(nil), do: {:ok, nil}

  def claimed_checksum(checksum) when is_binary(checksum) do
    hex = with 64 <- byte_size(checksum), do: Base.decode16(checksum, case: :mixed)
    base64 = with 44 <- byte_size(checksum), do: Base.decode64(checksum)

    case {hex, base64} do
      {{:ok, <<_::256>> = digest}, _base64} -> {:ok, Base.encode64(digest)}
      {_hex, {:ok, <<_::256>>}} -> {:ok, checksum}
      _neither -> {:error, :invalid_checksum}
    end
  end

  def claimed_checksum(_checksum), do: {:error, :invalid_checksum}

  # A file of `bytes` in the room left: `:storage_full` when it does not fit.
  defp fits(_bytes, nil), do: :ok
  defp fits(_bytes, :infinity), do: :ok
  defp fits(bytes, room) when is_integer(room) and bytes <= room, do: :ok
  defp fits(_bytes, _room), do: {:error, :storage_full}

  @doc """
  The prefix of the keys of temporary files (`cache: true`): `"cache/"`,
  or `config :storehouse, cache_prefix: "tmp/"`. A bucket's lifecycle rule
  deletes what stays there (see the Ecto guide).
  """
  @spec cache_prefix() :: String.t()
  def cache_prefix, do: Application.get_env(:storehouse, :cache_prefix, "cache/")

  @doc """
  The URL of the image a file shows in its place (`Storehouse.Analyzer.Preview`:
  a PDF's first page, a video's frame), once that step ran; else `nil`.
  An image is its own: use its URL, or a variant's.

  Takes `:adapter`, the store of the file.
  """
  @spec preview_url(Storehouse.File.t(), keyword()) :: String.t() | nil
  def preview_url(%Storehouse.File{} = file, opts \\ []) do
    case Storehouse.File.analyzed(file, "preview") do
      %{"key" => key} when is_binary(key) ->
        adapter(opts).url(key)

      _none ->
        nil
    end
  end

  @doc """
  Where Storehouse writes the files it needs on the app's disk for a
  while: a download `fetch/2` cannot stream to the store, a file analyzed
  or rendered (libvips reads files), a copy between stores that cannot
  stream. `config :storehouse, tmp_dir: "/mnt/scratch"` puts them on a
  disk of their own, for large files; the default is the system's
  (`System.tmp_dir!/0`). Each is deleted once it is no longer needed.
  """
  @spec tmp_dir() :: Path.t()
  def tmp_dir, do: Application.get_env(:storehouse, :tmp_dir) || System.tmp_dir!()

  @doc false
  def tmp_path(name) do
    dir = tmp_dir()
    :ok = File.mkdir_p(dir)
    Path.join(dir, "storehouse-#{name}-#{System.unique_integer([:positive])}")
  end

  @doc """
  The prefix of the keys of expiring files (`:expires_in`): `"expiring/"`,
  or `config :storehouse, expiring_prefix: "expires/"`.
  """
  @spec expiring_prefix() :: String.t()
  def expiring_prefix, do: Application.get_env(:storehouse, :expiring_prefix, "expiring/")

  @doc """
  The key of a file that expires in `expires_in` seconds: under
  `expiring_prefix/0`, then the days it is kept (rounded up, for a
  bucket's lifecycle rule of that many days), then when it expires, in
  Unix seconds, then `key`.

      iex> Storehouse.expiring_key("exports/42.zip", 86_400, ~U[2026-10-23 12:00:00Z])
      "expiring/1d/1792843200/exports/42.zip"

  A bucket needs one lifecycle rule a day count it is given, on its
  prefix: `"expiring/1d/"` expires after 1 day, `"expiring/7d/"` after 7.
  See "Files that expire" in the Stores guide.
  """
  @spec expiring_key(Storehouse.Adapter.key(), pos_integer(), DateTime.t()) ::
          Storehouse.Adapter.key()
  def expiring_key(key, expires_in, now \\ DateTime.utc_now())
      when is_binary(key) and is_integer(expires_in) and expires_in > 0 do
    days = div(expires_in + 86_399, 86_400)
    at = DateTime.to_unix(now) + expires_in
    "#{expiring_prefix()}#{days}d/#{at}/" <> key
  end

  @doc """
  When a file (or a key) expires (`expiring_key/2`), or `nil` for one that
  does not.

      iex> Storehouse.expires_at("expiring/1d/1792843200/exports/42.zip")
      ~U[2026-10-24 12:00:00Z]

      iex> Storehouse.expires_at("exports/42.zip")
      nil

  """
  @spec expires_at(Storehouse.File.t() | Storehouse.Adapter.key()) :: DateTime.t() | nil
  def expires_at(%Storehouse.File{key: key}), do: expires_at(key)

  def expires_at(key) when is_binary(key) do
    prefix = expiring_prefix()

    with ^prefix <> rest <- key,
         [days, at, _key] <- String.split(rest, "/", parts: 3),
         {_days, "d"} <- Integer.parse(days),
         {at, ""} <- Integer.parse(at),
         {:ok, expires} <- DateTime.from_unix(at) do
      expires
    else
      _not_expiring -> nil
    end
  end

  # The key without its expiring prefix, days and time.
  defp unexpiring(key) do
    if expires_at(key) do
      [_days, _at, rest] =
        key |> String.replace_prefix(expiring_prefix(), "") |> String.split("/", parts: 3)

      rest
    else
      key
    end
  end

  @doc "Whether a file (or a key) is a temporary one, under `cache_prefix/0`."
  @spec cached?(Storehouse.File.t() | Storehouse.Adapter.key()) :: boolean()
  def cached?(%Storehouse.File{key: key}), do: cached?(key)
  def cached?(key) when is_binary(key), do: String.starts_with?(key, cache_prefix())

  @doc """
  Makes a temporary file (`cache: true`) permanent: copies it, in the
  store, to its key without the temporary prefix, deletes the temporary
  one, and gives the file at its new key. A file that is not temporary is
  given as it is.

  It can run again for the same file: when the temporary file is gone and
  the permanent one is there (a save that rolled back after it, and was
  tried again), it gives the permanent one.

  ## Options

    * `:adapter` - as for `store/2`. The adapter copies files in the store
      (`c:Storehouse.Adapter.copy/2`): `Storehouse.Local` and
      `Storehouse.S3` do; another gives `{:error, :not_supported}`.
    * `:keep_cached` - `true` keeps the temporary file. The default is
      `false`.
  """
  @spec promote(Storehouse.File.t(), keyword()) :: {:ok, Storehouse.File.t()} | {:error, term()}
  def promote(%Storehouse.File{key: key} = file, opts \\ []) do
    if cached?(key) do
      adapter = adapter(opts)
      span(:promote, %{key: key, adapter: adapter}, fn -> do_promote(file, adapter, opts) end)
    else
      {:ok, file}
    end
  end

  defp do_promote(%Storehouse.File{key: from} = file, adapter, opts) do
    to = String.replace_prefix(from, cache_prefix(), "")

    with :ok <- supported(adapter, :copy, 2),
         :ok <- copy_once(adapter, from, to) do
      unless opts[:keep_cached], do: forget(from, adapter, opts)
      {:ok, %{file | key: to, store: store_name(adapter), url: adapter.url(to)}}
    end
  end

  defp copy_once(adapter, from, to) do
    case adapter.copy(from, to) do
      :ok ->
        :ok

      {:error, :enoent} = error ->
        # Promoted already: the permanent file is there.
        if match?({:ok, _head, _size}, adapter.read_head(to, 1)), do: :ok, else: error

      {:error, _reason} = error ->
        error
    end
  end

  defp put(adapter, key, path, meta) do
    case adapter.put(key, path, meta) do
      {:ok, url} when is_binary(url) ->
        if safe_url?(url),
          do: {:ok, url},
          else: discard(adapter, key, {:error, {:unsafe_url, url}})

      {:error, reason} ->
        {:error, reason}

      other ->
        discard(adapter, key, {:error, {:invalid_store_result, other}})
    end
  end

  # A file the adapter stored that gives no file to keep: deleted, so that
  # nothing is left that nothing points to.
  defp discard(adapter, key, error) do
    _result = adapter.delete(key)
    error
  end

  defp preview(file, _path, nil), do: file

  defp preview(file, path, fun) do
    case fun.(file, path) do
      nil ->
        file

      url when is_binary(url) ->
        if safe_url?(url), do: %{file | preview: url}, else: no_preview(file, {:unsafe_url, url})

      other ->
        no_preview(file, {:invalid_preview, other})
    end
  rescue
    exception -> no_preview(file, exception)
  end

  defp no_preview(file, reason) do
    Logger.warning(
      "Storehouse: no preview for the file #{inspect(file.name)}: #{inspect(reason)}"
    )

    file
  end

  @doc """
  Signs an upload that a browser makes straight to the store, without the
  file going through the app: of the file `name`, of the claimed type
  `claim` and of `bytes` bytes exactly. Gives the file's new `key` and the
  request to make (`method`, `url`, `headers`). `Storehouse.Live.allow/3`
  does this for a LiveView upload.

  The key's extension is the claimed type's, as the checked type it would
  be (`Storehouse.Check.claimed/1`). When the file is there, check it
  with `verify_upload/2`: until then, it is what the browser said it is.

  ## Options

    * `:accept` - the types to take: a claim of another gives
      `{:error, :not_accepted}` at once.
    * `:max_bytes` - a larger file gives `{:error, :too_large}` at once.
    * `:expires_in` - how long the browser has to start the upload, in
      seconds. The default is 600.
    * `:owner` and `:room`, as for `store/2`: the key under the owner's
      prefix, and a file larger than the room left refused at once, with
      `{:error, :storage_full}`.
    * `:checksum` - the file's SHA-256, as the browser read it (hex, or
      Base64): the upload is signed with it, so the store takes only
      those bytes. An invalid one gives `{:error, :invalid_checksum}`.
    * `:existing` - as for `store/2`, with `:checksum`: a file the app
      has already gives `{:existing, file}`, and nothing is uploaded.
    * `:cache_control` - as for `store/2`: signed, so the browser sends
      it, and the store keeps it.
    * `:adapter` and `:key`, as for `store/2`. The adapter must sign
      uploads (`c:Storehouse.Adapter.presign_upload/3`): `Storehouse.Local`
      and `Storehouse.S3` do; another gives `{:error, :not_supported}`.

  ## Of a size not known yet

  `bytes` `nil` signs an upload of any size up to `:max_bytes`, which is
  then required: a file made on another machine (a PDF a renderer sets)
  whose size is known only once it is made. `Storehouse.Local.Plug` takes
  no more than `:max_bytes`; S3 cannot bound a `PUT` it did not sign the
  size of, so `verify_upload/2`, given the same `:max_bytes`, checks the
  size the store has and deletes a file past it.
  """
  @spec presign_upload(String.t(), String.t() | nil, non_neg_integer() | nil, keyword()) ::
          {:ok,
           %{key: Storehouse.Adapter.key(), method: String.t(), url: String.t(), headers: map()}}
          | {:existing, Storehouse.File.t()}
          | {:error, term()}
  def presign_upload(name, claim, bytes, opts \\ [])
      when (is_integer(bytes) and bytes >= 0) or is_nil(bytes) do
    unless bytes || match?(max when is_integer(max) and max > 0, opts[:max_bytes]),
      do: raise(ArgumentError, "an upload of unknown size (bytes nil) needs :max_bytes")

    adapter = adapter(opts)
    type = Check.claimed(claim)
    name = clean_name(name)
    meta = %{name: name, content_type: type, bytes: bytes, adapter: adapter}
    span(:presign_upload, meta, fn -> do_presign_upload(name, type, bytes, adapter, opts) end)
  end

  defp do_presign_upload(name, type, bytes, adapter, opts) do
    with :ok <- supported(adapter, :presign_upload, 3),
         :ok <- accepted(type, Keyword.get(opts, :accept)),
         {:ok, checksum} <- claimed_checksum(opts[:checksum]),
         :new <- known(opts, checksum),
         :ok <- if(bytes, do: fits(bytes, opts[:room]), else: :ok),
         :ok <-
           if(is_integer(bytes) and is_integer(opts[:max_bytes]) and bytes > opts[:max_bytes],
             do: {:error, :too_large},
             else: :ok
           ),
         {:ok, key} <- new_key_for(opts, name, type),
         meta =
           cache_control(
             %{
               name: name,
               content_type: type,
               bytes: bytes,
               max_bytes: if(is_nil(bytes), do: opts[:max_bytes]),
               checksum: checksum
             },
             opts
           ),
         {:ok, upload} <-
           adapter.presign_upload(key, meta, expires_in: Keyword.get(opts, :expires_in, 600)) do
      {:ok, Map.put(upload, :key, key)}
    end
  end

  @doc """
  Starts an upload of a very large file that the browser sends straight to
  the store in parts, a few at a time, each tried again on its own: a
  video, an archive to import, past what one `PUT` sends well (and S3's
  5 GB). Checked as `presign_upload/4` checks one (its type, size, the
  owner's room, the same file again), and given the parts' size:

      {:ok, %{key: key, upload_id: id, part_bytes: 16_777_216, parts: 128}} =
        Storehouse.presign_multipart("film.mov", "video/quicktime", 2_147_483_648, owner: owner)

  Then `presign_parts/4` signs the parts, `multipart_parts/3` says which
  the store has (to go on after a reload), and `complete_multipart/4`
  puts them together and checks the file as `verify_upload/2` does.
  `abort_multipart/3` gives it up. `Storehouse.Plug.Multipart` is the
  same as JSON endpoints, and the JavaScript client sends large files
  through it.

  ## Options

  Those of `presign_upload/4`, and:

    * `:part_bytes` - the size of each part but the last, at least 5 MiB.
      The default is 16 MiB, or more for a file of more than 10,000 such
      parts (S3's most).

  The adapter must take multipart uploads (`c:Storehouse.Adapter.multipart_start/2`):
  `Storehouse.S3` does; another gives `{:error, :not_supported}`.
  """
  @spec presign_multipart(String.t(), String.t() | nil, non_neg_integer(), keyword()) ::
          {:ok,
           %{
             key: String.t(),
             upload_id: String.t(),
             part_bytes: pos_integer(),
             parts: pos_integer()
           }}
          | {:existing, Storehouse.File.t()}
          | {:error, term()}
  def presign_multipart(name, claim, bytes, opts \\ []) when is_integer(bytes) and bytes >= 0 do
    adapter = adapter(opts)
    type = Check.claimed(claim)
    name = clean_name(name)
    meta = %{name: name, content_type: type, bytes: bytes, adapter: adapter}

    span(:presign_multipart, meta, fn ->
      with :ok <- supported(adapter, :multipart_start, 2),
           :ok <- accepted(type, Keyword.get(opts, :accept)),
           {:ok, checksum} <- claimed_checksum(opts[:checksum]),
           :new <- known(opts, checksum),
           :ok <- fits(bytes, opts[:room]),
           :ok <- at_most(bytes, opts[:max_bytes]),
           {:ok, part_bytes} <- part_bytes(bytes, opts[:part_bytes]),
           {:ok, key} <- new_key_for(opts, name, type),
           {:ok, upload_id} <-
             adapter.multipart_start(
               key,
               cache_control(%{name: name, content_type: type, bytes: bytes}, opts)
             ) do
        {:ok,
         %{
           key: key,
           upload_id: upload_id,
           part_bytes: part_bytes,
           parts: max(ceil_div(bytes, part_bytes), 1)
         }}
      end
    end)
  end

  @min_part 5 * 1_048_576
  @max_parts 10_000
  # S3's largest object.
  @max_upload 5 * 1_099_511_627_776

  defp at_most(bytes, max) when is_integer(max) and bytes > max, do: {:error, :too_large}
  defp at_most(_bytes, _max), do: :ok

  # The parts' size: the one asked, at least S3's 5 MiB, and large enough
  # that the file is no more than 10,000 parts.
  defp part_bytes(bytes, asked) do
    size = max(max(asked || 16 * 1_048_576, @min_part), ceil_div(bytes, @max_parts))
    if bytes > @max_upload, do: {:error, :too_large}, else: {:ok, size}
  end

  defp ceil_div(a, b), do: div(a + b - 1, b)

  @doc """
  Signs the browser's `PUT`s of parts of an upload (`presign_multipart/4`):
  each a part number, or `{number, checksum}` with the part's SHA-256 in
  Base64, which the store then checks. Gives `{:ok, [%{number: n, method:
  "PUT", url: …, headers: %{…}}]}`, at most 1,000 at a time; a number
  outside 1 to 10,000 gives `{:error, :invalid_part}`.

  ## Options

    * `:bytes` and `:part_bytes` - the upload's size and its parts' (as
      `presign_multipart/4` gave them): each URL then takes a part of its
      size only, and a number past the upload's last part gives
      `{:error, :invalid_part}`. `Storehouse.Plug.Multipart` gives them
      from the upload's token.
    * `:expires_in` - how long each URL is valid, in seconds. The default
      is an hour.
    * `:adapter` - as for `presign_multipart/4`.
  """
  @spec presign_parts(
          String.t(),
          String.t(),
          [pos_integer() | {pos_integer(), String.t()}],
          keyword()
        ) ::
          {:ok, [map()]} | {:error, term()}
  def presign_parts(key, upload_id, parts, opts \\ []) when is_list(parts) do
    adapter = adapter(opts)

    with :ok <- supported(adapter, :multipart_sign, 4),
         true <- valid_key?(key) || {:error, :invalid_key},
         true <- length(parts) in 1..1_000 || {:error, :invalid_part},
         {:ok, parts} <- valid_parts(parts),
         {:ok, sizes} <- part_sizes(parts, opts[:bytes], opts[:part_bytes]) do
      sign_each(adapter, key, upload_id, sizes, Keyword.get(opts, :expires_in, 3_600))
    end
  end

  # Each part with its size, when the upload's is known: every part but the
  # last is part_bytes, and there is none past the last.
  defp part_sizes(parts, bytes, part_bytes)
       when is_integer(bytes) and bytes >= 0 and is_integer(part_bytes) and part_bytes > 0 do
    last = max(ceil_div(bytes, part_bytes), 1)

    if Enum.all?(parts, fn {n, _sum} -> n <= last end),
      do:
        {:ok, Enum.map(parts, fn {n, sum} -> {n, sum, part_size(n, last, bytes, part_bytes)} end)},
      else: {:error, :invalid_part}
  end

  defp part_sizes(parts, nil, nil), do: {:ok, Enum.map(parts, fn {n, sum} -> {n, sum, nil} end)}
  defp part_sizes(_parts, _bytes, _part_bytes), do: {:error, :invalid_part}

  defp part_size(last, last, bytes, part_bytes), do: bytes - (last - 1) * part_bytes
  defp part_size(_n, _last, _bytes, part_bytes), do: part_bytes

  defp sign_each(adapter, key, upload_id, parts, expires_in) do
    parts
    |> Enum.reduce_while({:ok, []}, fn {number, checksum, bytes}, {:ok, signed} ->
      case adapter.multipart_sign(key, upload_id, number,
             checksum: checksum,
             bytes: bytes,
             expires_in: expires_in
           ) do
        {:ok, url} -> {:cont, {:ok, [Map.put(url, :number, number) | signed]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> then(fn
      {:ok, signed} -> {:ok, Enum.reverse(signed)}
      error -> error
    end)
  end

  defp valid_parts(parts) do
    parts = Enum.map(parts, &valid_part/1)
    if Enum.all?(parts), do: {:ok, parts}, else: {:error, :invalid_part}
  end

  # A part number, and its checksum or nil: a SHA-256 in Base64 is 44 long.
  defp valid_part(n) when is_integer(n), do: valid_part({n, nil})
  defp valid_part({n, nil}) when is_integer(n) and n in 1..@max_parts, do: {n, nil}

  defp valid_part({n, sum})
       when is_integer(n) and n in 1..@max_parts and is_binary(sum) and byte_size(sum) == 44,
       do: {n, sum}

  defp valid_part(_part), do: nil

  @doc """
  The parts the store has of an upload (`presign_multipart/4`), by number,
  with their `:bytes` and `:checksum`: what a browser that was reloaded
  need not send again.
  """
  @spec multipart_parts(String.t(), String.t(), keyword()) ::
          {:ok, [%{number: pos_integer(), bytes: non_neg_integer(), checksum: String.t() | nil}]}
          | {:error, term()}
  def multipart_parts(key, upload_id, opts \\ []) do
    adapter = adapter(opts)

    with :ok <- supported(adapter, :multipart_parts, 2),
         true <- valid_key?(key) || {:error, :invalid_key},
         {:ok, parts} <- adapter.multipart_parts(key, upload_id) do
      {:ok,
       parts |> Enum.sort_by(& &1.number) |> Enum.map(&Map.take(&1, [:number, :bytes, :checksum]))}
    end
  end

  @doc """
  Puts an upload's parts together (`presign_multipart/4`), then checks the
  file as `verify_upload/2` does (its type by its first bytes, its size,
  the owner's room, the same file again) and gives it: `{:ok, file}`,
  `{:existing, file}`, or an error, the file deleted.

  The parts are the store's, never the browser's word: every part from 1
  up, and together exactly `bytes`, or it gives `{:error, {:missing_parts,
  numbers}}` or `{:error, {:wrong_size, bytes_the_store_has}}`, and the
  upload stays, for the browser to send what is missing. `bytes` past
  `:max_bytes`, or more than S3 takes, gives `{:error, :too_large}` before
  the store is asked.

  Takes the options of `verify_upload/2`.
  """
  @spec complete_multipart(String.t(), String.t(), non_neg_integer(), keyword()) ::
          {:ok, Storehouse.File.t()} | {:existing, Storehouse.File.t()} | {:error, term()}
  def complete_multipart(key, upload_id, bytes, opts \\ []) when is_integer(bytes) do
    adapter = adapter(opts)

    span(:complete_multipart, %{key: key, adapter: adapter}, fn ->
      with :ok <- supported(adapter, :multipart_complete, 3),
           true <- valid_key?(key) || {:error, :invalid_key},
           true <- bytes >= 0 || {:error, :invalid_part},
           :ok <- at_most(bytes, opts[:max_bytes]),
           :ok <- at_most(bytes, @max_upload),
           {:ok, parts} <- adapter.multipart_parts(key, upload_id),
           parts = Enum.sort_by(parts, & &1.number),
           :ok <- whole(parts, bytes),
           :ok <- adapter.multipart_complete(key, upload_id, parts) do
        verify_upload(key, opts)
      end
    end)
  end

  # Every part from 1 up to the last one `bytes` takes in parts of the first
  # one's size, and their sizes `bytes` together. The store has at most
  # 10,000 parts, so no more are counted.
  defp whole(parts, bytes) do
    numbers = MapSet.new(parts, & &1.number)
    total = parts |> Enum.map(& &1.bytes) |> Enum.sum()

    last =
      case parts do
        [%{number: 1, bytes: size} | _rest] when size > 0 -> max(ceil_div(bytes, size), 1)
        _other -> max(Enum.max(numbers, fn -> 1 end), 1)
      end

    cond do
      last > @max_parts ->
        {:error, {:wrong_size, total}}

      (missing = Enum.reject(1..last, &MapSet.member?(numbers, &1))) != [] ->
        {:error, {:missing_parts, missing}}

      total == bytes ->
        :ok

      true ->
        {:error, {:wrong_size, total}}
    end
  end

  @doc "Gives up an upload (`presign_multipart/4`): its parts are deleted from the store."
  @spec abort_multipart(String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def abort_multipart(key, upload_id, opts \\ []) do
    adapter = adapter(opts)

    with :ok <- supported(adapter, :multipart_abort, 2),
         true <- valid_key?(key) || {:error, :invalid_key},
         do: adapter.multipart_abort(key, upload_id)
  end

  @doc """
  Checks a file a browser uploaded straight to the store
  (`presign_upload/4`), by its first bytes, and gives it as `store/2`
  does. A file whose bytes are not of the type it was signed for (a page
  sent as a PNG), of a type `:accept` refuses, or over a limit, is
  deleted, and gives `{:error, :not_accepted}` or `{:error, :too_large}`.

  ## Options

    * `:name` - the file's name, for display. The default is the key's.
    * `:metadata` - as for `store/2`.
    * `:owner` - the owner the file must belong to (`owns?/2`): a key
      under another's prefix gives `{:error, :not_owner}`, and the file
      there is left as it is.
    * `:room` - the bytes the owner may still store, against the size the
      store gives (not the one the browser declared): a larger file gives
      `{:error, :storage_full}`, and is deleted.
    * `:existing` - as for `store/2`, with the checksum the store keeps: a
      file the app has already (the same file uploaded twice at once)
      gives `{:existing, file}`, and the copy just uploaded is deleted.
    * `:accept`, `:max_bytes`, `:max_pixels`, `:adapter`, as for
      `store/2`.
    * `:preview` - as for `store/2`, with `nil` for the path: the file is
      not here.
  """
  @spec verify_upload(Storehouse.Adapter.key(), keyword()) ::
          {:ok, Storehouse.File.t()} | {:existing, Storehouse.File.t()} | {:error, term()}
  def verify_upload(key, opts \\ []) do
    adapter = adapter(opts)

    with {:ok, file} <-
           span(:verify_upload, %{key: key, adapter: adapter}, fn ->
             do_verify_upload(key, adapter, opts)
           end) do
      if supported(adapter, :uploaded, 1) == :ok, do: adapter.uploaded(key)
      Storehouse.Notify.notify(:stored, %{file: file}, opts)
      {:ok, file}
    end
  end

  defp do_verify_upload(key, adapter, opts) do
    signed = Check.content_type(Path.extname(key))

    with true <- valid_key?(key) || {:error, :invalid_key},
         # Another's file is refused, and left as it is.
         true <- (is_nil(opts[:owner]) or owns?(opts[:owner], key)) || {:error, :not_owner},
         {:ok, metadata} <- initial_metadata(opts),
         :ok <- supported(adapter, :read_head, 2),
         {:ok, head, size} <- read_head(adapter, key, opts),
         # The size the browser declared is a claim: the store says.
         :ok <- discarded(fits(size, opts[:room]), adapter, key),
         {:ok, description} <-
           checked(Check.describe_head(head, size, signed, opts), signed, opts, adapter, key) do
      file = %Storehouse.File{
        key: key,
        store: store_name(adapter),
        url: adapter.url(key),
        name: clean_name(Keyword.get(opts, :name, Path.basename(key))),
        content_type: signed,
        bytes: description.bytes,
        width: description.width,
        height: description.height,
        checksum: stored_checksum(adapter, key, opts),
        metadata: metadata
      }

      case known(opts, file.checksum) do
        {:existing, %{key: other}} = existing when other != key -> discard(adapter, key, existing)
        _new_or_itself -> {:ok, preview(file, nil, Keyword.get(opts, :preview))}
      end
    end
  end

  defp discarded(:ok, _adapter, _key), do: :ok
  defp discarded(error, adapter, key), do: discard(adapter, key, error)

  defp read_head(adapter, key, opts) do
    case opts[:inspected] do
      %{^key => %{head: head}} -> head
      _not_read -> adapter.read_head(key, Check.head_size())
    end
  end

  @doc false
  def inspect_upload(key, opts) do
    adapter = adapter(opts)

    head =
      if supported(adapter, :read_head, 2) == :ok,
        do: adapter.read_head(key, Check.head_size()),
        else: {:error, :not_supported}

    %{head: head, checksum: stored_checksum(adapter, key, [])}
  end

  defp stored_checksum(adapter, key, opts) do
    case opts[:inspected] do
      %{^key => %{checksum: checksum}} -> checksum
      _not_read -> stored_checksum(adapter, key)
    end
  end

  defp stored_checksum(adapter, key) do
    with :ok <- supported(adapter, :checksum, 1),
         {:ok, checksum} <- adapter.checksum(key) do
      checksum
    else
      _none -> nil
    end
  end

  @doc """
  The SHA-256 of the file at `path`, in Base64: a `Storehouse.File`'s
  `checksum`, to compare with a copy's.
  """
  @spec checksum(Path.t()) :: String.t()
  def checksum(path) do
    path
    |> File.stream!(1_048_576)
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> Base.encode64()
  end

  # The bytes are of the type the upload was signed for (any, for a
  # download), and of one taken: else the file goes.
  defp checked({:ok, %{content_type: type} = description}, signed, opts, adapter, key) do
    cond do
      signed != "application/octet-stream" and type != signed ->
        discard(adapter, key, {:error, :not_accepted})

      accepted(signed, Keyword.get(opts, :accept)) != :ok ->
        discard(adapter, key, {:error, :not_accepted})

      true ->
        {:ok, description}
    end
  end

  defp checked({:error, _reason} = error, _signed, _opts, adapter, key),
    do: discard(adapter, key, error)

  @doc """
  A URL of a file that is valid for a while, for a file that is not
  public: a bucket that is private, a local store whose plug serves only
  signed URLs (`private: true`). Keep the key, not this URL: it expires.
  `Storehouse.Redirect` gives a lasting URL of your app that redirects to
  a fresh one.

  ## Options

    * `:expires_in` - in seconds. The default is 300. An expiring file's
      URL (`expiring_key/2`) expires with it, at the latest; one expired
      already gives `{:error, :expired}`.
    * `:disposition` - `"inline"` or `"attachment"` (a download).
    * `:filename` - the name of the download.
    * `:adapter` - as for `store/2`. The adapter must sign URLs
      (`c:Storehouse.Adapter.signed_url/2`): `Storehouse.Local` and
      `Storehouse.S3` do; another gives `{:error, :not_supported}`.
  """
  @spec signed_url(Storehouse.Adapter.key() | Storehouse.File.t(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def signed_url(key_or_file, opts \\ [])
  def signed_url(%Storehouse.File{key: key}, opts), do: signed_url(key, opts)

  def signed_url(key, opts) when is_binary(key) do
    adapter = adapter(opts)

    with :ok <- supported(adapter, :signed_url, 2),
         true <- valid_key?(key) || {:error, :invalid_key},
         {:ok, expires_in} <- signed_for(key, Keyword.get(opts, :expires_in, 300)) do
      adapter.signed_url(
        key,
        Keyword.merge(
          Keyword.take(opts, [:disposition, :filename]),
          expires_in: expires_in
        )
      )
    end
  end

  # An expiring file's URL never outlives it.
  defp signed_for(key, expires_in) do
    case expires_at(key) do
      nil ->
        {:ok, expires_in}

      at ->
        left = DateTime.diff(at, DateTime.utc_now())
        if left > 0, do: {:ok, min(expires_in, left)}, else: {:error, :expired}
    end
  end

  @doc """
  What the store knows of the file with `key`, without reading it: its
  `:bytes`, its `:content_type` as stored (or `nil`), and its `:checksum`
  (or `nil`). A missing file gives `{:error, :enoent}`.

  The size a browser declares for an upload is a claim: ask the store
  before reading a file it sent.

  ## Options

    * `:adapter` - as for `store/2`. The adapter must read files
      (`c:Storehouse.Adapter.head/1` and `c:Storehouse.Adapter.read_range/3`):
      `Storehouse.Local` and `Storehouse.S3` do; another gives
      `{:error, :not_supported}`.
  """
  @spec head(Storehouse.Adapter.key() | Storehouse.File.t(), keyword()) ::
          {:ok, Storehouse.Adapter.head()} | {:error, term()}
  def head(key_or_file, opts \\ [])
  def head(%Storehouse.File{key: key}, opts), do: head(key, opts)

  def head(key, opts) when is_binary(key) do
    adapter = adapter(opts)
    span(:head, %{key: key, adapter: adapter}, fn -> do_head(adapter, key) end)
  end

  defp do_head(adapter, key) do
    with :ok <- readable(adapter),
         true <- valid_key?(key) || {:error, :invalid_key} do
      adapter.head(key)
    end
  end

  defp readable(adapter) do
    with :ok <- supported(adapter, :head, 1), do: supported(adapter, :read_range, 3)
  end

  @doc """
  The bytes of the file with `key`, all at once: to work on a file the
  app keeps (read its metadata, make a smaller image of it, send it on).
  For a large file, `stream/2` or `download/3`.

  Its size is asked first (`head/2`): a file larger than `:max_bytes`
  gives `{:error, {:too_large, bytes}}` before a byte of it is read, and
  no more than that size is ever read.

  ## Options

    * `:max_bytes` - the largest file to read. The default is no limit.
    * `:adapter` - as for `head/2`.
  """
  @spec read(Storehouse.Adapter.key() | Storehouse.File.t(), keyword()) ::
          {:ok, binary()} | {:error, term()}
  def read(key_or_file, opts \\ [])
  def read(%Storehouse.File{key: key}, opts), do: read(key, opts)

  def read(key, opts) when is_binary(key) do
    adapter = adapter(opts)

    span(:read, %{key: key, adapter: adapter}, fn -> do_read(adapter, key, opts) end)
  end

  defp do_read(adapter, key, opts) do
    case sized(adapter, key, opts[:max_bytes]) do
      {:ok, %{bytes: 0}} -> {:ok, ""}
      {:ok, %{bytes: bytes}} -> adapter.read_range(key, 0, bytes - 1)
      error -> error
    end
  end

  # The file's head, when it is no larger than `max`.
  defp sized(adapter, key, max) do
    case do_head(adapter, key) do
      {:ok, %{bytes: bytes}} when is_integer(max) and bytes > max -> {:error, {:too_large, bytes}}
      other -> other
    end
  end

  @doc """
  The file with `key` as a stream of its bytes, `:chunk_bytes` at a
  time, each read from the store as the stream is taken: a large file
  sent on, into a zip, through the app, with no more of it in memory than
  a chunk.

  Its size is asked at once (`head/2`), so a missing file gives
  `{:error, :enoent}` here and a file larger than `:max_bytes`
  `{:error, {:too_large, bytes}}`. A store's error while the stream is
  taken raises `Storehouse.ReadError`.

  ## Options

    * `:chunk_bytes` - the size of each read. The default is 4 MiB.
    * `:max_bytes` - the largest file to stream. The default is no limit.
    * `:adapter` - as for `head/2`.
  """
  @spec stream(Storehouse.Adapter.key() | Storehouse.File.t(), keyword()) ::
          {:ok, Enumerable.t()} | {:error, term()}
  def stream(key_or_file, opts \\ [])
  def stream(%Storehouse.File{key: key}, opts), do: stream(key, opts)

  def stream(key, opts) when is_binary(key) do
    adapter = adapter(opts)
    chunk = Keyword.get(opts, :chunk_bytes, 4 * 1_048_576)

    unless is_integer(chunk) and chunk > 0,
      do: raise(ArgumentError, ":chunk_bytes must be a positive integer, got: #{inspect(chunk)}")

    span(:stream, %{key: key, adapter: adapter}, fn ->
      with {:ok, %{bytes: bytes}} <- sized(adapter, key, opts[:max_bytes]) do
        {:ok, Stream.unfold(0, &next_chunk(adapter, key, &1, bytes, chunk))}
      end
    end)
  end

  defp next_chunk(_adapter, _key, offset, bytes, _chunk) when offset >= bytes, do: nil

  defp next_chunk(adapter, key, offset, bytes, chunk) do
    case adapter.read_range(key, offset, min(offset + chunk, bytes) - 1) do
      # The file is shorter than it was: it ends here.
      {:ok, ""} -> nil
      {:ok, data} -> {data, offset + byte_size(data)}
      {:error, reason} -> raise Storehouse.ReadError, key: key, reason: reason
    end
  end

  @doc """
  Writes the file with `key` to `path`, a chunk at a time (`stream/2`):
  for a tool that wants a file on the disk (libvips, ffmpeg, a zip).
  `path` is replaced; on an error, nothing is left there.

  ## Options

    * `:chunk_bytes`, `:max_bytes` and `:adapter` - as for `stream/2`.
  """
  @spec download(Storehouse.Adapter.key() | Storehouse.File.t(), Path.t(), keyword()) ::
          :ok | {:error, term()}
  def download(key_or_file, path, opts \\ [])
  def download(%Storehouse.File{key: key}, path, opts), do: download(key, path, opts)

  def download(key, path, opts) when is_binary(key) and is_binary(path) do
    adapter = adapter(opts)

    span(:download, %{key: key, adapter: adapter}, fn ->
      with {:ok, stream} <- stream(key, Keyword.put(opts, :adapter, adapter)) do
        write_download(stream, path)
      end
    end)
  end

  defp write_download(stream, path) do
    _file = Enum.into(stream, File.stream!(path))
    :ok
  rescue
    error in [Storehouse.ReadError, File.Error] ->
      File.rm(path)
      {:error, error.reason}
  end

  @doc """
  Runs the analysis steps of a file at once (`Storehouse.Analyzer`), each
  one's analysis kept in the file's `:analysis`: `{:ok, file}`.
  A step that fails keeps why, and leaves the others' results;
  `{:error, reason}` is for a file that could not be read for them.

  ## Options

    * `:force` - runs the steps whose result the file has already. The
      default is `false`.
    * `:max_bytes` - the largest file to read for them (`download/3`).
    * `:adapter` - as for `store/2`.
  """
  @spec analyze(Storehouse.File.t(), [Storehouse.Analyzer.step()], keyword()) ::
          {:ok, Storehouse.File.t()} | {:error, term()}
  def analyze(%Storehouse.File{} = file, steps, opts \\ []) when is_list(steps) do
    adapter = adapter(opts)
    analyzed(file, steps, Keyword.put(opts, :adapter, adapter))
  end

  @doc """
  Runs the analysis steps of a file out of the request, then gives the
  file with their results to the app's `:then`, to save them:
  `Storehouse.Ecto.analyze_later/5` saves them in a record's column.

      Storehouse.analyze_later(file, [MyApp.Analyzers.Pages],
        then: {MyApp.Documents, :analyzed, [document.id]}
      )

  `:then` is `{module, function, args}`, called with the file first, then
  `args`. The work is a job of the app's runner (`Storehouse.Runner`):
  Oban's when the app runs Oban, else a process of the app's. A file that
  cannot be read for the steps gives the function nothing, and the job is
  tried again.

  ## Options

    * `:then` - the function (required).
    * `:runner` - the runner, in place of the app's (`Storehouse.Runner`).
    * `:force`, `:max_bytes` and `:adapter` - as for `analyze/3`.
  """
  @spec analyze_later(Storehouse.File.t(), [Storehouse.Analyzer.step()], keyword()) ::
          :ok | {:error, term()}
  def analyze_later(%Storehouse.File{} = file, steps, opts) when is_list(steps) do
    {module, function, args} = Keyword.fetch!(opts, :then)
    true = is_atom(module) and is_atom(function) and is_list(args)
    adapter = adapter(opts)

    later =
      opts |> Keyword.take([:then, :force, :max_bytes, :notify]) |> Keyword.put(:adapter, adapter)

    file
    |> Jobs.Analyze.job(steps, later)
    |> Storehouse.Runner.enqueue(opts)
  end

  @doc false
  # The work of analyze_later/3: the steps, then the app's function.
  def analyze_now(file, steps, opts) do
    {module, function, args} = Keyword.fetch!(opts, :then)

    # Told once the app's function has the results: saved, with Ecto.
    with {:ok, file, ran} <- Storehouse.Analyzer.run(file, steps, opts) do
      _result = apply(module, function, [file | args])
      if ran != [], do: Storehouse.Notify.notify(:analyzed, %{file: file, steps: ran}, opts)
      :ok
    end
  end

  defp supported(adapter, function, arity) do
    if Code.ensure_loaded?(adapter) and function_exported?(adapter, function, arity),
      do: :ok,
      else: {:error, :not_supported}
  end

  @doc false
  def supports?(adapter, function, arity), do: supported(adapter, function, arity) == :ok

  @doc """
  Downloads the file at `url`, from a host of `:hosts`, then checks and
  stores it as `store/2` does: an image pasted by its address, a file an
  agent names.

  Only `https` addresses (and `http`, with `http: true`) of the hosts the
  app allows are fetched, and a redirect only to one of them: the server
  never fetches an address a person or an agent chose freely, which could
  be one of the app's own network. A host is a name (`"images.example.com"`)
  or a name with a leading `*.` for its subdomains (`"*.example.com"`).

  ## Options

    * `:hosts` - the hosts it fetches from (required).
    * `:http` - whether `http` addresses are fetched. The default is
      `false`.
    * `:timeout` - in milliseconds, to connect and for the answer. The
      default is 10 seconds.
    * the options of `store/2`; `:max_bytes` stops a download as soon as
      it is larger.

  `:max_bytes` holds for every answer, a redirect's or an error's as much
  as the file's, and `:timeout` for the whole of it: no answer is read
  further than either.

  To a store that streams (`c:Storehouse.Adapter.stream_open/2`: S3, the
  local disk), the download goes straight into the store as it comes,
  with nothing on the app's disk: its first bytes are checked before the
  rest is sent on, and a file it refuses, or one the same as a file of
  `:existing` (found by its checksum, once it is whole), does not stay.
  With `:analyze` or `:preview`, which read the file on the app's disk,
  or to another store, it is downloaded to `tmp_dir/0` first.
  """
  @spec fetch(String.t(), keyword()) :: {:ok, Storehouse.File.t()} | {:error, term()}
  def fetch(url, opts) when is_binary(url) do
    # The address, without its query: it may carry a token.
    address = url |> URI.parse() |> Map.put(:query, nil) |> URI.to_string()
    meta = %{url: address, adapter: adapter(opts)}
    span(:fetch, meta, fn -> do_fetch(url, opts) end)
  end

  defp do_fetch(url, opts) do
    hosts = Keyword.fetch!(opts, :hosts)
    schemes = if Keyword.get(opts, :http, false), do: ["https", "http"], else: ["https"]

    with {:ok, uri} <- allowed(url, hosts, schemes) do
      if streams?(opts),
        do: stream_download(uri, hosts, schemes, opts, @max_redirects),
        else: fetch_to_disk(uri, hosts, schemes, opts)
    end
  end

  defp fetch_to_disk(uri, hosts, schemes, opts) do
    with {:ok, path, uri} <- download(uri, hosts, schemes, opts, @max_redirects) do
      try do
        store(path, Keyword.put_new(opts, :name, fetched_name(uri)))
      after
        File.rm(path)
      end
    end
  end

  defp fetched_name(uri) do
    name = uri.path |> to_string() |> Path.basename() |> URI.decode()
    if name == "", do: "file", else: name
  end

  defp streams?(opts) do
    adapter = adapter(opts)

    supports?(adapter, :stream_open, 2) and Keyword.get(opts, :analyze, []) == [] and
      is_nil(opts[:preview])
  end

  defp stream_download(_uri, _hosts, _schemes, _opts, -1), do: {:error, :too_many_redirects}

  defp stream_download(uri, hosts, schemes, opts, redirects) do
    timeout = Keyword.get(opts, :timeout, 10_000)
    deadline = System.monotonic_time(:millisecond) + timeout
    name = clean_name(Keyword.get_lazy(opts, :name, fn -> fetched_name(uri) end))
    opts = Keyword.put_new_lazy(opts, :adapter, &adapter/0)
    sink = %{name: name, opts: opts, head: <<>>, open: nil}

    request =
      Storehouse.HTTP.base(:get, URI.to_string(uri), [],
        timeout: timeout,
        connect_timeout: timeout,
        into: &streamed(&1, &2, opts[:max_bytes], deadline, sink)
      )

    case Req.request(request) do
      {:ok, %Req.Response{status: status} = response} when status in 200..299 ->
        sink = Req.Response.get_private(response, :sink, sink)

        case Req.Response.get_private(response, :refused) do
          nil -> stream_stored(sink, response)
          reason -> abort_sink(sink, {:error, reason})
        end

      {:ok, %Req.Response{private: %{refused: reason}} = response} ->
        abort_sink(Req.Response.get_private(response, :sink, sink), {:error, reason})

      {:ok, %Req.Response{status: status} = response} when status in [301, 302, 303, 307, 308] ->
        with [location | _] <- Req.Response.get_header(response, "location"),
             {:ok, next} <- allowed(URI.to_string(URI.merge(uri, location)), hosts, schemes) do
          stream_download(next, hosts, schemes, opts, redirects - 1)
        else
          [] -> {:error, {:http, status}}
          error -> error
        end

      {:ok, %Req.Response{status: status}} ->
        {:error, {:http, status}}

      {:error, error} ->
        {:error, Map.get(error, :reason, error)}
    end
  end

  defp streamed({:data, data}, {request, response}, max, deadline, sink) do
    bytes = Req.Response.get_private(response, :bytes, 0) + byte_size(data)
    response = Req.Response.put_private(response, :bytes, bytes)

    cond do
      is_integer(max) and bytes > max ->
        {:halt, {request, Req.Response.put_private(response, :refused, :too_large)}}

      System.monotonic_time(:millisecond) > deadline ->
        {:halt, {request, Req.Response.put_private(response, :refused, :timeout)}}

      response.status in 200..299 ->
        sink = Req.Response.get_private(response, :sink, sink)

        case sink_write(sink, data, response) do
          {:ok, sink} ->
            {:cont, {request, Req.Response.put_private(response, :sink, sink)}}

          {:error, reason, sink} ->
            response = response |> Req.Response.put_private(:sink, sink)
            {:halt, {request, Req.Response.put_private(response, :refused, reason)}}
        end

      true ->
        {:cont, {request, response}}
    end
  end

  defp sink_write(%{open: nil} = sink, data, response) do
    sink = %{sink | head: sink.head <> data}

    if byte_size(sink.head) >= Check.head_size() do
      case open_sink(sink, announced(response)) do
        {:ok, sink} -> {:ok, sink}
        {:error, reason} -> {:error, reason, sink}
      end
    else
      {:ok, sink}
    end
  end

  defp sink_write(%{open: open} = sink, data, _response) do
    adapter = sink.opts[:adapter]

    with :ok <- fits(open.bytes + byte_size(data), sink.opts[:room]),
         {:ok, stream} <- adapter.stream_write(open.stream, data) do
      open = %{
        open
        | stream: stream,
          bytes: open.bytes + byte_size(data),
          hash: :crypto.hash_update(open.hash, data)
      }

      {:ok, %{sink | open: open}}
    else
      {:error, reason} -> {:error, reason, sink}
    end
  end

  defp announced(response) do
    with [length | _] <- Req.Response.get_header(response, "content-length"),
         {bytes, ""} <- Integer.parse(length) do
      bytes
    else
      _other -> nil
    end
  end

  defp open_sink(%{head: head, name: name, opts: opts} = sink, bytes) do
    adapter = opts[:adapter]

    claim =
      Keyword.get_lazy(opts, :content_type, fn -> Check.content_type(Path.extname(name)) end)

    with {:ok, metadata} <- initial_metadata(opts),
         {:ok, described} <- Check.describe_head(head, bytes || byte_size(head), claim, opts),
         :ok <- fits(bytes || byte_size(head), opts[:room]),
         :ok <- accepted(described.content_type, Keyword.get(opts, :accept)),
         {:ok, key} <- new_key(opts, name, described.content_type),
         meta = cache_control(%{name: name, content_type: described.content_type}, opts),
         {:ok, stream} <- adapter.stream_open(key, meta),
         {:ok, stream} <- adapter.stream_write(stream, head) do
      open = %{
        key: key,
        stream: stream,
        described: described,
        metadata: metadata,
        bytes: byte_size(head),
        hash: :crypto.hash_update(:crypto.hash_init(:sha256), head)
      }

      {:ok, %{sink | head: <<>>, open: open}}
    end
  end

  defp stream_stored(%{open: nil} = sink, response) do
    with {:ok, sink} <- open_sink(sink, Req.Response.get_private(response, :bytes, 0)),
         do: stream_stored(sink, response)
  end

  defp stream_stored(%{open: open, name: name, opts: opts} = sink, _response) do
    adapter = opts[:adapter]
    checksum = Base.encode64(:crypto.hash_final(open.hash))

    with :ok <- fits(open.bytes, opts[:room]),
         {:ok, url} <- adapter.stream_close(open.stream) do
      file = %Storehouse.File{
        key: open.key,
        store: store_name(adapter),
        url: url,
        name: name,
        content_type: open.described.content_type,
        bytes: open.bytes,
        width: open.described.width,
        height: open.described.height,
        checksum: checksum,
        metadata: open.metadata
      }

      case known(opts, checksum) do
        {:existing, existing} ->
          _deleted = adapter.delete(open.key)
          {:existing, existing}

        :new ->
          Storehouse.Notify.notify(:stored, %{file: file}, opts)
          {:ok, file}
      end
    else
      {:error, reason} -> abort_sink(sink, {:error, reason})
    end
  end

  defp abort_sink(%{open: %{stream: stream}, opts: opts}, error) do
    _aborted = opts[:adapter].stream_abort(stream)
    error
  end

  defp abort_sink(_sink, error), do: error

  @doc """
  Whether `fetch/2` takes `url` with `hosts` (`https` only).

  ## Examples

      iex> Storehouse.fetchable?("https://images.example.com/a.png", ["*.example.com"])
      true

      iex> Storehouse.fetchable?("https://example.com.evil.org/a.png", ["*.example.com"])
      false

  """
  @spec fetchable?(String.t(), [String.t()]) :: boolean()
  def fetchable?(url, hosts), do: match?({:ok, _uri}, allowed(url, hosts, ["https"]))

  defp allowed(url, hosts, schemes) do
    with %URI{scheme: scheme, host: host} = uri when is_binary(host) <- URI.parse(url),
         true <- scheme in schemes,
         true <- host_allowed?(String.downcase(host), hosts) do
      {:ok, uri}
    else
      _other -> {:error, :not_allowed}
    end
  end

  defp host_allowed?(host, hosts) do
    Enum.any?(hosts, fn
      "*." <> domain -> String.ends_with?(host, "." <> String.downcase(domain))
      allowed -> host == String.downcase(allowed)
    end)
  end

  defp download(_uri, _hosts, _schemes, _opts, -1), do: {:error, :too_many_redirects}

  defp download(uri, hosts, schemes, opts, redirects) do
    timeout = Keyword.get(opts, :timeout, 10_000)
    path = tmp_path("fetch")
    {:ok, io} = File.open(path, [:write, :binary, :exclusive])
    deadline = System.monotonic_time(:millisecond) + timeout

    request =
      Storehouse.HTTP.base(:get, URI.to_string(uri), [],
        timeout: timeout,
        connect_timeout: timeout,
        into: &received(&1, &2, io, opts[:max_bytes], deadline)
      )

    result =
      try do
        Req.request(request)
      after
        File.close(io)
      end

    case result do
      {:ok, %Req.Response{private: %{refused: reason}}} ->
        discard_download(path, {:error, reason})

      {:ok, %Req.Response{status: status} = response} when status in [301, 302, 303, 307, 308] ->
        case Req.Response.get_header(response, "location") do
          [location | _] -> redirect(uri, location, hosts, schemes, opts, redirects, path)
          [] -> discard_download(path, {:error, {:http, status}})
        end

      {:ok, %Req.Response{status: status}} when status in 200..299 ->
        {:ok, path, uri}

      {:ok, %Req.Response{status: status}} ->
        discard_download(path, {:error, {:http, status}})

      {:error, error} ->
        discard_download(path, {:error, Map.get(error, :reason, error)})
    end
  end

  # Each chunk of the answer, whatever its status, counted: no more than
  # `max` bytes, and none after the deadline. Only a 2xx's are kept.
  defp received({:data, data}, {request, response}, io, max, deadline) do
    bytes = Req.Response.get_private(response, :bytes, 0) + byte_size(data)
    response = Req.Response.put_private(response, :bytes, bytes)

    cond do
      is_integer(max) and bytes > max ->
        {:halt, {request, Req.Response.put_private(response, :refused, :too_large)}}

      System.monotonic_time(:millisecond) > deadline ->
        {:halt, {request, Req.Response.put_private(response, :refused, :timeout)}}

      response.status in 200..299 ->
        :ok = IO.binwrite(io, data)
        {:cont, {request, response}}

      true ->
        {:cont, {request, response}}
    end
  end

  defp redirect(uri, location, hosts, schemes, opts, redirects, path) do
    File.rm(path)

    with {:ok, next} <- allowed(URI.to_string(URI.merge(uri, location)), hosts, schemes) do
      download(next, hosts, schemes, opts, redirects - 1)
    end
  end

  defp discard_download(path, error) do
    File.rm(path)
    error
  end

  @doc """
  Deletes the file with `key`, through the adapter (`:adapter`, or
  `adapter/0`), and its stored variants (`Storehouse.Variants`), where the
  store lists files.
  """
  @spec delete(Storehouse.Adapter.key(), keyword()) :: :ok | {:error, term()}
  def delete(key, opts \\ []) do
    adapter = adapter(opts)

    with :ok <- span(:delete, %{key: key, adapter: adapter}, fn -> adapter.delete(key) end) do
      Storehouse.Variants.delete(key, adapter: adapter)
      Storehouse.Purge.deleted(key, Keyword.put(opts, :adapter, adapter))
      Storehouse.Notify.notify(:deleted, %{key: key}, opts)
    end
  end

  @doc """
  The files whose keys start with `prefix`, as a stream of maps with their
  `:key`, `:bytes` and `:modified_at` (a `DateTime`), in the order of their
  keys: an account's files, the temporary ones, those of a file's
  versions. The store is asked a page at a time, as the stream is taken,
  and a store's error then raises `Storehouse.ReadError`. A key the store
  has that `valid_key?/1` refuses is left out.

  A prefix is a key, or the start of one: `"cache/"`, `"accounts/42/"`,
  `"2026/10/0b6"`; `""` lists every file of the store. Another gives
  `{:error, :invalid_prefix}`.

  A long listing goes on from where another stopped with `:after`: the
  files whose keys come after that one. A bucket starts there itself
  (S3's `start-after`), so that a job that moves a million files a slice
  at a time does not list them all again for each slice.

      {:ok, entries} = Storehouse.list("", after: "2026/10/0b6…-board.png")

  ## Options

    * `:adapter` - as for `store/2`. The adapter must list files
      (`c:Storehouse.Adapter.list/1`): `Storehouse.Local` and
      `Storehouse.S3` do; another gives `{:error, :not_supported}`.
    * `:after` - a key: only the files whose keys come after it, in the
      order of the keys. The store starts there where it can
      (`c:Storehouse.Adapter.list/2`), else its files before are skipped.
  """
  @spec list(String.t(), keyword()) :: {:ok, Enumerable.t()} | {:error, term()}
  def list(prefix, opts \\ []) when is_binary(prefix) do
    adapter = adapter(opts)
    start = Keyword.get(opts, :after)

    with true <- (prefix == "" or valid_prefix?(prefix)) || {:error, :invalid_prefix},
         true <- (is_nil(start) or is_binary(start)) || {:error, :invalid_key},
         :ok <- supported(adapter, :list, 1),
         {:ok, entries} <- listed(adapter, prefix, start) do
      {:ok, Stream.filter(entries, &valid_key?(&1.key))}
    end
  end

  defp listed(adapter, prefix, nil), do: adapter.list(prefix)

  defp listed(adapter, prefix, start) do
    if supports?(adapter, :list, 2) do
      adapter.list(prefix, after: start)
    else
      with {:ok, entries} <- adapter.list(prefix),
           do: {:ok, Stream.drop_while(entries, &(&1.key <= start))}
    end
  end

  @doc """
  Copies the file with `key` from one store to another, under the same
  key: to move to another provider, keep a second copy, or bring a
  production account's files into development.

      Storehouse.copy("2026/10/0b6…-board.png", from: :s3, to: :r2)
      #=> {:ok, :copied}

  A file the destination has already, the same size and, where both
  stores keep one, the same checksum, is not copied again: `{:ok,
  :skipped}`. Its type stays as it was.

  Two buckets the same credentials reach (`Storehouse.S3`), or two folders
  of this disk (`Storehouse.Local`), copy it themselves, with no byte
  through the app. Otherwise it is read a chunk at a time (`stream/2`)
  into the destination (`c:Storehouse.Adapter.stream_open/2`, else a
  temporary file and `c:Storehouse.Adapter.put/3`), and its checksum,
  computed on the way, must be the source's, else nothing is kept and
  the copy gives `{:error, :checksum_mismatch}`.

  ## Options

    * `:from` and `:to` - the stores, two of them. Both must read files
      back (`head/2`).
    * `:verify` - when either store keeps no checksum of the whole file
      (the local disk; S3, of a file sent in parts), read both to compare
      a file of the same size before it is skipped. The default is `false`:
      the same size is the same file.
  """
  @spec copy(Storehouse.Adapter.key(), keyword()) ::
          {:ok, :copied | :skipped} | {:error, term()}
  def copy(key, opts) when is_binary(key), do: Storehouse.Copy.copy(key, opts)

  @doc """
  Copies every file whose key starts with `prefix` (see `list/2`) from one
  store to another (`copy/2`), several at once. Files the destination has
  already are skipped, so it can be run again: after an error, or to
  catch up with what was written since.

      Storehouse.copy_prefix("accounts/42/", from: :media, to: :dev_media)
      #=> {:ok, %{copied: 1_204, skipped: 0, failed: []}}

  `""` copies every file. `mix storehouse.copy` runs it from the command
  line, with its progress.

  ## Options

    * `:from`, `:to` and `:verify` - as for `copy/2`.
    * `:max_concurrency` - how many files are copied at once. The default
      is 4.
    * `:on_progress` - a function of each file's key and result
      (`{:ok, :copied}`, …), as each is done.
    * `:after` - a key: only the files after it (`list/2`), to go on
      with a copy from where it stopped.
  """
  @spec copy_prefix(String.t(), keyword()) ::
          {:ok, %{copied: non_neg_integer(), skipped: non_neg_integer(), failed: list()}}
          | {:error, term()}
  def copy_prefix(prefix, opts) when is_binary(prefix),
    do: Storehouse.Copy.copy_prefix(prefix, opts)

  @doc """
  Deletes every file whose key starts with `prefix` (see `list/2`): an
  account's files when it goes, every version of a file. A thousand keys
  at a time where the store deletes many at once
  (`c:Storehouse.Adapter.delete_many/1`), one at a time where it does not.
  Gives `{:ok, count}`, the number of files deleted.

  The prefix is never empty: `""` and `"/"` give `{:error, :invalid_prefix}`
  (though `list/2` lists every file for `""`), as every prefix `list/2`
  refuses does.

  ## Options

    * `:adapter` - as for `list/2`.
  """
  @spec delete_prefix(String.t(), keyword()) :: {:ok, non_neg_integer()} | {:error, term()}
  def delete_prefix(prefix, opts \\ []) when is_binary(prefix) do
    adapter = adapter(opts)

    result =
      span(:delete_prefix, %{prefix: prefix, adapter: adapter}, fn ->
        # `list/2` lists every file for `""`; no deletion takes them all.
        with true <- valid_prefix?(prefix) || {:error, :invalid_prefix},
             {:ok, entries} <- list(prefix, adapter: adapter) do
          entries |> Stream.map(& &1.key) |> delete_keys(adapter)
        end
      end)

    with {:ok, count} <- result do
      Storehouse.Variants.delete(prefix, adapter: adapter)
      Storehouse.Purge.deleted_prefix(prefix, Keyword.put(opts, :adapter, adapter))

      Storehouse.Notify.notify(:deleted, %{prefix: prefix, count: count}, opts)
      {:ok, count}
    end
  end

  @doc false
  # A file deleted from the store, its variants and the CDN's copies with
  # it, as delete/2 does, for the deletions of Storehouse's own (a promote,
  # a sweep), which tell no one.
  def forget(key, adapter, opts \\ []) do
    with :ok <- adapter.delete(key) do
      forgotten(key, adapter, opts)
    end
  end

  @doc false
  def forgotten(key, adapter, opts \\ []) do
    Storehouse.Variants.delete(key, adapter: adapter)
    Storehouse.Purge.deleted(key, Keyword.put(opts, :adapter, adapter))
    :ok
  end

  @doc false
  # Deletes the keys of a stream, a thousand at a time: `{:ok, count}`.
  def delete_keys(keys, adapter) do
    keys
    |> Stream.chunk_every(1_000)
    |> Enum.reduce_while({:ok, 0}, fn batch, {:ok, count} ->
      case delete_batch(adapter, batch) do
        :ok -> {:cont, {:ok, count + length(batch)}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  rescue
    error in Storehouse.ReadError -> {:error, error.reason}
  end

  defp delete_batch(adapter, keys) do
    if supports?(adapter, :delete_many, 1),
      do: adapter.delete_many(keys),
      else: Enum.reduce_while(keys, :ok, &delete_one(adapter, &1, &2))
  end

  defp delete_one(adapter, key, :ok) do
    case adapter.delete(key) do
      :ok -> {:cont, :ok}
      error -> {:halt, error}
    end
  end

  @doc """
  Deletes the file with `key` later, and again until the store answers:
  a file replaced or removed, whose record is already saved. The deletion
  is a job of the app's runner (`Storehouse.Runner`), tried again when the
  store fails.

  Gives `:ok` once the job is kept, or `{:error, :invalid_key}` for a key
  `valid_key?/1` refuses. Takes `:adapter`, as `delete/2` does, and
  `:runner`.
  """
  @spec delete_later(Storehouse.Adapter.key(), keyword()) :: :ok | {:error, term()}
  def delete_later(key, opts \\ []) when is_binary(key) do
    if valid_key?(key),
      do: later_delete(%{"key" => key}, opts),
      else: {:error, :invalid_key}
  end

  defp later_delete(target, opts) do
    adapter = adapter(opts)
    target |> Jobs.Delete.job(adapter) |> Storehouse.Runner.enqueue(opts)
  end

  @doc """
  As `delete_later/2`, for every file whose key starts with `prefix`
  (`delete_prefix/2`): an account's files when it goes. Gives `:ok`, or
  `{:error, :invalid_prefix}`.
  """
  @spec delete_prefix_later(String.t(), keyword()) :: :ok | {:error, term()}
  def delete_prefix_later(prefix, opts \\ []) when is_binary(prefix) do
    if valid_prefix?(prefix),
      do: later_delete(%{"prefix" => prefix}, opts),
      else: {:error, :invalid_prefix}
  end

  @doc """
  Whether `prefix` is a key or the start of one, for `list/2` and
  `delete_prefix/2`: never empty, never `"/"`.

  ## Examples

      iex> Storehouse.valid_prefix?("accounts/42/")
      true

      iex> Storehouse.valid_prefix?("2026/10/0b6")
      true

      iex> Storehouse.valid_prefix?("/")
      false

      iex> Storehouse.valid_prefix?("../")
      false

  """
  @spec valid_prefix?(term()) :: boolean()
  def valid_prefix?(prefix) when is_binary(prefix),
    do:
      prefix |> String.trim_trailing("/") |> valid_key?() and not String.ends_with?(prefix, "//")

  def valid_prefix?(_prefix), do: false

  # A span of telemetry events (see the module doc): its outcome in the
  # stop event's metadata.
  defp span(event, meta, fun) do
    :telemetry.span([:storehouse, event], meta, fn ->
      result = fun.()
      {result, Map.merge(meta, outcome(result))}
    end)
  end

  defp outcome({:ok, %Storehouse.File{} = file}), do: %{result: :ok, file: file}
  defp outcome({:existing, %Storehouse.File{} = file}), do: %{result: :existing, file: file}
  defp outcome({:ok, %{key: key}}), do: %{result: :ok, key: key}
  defp outcome({:ok, _other}), do: %{result: :ok}
  defp outcome(:ok), do: %{result: :ok}
  defp outcome({:error, reason}), do: %{result: :error, reason: reason}

  @doc """
  The URL of `file`'s variant of a preset: a thumbnail, one size of a
  `srcset`. See `Storehouse.Variants.url/3`.
  """
  @spec variant_url(Storehouse.File.t() | String.t(), atom(), keyword()) :: String.t()
  def variant_url(file, preset, opts \\ []), do: Storehouse.Variants.url(file, preset, opts)

  @doc """
  `file`'s variant of a preset, found or made once, however many ask for
  it: `{:ok, %Storehouse.File{}}`. See `Storehouse.Variants.get/3`.
  """
  @spec variant(Storehouse.File.t() | String.t(), atom(), keyword()) ::
          {:ok, Storehouse.File.t()} | {:error, term()}
  def variant(file, preset, opts \\ []), do: Storehouse.Variants.get(file, preset, opts)

  @doc "Returns the URL of the file with `key`, through the adapter (`:adapter`, or `adapter/0`)."
  @spec url(Storehouse.Adapter.key(), keyword()) :: String.t()
  def url(key, opts \\ []), do: adapter(opts).url(key)

  @doc """
  Returns a new key for a file: `yyyy/mm/<uuid>-<safe name><extension>`,
  with the year and month of now (UTC), a random UUID, and the extension
  of the checked content type (see `safe_name/2`).

  ## Examples

      iex> key = Storehouse.key("My cat (1).png", "image/png")
      iex> [_year, _month, file] = String.split(key, "/")
      iex> String.slice(file, 37..-1//1)
      "My_cat_1_.png"

      iex> "evil.svg" |> Storehouse.key("application/octet-stream") |> Path.extname()
      ".bin"

  """
  @spec key(String.t(), String.t()) :: Storehouse.Adapter.key()
  def key(name, content_type) when is_binary(name) and is_binary(content_type) do
    now = DateTime.utc_now()
    year = now.year |> Integer.to_string() |> String.pad_leading(4, "0")
    month = now.month |> Integer.to_string() |> String.pad_leading(2, "0")
    "#{year}/#{month}/#{uuid()}-#{safe_name(name, content_type)}"
  end

  @doc """
  Returns a safe file name for a key: the client's name without its
  extension, with only ASCII letters, digits, `.`, `-` and `_`, then the
  extension of the checked content type. At most #{@max_name} characters.

  Every run of other characters becomes one `_`, and a run of dots becomes
  one dot. A name with nothing left is `"file"`.

  ## Examples

      iex> Storehouse.safe_name("résumé 2026.pdf", "application/pdf")
      "r_sum_2026.pdf"

      iex> Storehouse.safe_name("photo.html", "image/png")
      "photo.png"

      iex> Storehouse.safe_name("../../etc/passwd", "application/octet-stream")
      "._._etc_passwd.bin"

      iex> Storehouse.safe_name("", "text/plain")
      "file.txt"

  """
  @spec safe_name(String.t(), String.t()) :: String.t()
  def safe_name(name, content_type) when is_binary(name) and is_binary(content_type) do
    ext = Check.extension(content_type)

    base =
      name
      |> Path.rootname()
      |> String.replace(~r/[^A-Za-z0-9._\-]+/, "_")
      |> String.replace(~r/\.{2,}/, ".")
      |> String.trim_trailing(".")

    base = if base in ["", "_"], do: "file", else: base
    binary_part(base, 0, min(byte_size(base), @max_name - byte_size(ext))) <> ext
  end

  @doc """
  Returns `true` when `key` is a valid storage key (see the module doc).

  ## Examples

      iex> Storehouse.valid_key?("2026/10/a-cat.png")
      true

      iex> Storehouse.valid_key?("2026/../../etc/passwd")
      false

      iex> Storehouse.valid_key?("/etc/passwd")
      false

  """
  @spec valid_key?(term()) :: boolean()
  def valid_key?(key) when is_binary(key) and byte_size(key) in 1..@max_key do
    key |> String.split("/") |> Enum.all?(&valid_segment?/1)
  end

  def valid_key?(_key), do: false

  @doc false
  @spec valid_segment?(String.t()) :: boolean()
  def valid_segment?(segment) when segment in ["", ".", ".."], do: false
  def valid_segment?(segment) when is_binary(segment), do: Regex.match?(@segment, segment)

  @doc """
  Returns a file name for display: control and format characters (bidi
  controls included) removed, at most #{@max_display_name} characters, and
  `"file"` when nothing is left.

  ## Examples

      iex> Storehouse.clean_name("cat\\u0000.png")
      "cat.png"

      iex> Storehouse.clean_name("a\\u202Egnp.exe")
      "agnp.exe"

  """
  @spec clean_name(term()) :: String.t()
  def clean_name(name) when is_binary(name) do
    name =
      if String.valid?(name),
        do: name,
        else: name |> String.codepoints() |> Enum.filter(&String.valid?/1) |> Enum.join()

    name
    |> String.replace(~r/[\p{Cc}\p{Cf}]/u, "")
    |> String.trim()
    |> String.slice(0, @max_display_name)
    |> case do
      "" -> "file"
      clean -> clean
    end
  end

  def clean_name(_name), do: "file"

  @doc """
  Whether `url` is safe to show and link to: `http` or `https`, or a path
  of the app (`/uploads/…`, not `//host`).

  ## Examples

      iex> Storehouse.safe_url?("/uploads/a.png")
      true

      iex> Storehouse.safe_url?("javascript:alert(1)")
      false

      iex> Storehouse.safe_url?("//evil.example/a.png")
      false

  """
  @spec safe_url?(term()) :: boolean()
  def safe_url?("/" <> rest = url) when byte_size(url) <= 2_048,
    do:
      not String.starts_with?(rest, ["/", "\\"]) and
        not String.contains?(url, ["\"", "<", ">"]) and String.printable?(url)

  def safe_url?(url) when is_binary(url) and byte_size(url) <= 2_048 do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host} when scheme in ["http", "https"] and is_binary(host) ->
        host != "" and not String.contains?(url, ["\"", "<", ">"]) and String.printable?(url)

      _other ->
        false
    end
  end

  def safe_url?(_url), do: false

  defp uuid do
    <<a::48, _version::4, b::12, _variant::2, c::62>> = :crypto.strong_rand_bytes(16)

    <<a::48, 4::4, b::12, 2::2, c::62>>
    |> Base.encode16(case: :lower)
    |> then(fn <<a::binary-8, b::binary-4, c::binary-4, d::binary-4, e::binary-12>> ->
      Enum.join([a, b, c, d, e], "-")
    end)
  end
end
