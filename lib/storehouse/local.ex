defmodule Storehouse.Local do
  @moduledoc """
  A `Storehouse.Adapter` that keeps files in a directory on the local
  disk.

      # config/config.exs
      config :storehouse, adapter: Storehouse.Local

      # config/runtime.exs, in the :prod block
      if config_env() == :prod do
        config :storehouse, Storehouse.Local,
          root: System.get_env("UPLOADS", "/var/lib/my_app/uploads"),
          url_prefix: "/uploads"
      end

      # config/dev.exs
      config :storehouse, Storehouse.Local, root: Path.expand("../tmp/uploads", __DIR__)

    * `:root` - the directory for the files (required). In production,
      give an absolute path outside the release, from the `:prod` block of
      `config/runtime.exs` (`runtime.exs` runs in every environment, so
      outside that block it replaces the development root). A relative path
      is relative to the current working directory, and in a release the
      files would go into the release directory and be lost on the next
      deploy.
    * `:url_prefix` - the path at which the files are served. The default
      is `"/uploads"`. When `Storehouse.Local.Plug` serves the
      files, this is a path, not a full URL: the plug matches requests
      under it.

    * `:secret` - a secret of at least 32 bytes, for signed URLs
      (`Storehouse.signed_url/2`) and uploads straight from the browser
      (`Storehouse.presign_upload/4`, and in parts,
      `Storehouse.presign_multipart/4`): the plug serves and takes only what
      it signed. Give one from the environment in production, as the
      endpoint's `secret_key_base` is:

          config :storehouse, Storehouse.Local, secret: System.fetch_env!("STOREHOUSE_SECRET")

  The options may be `{module, function, args}` instead, a function that
  gives them each time they are needed (see `Storehouse.S3`).

  Serve the files with `Storehouse.Local.Plug`. Any other way to serve
  them must send `X-Content-Type-Options: nosniff`, a content type from the
  allow-list of `Storehouse.Check`, and `Content-Disposition: attachment`
  for every type that is not an image, a PDF or a video, as the plug does. A key is
  always a relative path under the root: a key that
  `Storehouse.valid_key?/1` refuses gives `{:error, :invalid_key}`, so
  a key cannot reach a file outside the root.
  """

  @behaviour Storehouse.Adapter

  @doc """
  Defines a store of its own, with a config of its own: a second bucket
  beside the first (public and private files, media on R2, files kept in
  another region).

      defmodule MyApp.PrivateFiles, do: use Storehouse.Local

      config :storehouse, MyApp.PrivateFiles, root: "/var/lib/my_app/scratch", url_prefix: "/scratch", secret: …

  The module is a `Storehouse.Adapter`: give it as `adapter:` (or a field's
  `store:`, `Storehouse.Ecto.File`), and serve its files with a plug of
  their own, `plug Storehouse.Local.Plug, store: MyApp.Scratch`. With `otp_app: :my_app`, its config is
  `config :my_app, MyApp.PrivateFiles, …`.
  """
  defmacro __using__(opts) do
    otp_app = Keyword.get(opts, :otp_app, :storehouse)

    quote do
      @behaviour Storehouse.Adapter

      @doc false
      def config, do: Storehouse.Config.get(unquote(otp_app), __MODULE__)

      @doc false
      # What the store is, for a copy made in the store itself (`Storehouse.copy/2`).
      def __store__, do: {Storehouse.Local, config()}

      @impl true
      def put(key, path, meta), do: Storehouse.Local.put(config(), key, path, meta)
      @impl true
      def url(key), do: Storehouse.Local.url(config(), key)
      @impl true
      def delete(key), do: Storehouse.Local.delete(config(), key)
      @impl true
      def presign_upload(key, meta, opts),
        do: Storehouse.Local.presign_upload(config(), key, meta, opts)

      @impl true
      def signed_url(key, opts), do: Storehouse.Local.signed_url(config(), key, opts)
      @impl true
      def read_head(key, bytes), do: Storehouse.Local.read_head(config(), key, bytes)
      @impl true
      def head(key), do: Storehouse.Local.head(config(), key)
      @impl true
      def read_range(key, first, last),
        do: Storehouse.Local.read_range(config(), key, first, last)

      @impl true
      def list(prefix), do: Storehouse.Local.list(config(), prefix)
      @impl true
      def list(prefix, opts), do: Storehouse.Local.list(config(), prefix, opts)
      @impl true
      def delete_many(keys), do: Storehouse.Local.delete_many(config(), keys)
      @impl true
      def copy(from, to), do: Storehouse.Local.copy(config(), from, to)
      @impl true
      def checksum(key), do: Storehouse.Local.checksum(config(), key)
      @impl true
      def stream_open(key, meta), do: Storehouse.Local.stream_open(config(), key, meta)
      # A stream carries its store's config.
      @impl true
      def stream_write(stream, data), do: Storehouse.Local.stream_write(stream, data)
      @impl true
      def stream_close(stream), do: Storehouse.Local.stream_close(stream)
      @impl true
      def stream_abort(stream), do: Storehouse.Local.stream_abort(stream)
      @impl true
      def multipart_start(key, meta), do: Storehouse.Local.multipart_start(config(), key, meta)
      @impl true
      def multipart_sign(key, upload_id, number, opts),
        do: Storehouse.Local.multipart_sign(config(), key, upload_id, number, opts)

      @impl true
      def multipart_put(key, upload_id, number, body),
        do: Storehouse.Local.multipart_put(config(), key, upload_id, number, body)

      @impl true
      def multipart_parts(key, upload_id),
        do: Storehouse.Local.multipart_parts(config(), key, upload_id)

      @impl true
      def multipart_complete(key, upload_id, parts),
        do: Storehouse.Local.multipart_complete(config(), key, upload_id, parts)

      @impl true
      def multipart_abort(key, upload_id),
        do: Storehouse.Local.multipart_abort(config(), key, upload_id)

      @impl true
      def multipart_uploads(prefix), do: Storehouse.Local.multipart_uploads(config(), prefix)
    end
  end

  alias Storehouse.Check

  @default_prefix "/uploads"

  # A file `stream_open/2` writes to, until `stream_close/1` renames it.
  @part ~r/\.part-\d+\z/

  # The directory of the uploads in parts, under the root: no key has an `@`.
  @multipart "@multipart"
  @upload_id ~r/\A[A-Za-z0-9_-]{22}\z/
  @part_number ~r/\A[0-9]+\z/

  @impl Storehouse.Adapter
  def put(key, path, meta), do: put(config(), key, path, meta)

  @doc false
  # Copied beside its key, then renamed into place: a reader never sees a
  # part of the file, and a copy that fails (a full disk) leaves nothing at
  # the key. A put of a key that has a file replaces it, as before.
  def put(c, key, path, _meta) do
    with {:ok, destination} <- path(c, key),
         :ok <- File.mkdir_p(Path.dirname(destination)) do
      part = destination <> ".part-" <> Integer.to_string(System.unique_integer([:positive]))

      with :ok <- File.cp(path, part),
           :ok <- File.rename(part, destination) do
        {:ok, url(c, key)}
      else
        {:error, _reason} = error ->
          _removed = File.rm(part)
          error
      end
    end
  end

  @impl Storehouse.Adapter
  def url(key), do: url(config(), key)

  @doc false
  def url(c, key) when is_binary(key), do: String.trim_trailing(url_prefix(c), "/") <> "/" <> key

  @impl Storehouse.Adapter
  def delete(key), do: delete(config(), key)

  @doc false
  def delete(c, key) do
    with {:ok, path} <- path(c, key) do
      case File.rm(path) do
        :ok -> :ok
        {:error, :enoent} -> :ok
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc """
  Returns the path on disk of the file with `key`, or
  `{:error, :invalid_key}`.
  """
  @spec path(Storehouse.Adapter.key()) :: {:ok, Path.t()} | {:error, :invalid_key}
  def path(key), do: path(config(), key)

  @doc false
  def path(c, key) do
    root = root(c)

    with true <- Storehouse.valid_key?(key),
         path = Path.expand(key, root),
         true <- String.starts_with?(path, root <> "/") do
      {:ok, path}
    else
      false -> {:error, :invalid_key}
    end
  end

  @doc """
  Returns the configured root directory, as an absolute path.

  Raises `ArgumentError` when no root is configured.
  """
  @spec root() :: Path.t()
  def root, do: root(config())

  @doc false
  def root(c) do
    case Keyword.get(c, :root) do
      root when is_binary(root) and root != "" ->
        Path.expand(root)

      _missing ->
        raise ArgumentError, """
        Storehouse.Local needs a root directory:

            config :storehouse, Storehouse.Local, root: "tmp/uploads"
        """
    end
  end

  @doc "Returns the configured URL prefix, by default `\"#{@default_prefix}\"`."
  @spec url_prefix() :: String.t()
  def url_prefix, do: url_prefix(config())

  @doc false
  def url_prefix(c), do: Keyword.get(c, :url_prefix, @default_prefix)

  @impl Storehouse.Adapter
  def presign_upload(key, meta, opts), do: presign_upload(config(), key, meta, opts)

  @doc false
  def presign_upload(c, key, meta, opts) do
    with {:ok, _path} <- path(c, key) do
      expires = System.system_time(:second) + Keyword.get(opts, :expires_in, 600)
      type = Map.fetch!(meta, :content_type)
      bytes = Map.fetch!(meta, :bytes)
      checksum = meta[:checksum]
      signature = sign(c, ["PUT", key, expires, type, bytes] ++ List.wrap(checksum))

      query =
        %{"expires" => expires, "type" => type, "bytes" => bytes, "signature" => signature}
        |> then(&if checksum, do: Map.put(&1, "checksum", checksum), else: &1)
        |> URI.encode_query()

      {:ok,
       %{method: "PUT", url: url(c, key) <> "?" <> query, headers: %{"content-type" => type}}}
    end
  end

  @impl Storehouse.Adapter
  def signed_url(key, opts), do: signed_url(config(), key, opts)

  @doc false
  def signed_url(c, key, opts) do
    with {:ok, _path} <- path(c, key) do
      expires = System.system_time(:second) + Keyword.get(opts, :expires_in, 300)
      disposition = disposition(opts)

      params =
        %{"expires" => expires, "signature" => sign(c, ["GET", key, expires, disposition])}
        |> then(&if disposition == "", do: &1, else: Map.put(&1, "disposition", disposition))

      {:ok, url(c, key) <> "?" <> URI.encode_query(params)}
    end
  end

  # `attachment; filename="board.png"`, or "" for the plug's own.
  defp disposition(opts) do
    case {opts[:disposition], opts[:filename]} do
      {nil, nil} ->
        ""

      {kind, nil} ->
        to_string(kind)

      {kind, name} ->
        ~s(#{kind || "attachment"}; filename="#{String.replace(name, ~r/[^A-Za-z0-9._\- ]/, "_")}")
    end
  end

  @impl Storehouse.Adapter
  def read_head(key, bytes), do: read_head(config(), key, bytes)

  @doc false
  def read_head(c, key, bytes) do
    with {:ok, path} <- path(c, key),
         {:ok, %File.Stat{size: size, type: :regular}} <- File.stat(path),
         {:ok, read} <- File.open(path, [:read, :binary], &IO.binread(&1, bytes)) do
      case read do
        :eof -> {:ok, "", size}
        {:error, reason} -> {:error, reason}
        head -> {:ok, head, size}
      end
    else
      {:ok, %File.Stat{}} -> {:error, :enoent}
      error -> error
    end
  end

  # The local disk keeps no type: a key's extension is its checked type's
  # (`Storehouse.key/2`), as the plug serves it.
  @impl Storehouse.Adapter
  def head(key), do: head(config(), key)

  @doc false
  def head(c, key) do
    with {:ok, path} <- path(c, key),
         {:ok, %File.Stat{size: size, type: :regular, mtime: mtime}} <-
           File.stat(path, time: :posix) do
      {:ok,
       %{
         bytes: size,
         content_type: Check.content_type(Path.extname(key)),
         checksum: nil,
         modified_at: DateTime.from_unix!(mtime)
       }}
    else
      {:ok, %File.Stat{}} -> {:error, :enoent}
      error -> error
    end
  end

  @impl Storehouse.Adapter
  def read_range(key, first, last), do: read_range(config(), key, first, last)

  @doc false
  def read_range(c, key, first, last) when first >= 0 and last >= first do
    with {:ok, path} <- path(c, key),
         true <- File.regular?(path) || {:error, :enoent},
         {:ok, read} <-
           File.open(path, [:read, :binary], &:file.pread(&1, first, last - first + 1)) do
      case read do
        {:ok, data} -> {:ok, data}
        :eof -> {:ok, ""}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  # The files under the prefix's directory, but for those of streams not
  # closed yet (`stream_open/2`), in the order of their keys.
  @impl Storehouse.Adapter
  def list(prefix), do: list(config(), prefix, [])

  @impl Storehouse.Adapter
  # The files after a key: those before are walked, not read. With a
  # config first, the store's own listing.
  def list(prefix, opts) when is_binary(prefix), do: list(config(), prefix, opts)
  def list(c, prefix) when is_list(c), do: list(c, prefix, [])

  @doc false
  def list(c, prefix, opts) do
    start = Keyword.get(opts, :after)
    root = root(c)
    dir = if String.ends_with?(prefix, "/"), do: prefix, else: Path.dirname(prefix)

    entries =
      Path.join([root, dir, "**"])
      |> Path.wildcard(match_dot: true)
      |> Enum.flat_map(fn path ->
        key = Path.relative_to(path, root)

        with true <-
               String.starts_with?(key, prefix) and not Regex.match?(@part, key) and
                 not String.starts_with?(key, @multipart <> "/"),
             true <- is_nil(start) or key > start,
             {:ok, %File.Stat{type: :regular, size: size, mtime: mtime}} <-
               File.stat(path, time: :posix) do
          [%{key: key, bytes: size, modified_at: DateTime.from_unix!(mtime)}]
        else
          _other -> []
        end
      end)
      |> Enum.sort_by(& &1.key)

    {:ok, entries}
  end

  @impl Storehouse.Adapter
  def delete_many(keys), do: delete_many(config(), keys)

  @doc false
  def delete_many(c, keys) do
    Enum.reduce_while(keys, :ok, fn key, :ok ->
      case delete(c, key) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  @impl Storehouse.Adapter
  def stream_open(key, meta), do: stream_open(config(), key, meta)

  @doc false
  def stream_open(c, key, _meta) do
    with {:ok, path} <- path(c, key),
         false <- File.exists?(path) && {:error, :eexist},
         :ok <- File.mkdir_p(Path.dirname(path)),
         part = path <> ".part-" <> Integer.to_string(System.unique_integer([:positive])),
         {:ok, io} <- File.open(part, [:write, :binary]) do
      {:ok, %{key: key, path: path, part: part, io: io, config: c}}
    end
  end

  @impl Storehouse.Adapter
  def stream_write(%{io: io} = stream, data) do
    :ok = IO.binwrite(io, data)
    {:ok, stream}
  end

  @impl Storehouse.Adapter
  def stream_close(%{io: io, part: part, path: path, key: key, config: c}) do
    with :ok <- File.close(io),
         :ok <- place(part, path) do
      {:ok, url(c, key)}
    else
      {:error, _reason} = error ->
        _removed = File.rm(part)
        error
    end
  end

  @doc false
  # A file written beside its key's put in its place, only where no file
  # is (a link, which fails on one, then the file beside it removed): two
  # writes of one key at once never replace the first.
  @spec place(Path.t(), Path.t()) :: :ok | {:error, File.posix()}
  def place(part, path) do
    with :ok <- File.ln(part, path) do
      _removed = File.rm(part)
      :ok
    end
  end

  # Uploads in parts (`Storehouse.presign_multipart/4`): each upload's
  # parts in a directory of its own under the root, `@multipart/<id>/`,
  # with the upload's key and type in `upload.json`. No key names it (a key
  # has no `@`): it is never listed or served, and it is on the files' disk,
  # for the rename that puts the file in place.

  @impl Storehouse.Adapter
  def multipart_start(key, meta), do: multipart_start(config(), key, meta)

  @doc false
  def multipart_start(c, key, meta) do
    with {:ok, _path} <- path(c, key) do
      id = Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
      dir = upload_dir(c, id)

      upload = %{
        "key" => key,
        "content_type" => Map.get(meta, :content_type, "application/octet-stream"),
        "started_at" => DateTime.to_iso8601(DateTime.utc_now())
      }

      with :ok <- File.mkdir_p(dir),
           :ok <- File.write(Path.join(dir, "upload.json"), Storehouse.JSON.encode!(upload)),
           do: {:ok, id}
    end
  end

  @impl Storehouse.Adapter
  def multipart_sign(key, upload_id, number, opts),
    do: multipart_sign(config(), key, upload_id, number, opts)

  @doc false
  # A PUT of the part to `Storehouse.Local.Plug`, at the key's URL, signed
  # with its size and checksum when they are given: the plug takes only
  # those bytes.
  def multipart_sign(c, key, upload_id, number, opts) do
    with {:ok, _dir, _upload} <- upload(c, key, upload_id) do
      expires = System.system_time(:second) + Keyword.get(opts, :expires_in, 3_600)
      {bytes, checksum} = {opts[:bytes], opts[:checksum]}
      signature = sign(c, part_signed(key, upload_id, number, expires, bytes, checksum))

      query =
        %{
          "upload_id" => upload_id,
          "part" => number,
          "expires" => expires,
          "signature" => signature
        }
        |> then(&if bytes, do: Map.put(&1, "bytes", bytes), else: &1)
        |> then(&if checksum, do: Map.put(&1, "checksum", checksum), else: &1)
        |> URI.encode_query()

      headers = if checksum, do: %{"x-amz-checksum-sha256" => checksum}, else: %{}
      {:ok, %{method: "PUT", url: url(c, key) <> "?" <> query, headers: headers}}
    end
  end

  @doc false
  # What a part's URL signs: Storehouse.Local.Plug checks it again.
  def part_signed(key, upload_id, number, expires, bytes, checksum),
    do: ["PART", key, upload_id, number, expires, bytes || "", checksum || ""]

  @impl Storehouse.Adapter
  def multipart_put(key, upload_id, number, body),
    do: multipart_put(config(), key, upload_id, number, body)

  @doc false
  def multipart_put(c, key, upload_id, number, body) do
    with {:ok, dir, _upload} <- upload(c, key, upload_id),
         received = part_receiving(dir, number),
         :ok <- File.write(received, body) do
      part_received(dir, number, received)
    end
  end

  @doc false
  # Where a part is written as it comes, beside its place: the plug's and
  # `multipart_put/5`'s.
  def part_receiving(dir, number),
    do: Path.join(dir, "#{number}.receiving-#{System.unique_integer([:positive])}")

  @doc false
  # A part written: its checksum kept beside it, and then it in its place.
  # A part sent again takes the place of the first.
  def part_received(dir, number, received) do
    checksum = Storehouse.checksum(received)
    bytes = File.stat!(received).size

    with :ok <- File.write(Path.join(dir, "#{number}.sha256"), checksum),
         :ok <- File.rename(received, Path.join(dir, Integer.to_string(number))) do
      {:ok, %{number: number, etag: checksum, bytes: bytes, checksum: checksum}}
    else
      error ->
        File.rm(received)
        error
    end
  end

  @doc false
  # The directory of an upload of `key`: `{:ok, dir, upload}`, else
  # `{:error, :enoent}`, for an id that is not one, or another key's.
  def upload(c, key, upload_id) do
    with true <- is_binary(upload_id) and Regex.match?(@upload_id, upload_id),
         dir = upload_dir(c, upload_id),
         {:ok, json} <- File.read(Path.join(dir, "upload.json")),
         {:ok, %{"key" => ^key} = upload} <- Storehouse.JSON.decode(json) do
      {:ok, dir, upload}
    else
      _other -> {:error, :enoent}
    end
  end

  defp upload_dir(c, upload_id), do: Path.join([root(c), @multipart, upload_id])

  @impl Storehouse.Adapter
  def multipart_parts(key, upload_id), do: multipart_parts(config(), key, upload_id)

  @doc false
  def multipart_parts(c, key, upload_id) do
    with {:ok, dir, _upload} <- upload(c, key, upload_id),
         {:ok, names} <- File.ls(dir) do
      parts =
        for name <- names,
            Regex.match?(@part_number, name),
            {:ok, %File.Stat{size: bytes}} <- [File.stat(Path.join(dir, name))],
            {:ok, checksum} <- [File.read(Path.join(dir, name <> ".sha256"))] do
          number = String.to_integer(name)
          %{number: number, etag: checksum, bytes: bytes, checksum: checksum}
        end

      {:ok, Enum.sort_by(parts, & &1.number)}
    end
  end

  @impl Storehouse.Adapter
  def multipart_complete(key, upload_id, parts),
    do: multipart_complete(config(), key, upload_id, parts)

  @doc false
  # The parts one after another, in a file beside the key's, then in its
  # place, as a put is; the upload's directory then goes.
  def multipart_complete(c, key, upload_id, parts) do
    with {:ok, dir, _upload} <- upload(c, key, upload_id),
         {:ok, path} <- path(c, key),
         :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- join(dir, parts, path) do
      File.rm_rf(dir)
      :ok
    end
  end

  # The parts in a file beside `path`, then in its place.
  defp join(dir, parts, path) do
    joined = path <> ".part-" <> Integer.to_string(System.unique_integer([:positive]))

    result =
      with {:ok, :ok} <- File.open(joined, [:write, :binary], &append_parts(&1, dir, parts)),
           do: place(joined, path)

    case result do
      :ok -> :ok
      {:ok, error} -> discard_joined(joined, error)
      error -> discard_joined(joined, error)
    end
  end

  defp discard_joined(joined, error) do
    File.rm(joined)
    error
  end

  defp append_parts(io, dir, parts) do
    Enum.reduce_while(Enum.sort_by(parts, & &1.number), :ok, fn part, :ok ->
      source = Path.join(dir, Integer.to_string(part.number))

      with {:ok, %File.Stat{size: size}} when size == part.bytes <- File.stat(source),
           {:ok, _copied} <- :file.copy(source, io) do
        {:cont, :ok}
      else
        _other -> {:halt, {:error, {:missing_parts, [part.number]}}}
      end
    end)
  end

  @impl Storehouse.Adapter
  def multipart_abort(key, upload_id), do: multipart_abort(config(), key, upload_id)

  @doc false
  def multipart_abort(c, key, upload_id) do
    case upload(c, key, upload_id) do
      {:ok, dir, _upload} ->
        File.rm_rf(dir)
        :ok

      {:error, :enoent} ->
        :ok
    end
  end

  @impl Storehouse.Adapter
  def multipart_uploads(prefix), do: multipart_uploads(config(), prefix)

  @doc false
  # The uploads started under `prefix` and neither completed nor given up:
  # the sweeper gives up those it finds too old.
  def multipart_uploads(c, prefix) do
    uploads =
      for dir <- Path.wildcard(Path.join([root(c), @multipart, "*"])),
          id = Path.basename(dir),
          {:ok, json} <- [File.read(Path.join(dir, "upload.json"))],
          {:ok, %{"key" => key, "started_at" => started}} <- [Storehouse.JSON.decode(json)],
          String.starts_with?(key, prefix),
          {:ok, started_at, _offset} <- [DateTime.from_iso8601(started)] do
        %{key: key, upload_id: id, started_at: started_at}
      end

    {:ok, uploads}
  end

  @impl Storehouse.Adapter
  def stream_abort(%{io: io, part: part}) do
    _closed = File.close(io)
    _removed = File.rm(part)
    :ok
  end

  @impl Storehouse.Adapter
  def copy(from, to), do: copy(config(), from, to)

  @doc false
  def copy(c, from, to), do: copy_between(c, from, c, to)

  @doc false
  # A copy from one root to another, on this disk.
  def copy_between(from_c, from, c, to) do
    with {:ok, source} <- path(from_c, from),
         {:ok, destination} <- path(c, to),
         true <- File.regular?(source) || {:error, :enoent},
         :ok <- File.mkdir_p(Path.dirname(destination)) do
      File.cp(source, destination)
    end
  end

  @impl Storehouse.Adapter
  def checksum(key), do: checksum(config(), key)

  @doc false
  def checksum(c, key) do
    with {:ok, path} <- path(c, key),
         true <- File.regular?(path) || {:error, :enoent} do
      {:ok, Storehouse.checksum(path)}
    end
  end

  @doc false
  # The signature of a request the plug takes: its parts, joined.
  def sign(c, parts) do
    :crypto.mac(:hmac, :sha256, secret(c), Enum.join(parts, "\n"))
    |> Base.url_encode64(padding: false)
  end

  @doc false
  # Whether a request's signature is this store's, for its parts, and it
  # has not expired.
  def signed?(c, parts, expires, signature) when is_binary(signature) do
    with {expires, ""} <- Integer.parse(to_string(expires)),
         true <- expires >= System.system_time(:second) do
      Plug.Crypto.secure_compare(sign(c, parts), signature)
    else
      _other -> false
    end
  end

  def signed?(_c, _parts, _expires, _signature), do: false

  defp secret(c) do
    case Keyword.get(c, :secret) do
      secret when is_binary(secret) and byte_size(secret) >= 32 ->
        secret

      _missing ->
        raise ArgumentError, """
        Storehouse.Local needs a secret of at least 32 bytes for signed URLs and uploads:

            config :storehouse, Storehouse.Local, secret: System.fetch_env!("STOREHOUSE_SECRET")
        """
    end
  end

  @doc false
  # This store's config; a store of `use Storehouse.Local` has its own.
  def config, do: Storehouse.Config.get(:storehouse, __MODULE__)

  @doc false
  def __store__, do: {__MODULE__, config()}
end
