defmodule Storehouse.Jobs.Analyze do
  @moduledoc false
  # A file's analysis steps, then the app's function with the file
  # (`Storehouse.analyze_later/3`). Its arguments hold the file, the steps
  # and the function as an Erlang term, which only the app writes.
  @behaviour Storehouse.Job

  @doc false
  def job(file, steps, opts) do
    term = Base.encode64(:erlang.term_to_binary({file, steps, opts}))
    names = Enum.map(steps, &Storehouse.Analyzer.name/1)

    Storehouse.Job.new(__MODULE__, %{"term" => term},
      unique: "analyze:#{file.key}:#{Enum.join(names, ",")}",
      max_attempts: 5
    )
  end

  @impl Storehouse.Job
  def perform(%{"term" => term}) do
    {file, steps, opts} = term |> Base.decode64!() |> :erlang.binary_to_term([:safe])
    Storehouse.analyze_now(file, steps, opts)
  end
end

defmodule Storehouse.Jobs.Delete do
  @moduledoc false
  # A file, or every file under a prefix, deleted from a store
  # (`Storehouse.delete_later/2`, `Storehouse.delete_prefix_later/2`).
  @behaviour Storehouse.Job

  @doc false
  def job(target, store),
    do: Storehouse.Job.new(__MODULE__, Map.put(target, "store", inspect(store)))

  @impl Storehouse.Job
  def perform(%{"store" => store} = args) do
    with {:ok, store} <- Storehouse.Job.module(store) do
      case args do
        %{"key" => key} -> Storehouse.delete(key, adapter: store)
        %{"prefix" => prefix} -> Storehouse.delete_prefix(prefix, adapter: store)
      end
    end
  end
end

defmodule Storehouse.Jobs.Mirror do
  @moduledoc false
  # A mirror's copy of its primary's file (`Storehouse.Mirror`).
  @behaviour Storehouse.Job

  @doc false
  def job(key, primary, mirror) do
    Storehouse.Job.new(__MODULE__, %{
      "key" => key,
      "primary" => inspect(primary),
      "mirror" => inspect(mirror)
    })
  end

  @impl Storehouse.Job
  def perform(%{"key" => key, "primary" => primary, "mirror" => mirror}) do
    with {:ok, primary} <- Storehouse.Job.module(primary),
         {:ok, mirror} <- Storehouse.Job.module(mirror),
         do: Storehouse.Mirror.sync(key, primary, mirror)
  end
end

defmodule Storehouse.Jobs.Archive do
  @moduledoc false
  # An archive made and stored (`Storehouse.Archive.store_later/3`), then
  # the app's function with it. Its arguments hold the entries and options
  # as an Erlang term, which only the app writes, and never a password,
  # only the function that gives it.
  @behaviour Storehouse.Job

  @doc false
  def job(entries, key, opts) do
    term = Base.encode64(:erlang.term_to_binary({entries, key, opts}))
    Storehouse.Job.new(__MODULE__, %{"term" => term}, unique: "archive:#{key}", max_attempts: 5)
  end

  @impl Storehouse.Job
  def perform(%{"term" => term}) do
    {entries, key, opts} = term |> Base.decode64!() |> :erlang.binary_to_term([:safe])
    Storehouse.Archive.store_now(entries, key, opts)
  end
end

defmodule Storehouse.Jobs.Purge do
  @moduledoc false
  # What a CDN forgets of a file deleted (`Storehouse.Purge`). Its
  # arguments hold the URLs, tags and prefixes; the purger and its
  # credentials are read from the config when it runs.
  @behaviour Storehouse.Job

  @doc false
  def job(request) do
    args = %{
      "urls" => request.urls,
      "tags" => request.tags,
      "prefixes" => request.prefixes
    }

    Storehouse.Job.new(__MODULE__, args, max_attempts: 10)
  end

  @impl Storehouse.Job
  def perform(%{"urls" => urls, "tags" => tags, "prefixes" => prefixes}),
    do: Storehouse.Purge.run(%{urls: urls, tags: tags, prefixes: prefixes})
end

defmodule Storehouse.Jobs.Warm do
  @moduledoc false
  # A file's sizes made before a visitor asks for them
  # (`Storehouse.Responsive.warm_later/3`). Its arguments hold the file,
  # the presets and the options as an Erlang term, which only the app
  # writes.
  @behaviour Storehouse.Job

  @doc false
  def job(file, presets, opts) do
    term = Base.encode64(:erlang.term_to_binary({file, presets, opts}))

    Storehouse.Job.new(__MODULE__, %{"term" => term},
      unique: "warm:#{file.key}:#{Enum.join(presets, ",")}",
      max_attempts: 3
    )
  end

  @impl Storehouse.Job
  def perform(%{"term" => term}) do
    {file, presets, opts} = term |> Base.decode64!() |> :erlang.binary_to_term([:safe])

    with {:ok, _count} <- Storehouse.Responsive.warm(file, presets, opts), do: :ok
  end
end

# Storehouse.Ecto's: there when the app has Ecto.
if Code.ensure_loaded?(Ecto) do
  defmodule Storehouse.Jobs.StoreNames do
    @moduledoc false
    # A batch of `Storehouse.Ecto.backfill_store_names/4` or `move/4`: the
    # records of its ids, each read again and locked. A record that fails
    # fails the job, which is tried again: the records done are not done
    # twice. Its arguments are an Erlang term only the app writes.
    @behaviour Storehouse.Job

    alias Storehouse.Ecto.StoreNames

    @doc false
    def job(batch) do
      term = Base.encode64(:erlang.term_to_binary(batch))
      Storehouse.Job.new(__MODULE__, %{"term" => term}, max_attempts: 5)
    end

    @impl Storehouse.Job
    def perform(%{"term" => term}) do
      {kind, repo, schema, field, ids, params} =
        term |> Base.decode64!() |> :erlang.binary_to_term([:safe])

      case StoreNames.perform(kind, repo, schema, field, ids, params) do
        {_files, []} -> :ok
        {_files, failed} -> {:error, {:failed, failed}}
      end
    end
  end

  defmodule Storehouse.Jobs.Release do
    @moduledoc false
    # Deletes the files a record let go of in a transaction once it has
    # committed. A file the record still has means not committed yet: the
    # job fails and is retried. After a rollback it keeps failing, and the
    # file stays. Its arguments are an Erlang term only the app writes.
    @behaviour Storehouse.Job

    @doc false
    def job(repo, %schema{} = record, field, keys, store) do
      primary = Ecto.primary_key(record)
      term = Base.encode64(:erlang.term_to_binary({repo, schema, primary, field, keys, store}))
      Storehouse.Job.new(__MODULE__, %{"term" => term}, max_attempts: 8)
    end

    @impl Storehouse.Job
    def perform(%{"term" => term}) do
      {repo, schema, primary, field, keys, store} =
        term |> Base.decode64!() |> :erlang.binary_to_term([:safe])

      kept =
        case repo.get_by(schema, primary) do
          nil -> MapSet.new()
          record -> MapSet.new(List.wrap(Map.get(record, field)), & &1.key)
        end

      {held, gone} = Enum.split_with(keys, &MapSet.member?(kept, &1))
      opts = if store, do: [adapter: store], else: []

      with :ok <- delete_all(gone, opts) do
        if held == [], do: :ok, else: {:error, {:still_in_record, held}}
      end
    end

    defp delete_all(keys, opts) do
      Enum.reduce_while(keys, :ok, fn key, :ok ->
        case Storehouse.delete(key, opts) do
          :ok -> {:cont, :ok}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
    end
  end
end
