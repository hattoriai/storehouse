if Code.ensure_loaded?(Ecto.Query) do
  defmodule Storehouse.Ecto.Orphans do
    @moduledoc """
    The files of a store that no record has: left behind by a record
    updated or deleted without `Storehouse.Ecto` (a `Repo.update/2`, a
    `DELETE` in SQL), or by a job that failed for good. They cost storage
    and nothing lists them.

        sources = [{MyApp.User, :avatar}, {MyApp.User, :photos}, MyApp.Photo]

        # What would go: a stream of %{key:, bytes:, modified_at:}
        Storehouse.Ecto.Orphans.find(MyApp.Repo, sources) |> Enum.to_list()

        # They go: {:ok, %{files: 12, bytes: 3_400_211}}
        Storehouse.Ecto.Orphans.delete(MyApp.Repo, sources)

    `mix storehouse.orphans` does the same from the command line.

    ## Sources

    Every place a record keeps a file of the store, so that none of them
    is taken for an orphan:

      * `{schema, field}` - a field of files (`Storehouse.Ecto.File`, or a
        list of them).
      * `schema` - a library of files (`Storehouse.Ecto.Blob`, or a schema of
        `use Storehouse.Ecto.Blob.Schema`): the keys of its rows.

    A file the app keeps the key of anywhere else (a column of its own, a
    URL in a text, a preview it stored) is kept with `:keep`. A source
    left out makes its files orphans: list them with `find/3`, and look,
    before `delete/3` deletes anything.

    ## What is never an orphan

      * a file newer than `:older_than`: an upload whose record is not
        saved yet;
      * a file whose age the store does not say;
      * the temporary files (`Storehouse.cache_prefix/0`) and the expiring
        ones (`Storehouse.expiring_prefix/0`), which `Storehouse.Sweeper`
        or a bucket's lifecycle rule removes;
      * the variants (`Storehouse.Variants`), which go with their original.

    ## Options

      * `:adapter` - the store. The default is `Storehouse.adapter/0`.
      * `:prefix` - only the files under it. The default is every file.
      * `:older_than` - in seconds. The default is a day.
      * `:keep` - a function of a key: `true` keeps it.
      * `:batch_size` - records read at a time. The default is 1000.

    The keys of every record are held in memory while the store is listed:
    some tens of megabytes for a million files.
    """

    import Ecto.Query, only: [from: 2]

    @type source :: {module(), atom()} | module()
    @type orphan :: %{key: String.t(), bytes: non_neg_integer(), modified_at: DateTime.t()}

    @doc "The store's files that no source has, as a stream (`Storehouse.list/2`'s)."
    @spec find(module(), [source()], keyword()) :: Enumerable.t()
    def find(repo, sources, opts \\ []) do
      used = used(repo, sources, opts)
      adapter = Keyword.get_lazy(opts, :adapter, &Storehouse.adapter/0)
      cutoff = DateTime.add(DateTime.utc_now(), -Keyword.get(opts, :older_than, 86_400))
      keep = Keyword.get(opts, :keep, fn _key -> false end)

      skipped = [
        Storehouse.cache_prefix(),
        Storehouse.expiring_prefix(),
        Storehouse.Variants.config(adapter: adapter).prefix
      ]

      case Storehouse.list(Keyword.get(opts, :prefix, ""), adapter: adapter) do
        {:ok, files} ->
          Stream.filter(files, fn %{key: key} = file ->
            not String.starts_with?(key, skipped) and not MapSet.member?(used, key) and
              old?(file, cutoff) and not keep.(key)
          end)

        {:error, :invalid_prefix} ->
          raise ArgumentError, "invalid prefix: #{inspect(opts[:prefix])}"
      end
    end

    @doc """
    Deletes the store's files that no source has (`find/3`), with their
    variants. The sources are read again just before: a file a record
    began to use meanwhile (the same upload again, `:existing`) stays.
    Gives how many files went, and their bytes.
    """
    @spec delete(module(), [source()], keyword()) ::
            {:ok, %{files: non_neg_integer(), bytes: non_neg_integer()}} | {:error, term()}
    def delete(repo, sources, opts \\ []) do
      adapter = Keyword.get_lazy(opts, :adapter, &Storehouse.adapter/0)
      found = repo |> find(sources, opts) |> Enum.to_list()
      used = used(repo, sources, opts)

      found
      |> Enum.reject(&MapSet.member?(used, &1.key))
      |> Enum.reduce_while({:ok, %{files: 0, bytes: 0}}, fn file, {:ok, done} ->
        case Storehouse.delete(file.key, adapter: adapter) do
          :ok -> {:cont, {:ok, %{files: done.files + 1, bytes: done.bytes + file.bytes}}}
          {:error, reason} -> {:halt, {:error, {file.key, reason}}}
        end
      end)
    end

    defp old?(%{modified_at: %DateTime{} = at}, cutoff), do: DateTime.compare(at, cutoff) == :lt
    defp old?(_file, _cutoff), do: false

    # Every key the sources have.
    defp used(repo, sources, opts) do
      batch = Keyword.get(opts, :batch_size, 1000)

      Enum.reduce(sources, MapSet.new(), fn source, used ->
        source |> keys(repo, batch) |> Enum.into(used)
      end)
    end

    defp keys({schema, field}, repo, batch) do
      [primary] = schema.__schema__(:primary_key)

      query =
        from(r in schema,
          where: not is_nil(field(r, ^field)),
          select: {field(r, ^primary), field(r, ^field)}
        )

      query
      |> pages(repo, primary, batch)
      |> Stream.flat_map(fn {_id, files} -> files |> List.wrap() |> Enum.map(& &1.key) end)
    end

    defp keys(schema, repo, batch) when is_atom(schema) do
      [primary] = schema.__schema__(:primary_key)

      from(b in schema, select: {field(b, ^primary), b.key})
      |> pages(repo, primary, batch)
      |> Stream.map(fn {_id, key} -> key end)
    end

    # The rows `{primary key, value}` a batch at a time, in the order of
    # their primary key.
    defp pages(query, repo, primary, batch) do
      nil
      |> Stream.unfold(fn last ->
        page = from(r in query, order_by: [asc: field(r, ^primary)], limit: ^batch)
        page = if is_nil(last), do: page, else: from(r in page, where: field(r, ^primary) > ^last)

        case repo.all(page) do
          [] -> nil
          rows -> {rows, rows |> List.last() |> elem(0)}
        end
      end)
      |> Stream.flat_map(& &1)
    end
  end
end
