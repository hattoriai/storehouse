if Code.ensure_loaded?(Ecto.Query) do
  defmodule Storehouse.Ecto.Stores do
    @moduledoc """
    The store that records' files say they are in (`Storehouse.File`'s
    `:store`), set in the records: for the files kept before Storehouse
    gave it (`fill/3`), and after files moved to another store (`move/3`).
    Nothing runs them on its own: the app runs them when it chooses, or
    `mix storehouse.stores` does.

        sources = [{MyApp.User, :avatar}, {MyApp.User, :photos}, MyApp.Photo]

        # The files with no store: the store of their field.
        Storehouse.Ecto.Stores.fill(MyApp.Repo, sources)
        #=> {:ok, %{records: 1_204, files: 1_377}}

        # After `mix storehouse.copy --from MyApp.OldMedia --to MyApp.Media`.
        Storehouse.Ecto.Stores.move(MyApp.Repo, sources, from: MyApp.OldMedia, to: MyApp.Media)

    ## Sources

    As `Storehouse.Ecto.Orphans`'s:

      * `{schema, field}` - a field of files (`Storehouse.Ecto.File`, or a
        list of them).
      * `schema` - a library of files (`Storehouse.Ecto.Blob`, or a schema of
        `use Storehouse.Ecto.Blob.Schema`), whose rows have their store.

    Each record is changed on its own, locked as it is read again: a file
    a person puts in it meanwhile is never lost. A record is changed only
    when one of its files is. Only the field's column is written: not its
    `updated_at`.
    """

    import Ecto.Query, only: [from: 2]

    @type source :: {module(), atom()} | module()
    @type result :: {:ok, %{records: non_neg_integer(), files: non_neg_integer()}}

    @doc """
    Gives the files with no store the store they are in: the field's
    (its `store:`), or the default (`Storehouse.adapter/0`). A library's
    rows have theirs already.

      * `:store` - the store to give them, in place of the field's.
      * `:batch_size` - records read at a time. The default is 1000.
    """
    @spec fill(module(), [source()], keyword()) :: result()
    def fill(repo, sources, opts \\ []) do
      each(repo, sources, opts, fn schema, field ->
        store = opts[:store] || field_store(schema, field)

        {fn
           %Storehouse.File{store: nil} -> true
           _file -> false
         end, store}
      end)
    end

    @doc """
    Gives the files of one store another: after `Storehouse.copy_prefix/2`
    (or `mix storehouse.copy`) copied them there. A file with no store is
    taken to be in its field's.

      * `:from` and `:to` - the two stores, modules. Both are required.
      * `:batch_size` - records read at a time. The default is 1000.
    """
    @spec move(module(), [source()], keyword()) :: result()
    def move(repo, sources, opts) do
      from = Keyword.fetch!(opts, :from)
      to = Keyword.fetch!(opts, :to)

      each(repo, sources, Keyword.put(opts, :library, {from, to}), fn schema, field ->
        default = field_store(schema, field)
        {fn %Storehouse.File{store: store} -> (store || default) == from end, to}
      end)
    end

    defp each(repo, sources, opts, rule) do
      batch = Keyword.get(opts, :batch_size, 1000)

      Enum.reduce_while(sources, {:ok, %{records: 0, files: 0}}, fn source, {:ok, done} ->
        case source(source, repo, batch, opts, rule) do
          {:ok, %{records: records, files: files}} ->
            {:cont, {:ok, %{records: done.records + records, files: done.files + files}}}

          {:error, _reason} = error ->
            {:halt, error}
        end
      end)
    end

    defp source({schema, field}, repo, batch, _opts, rule) do
      {match?, store} = rule.(schema, field)
      [primary] = schema.__schema__(:primary_key)

      from(r in schema, where: not is_nil(field(r, ^field)), select: field(r, ^primary))
      |> ids(repo, primary, batch)
      |> Enum.reduce_while({:ok, %{records: 0, files: 0}}, fn id, {:ok, done} ->
        case record(repo, schema, primary, id, field, match?, store) do
          {:ok, 0} -> {:cont, {:ok, done}}
          {:ok, files} -> {:cont, {:ok, %{records: done.records + 1, files: done.files + files}}}
          {:error, reason} -> {:halt, {:error, {schema, id, reason}}}
        end
      end)
    end

    # A library's rows: one UPDATE, and only when files moved.
    defp source(schema, repo, _batch, opts, _rule) when is_atom(schema) do
      case opts[:library] do
        nil ->
          {:ok, %{records: 0, files: 0}}

        {from, to} ->
          {rows, _} =
            repo.update_all(from(b in schema, where: b.store == ^inspect(from)),
              set: [store: inspect(to)]
            )

          {:ok, %{records: rows, files: rows}}
      end
    end

    # The record read again, locked, and its files changed in it.
    defp record(repo, schema, primary, id, field, match?, store) do
      query =
        Storehouse.Ecto.for_update(from(r in schema, where: field(r, ^primary) == ^id), repo)

      Storehouse.Ecto.locking_transaction(repo, fn ->
        with %_{} = record <- repo.one(query),
             {value, changed} when changed > 0 <- changed(Map.get(record, field), match?, store) do
          {1, _} =
            repo.update_all(from(r in schema, where: field(r, ^primary) == ^id),
              set: [{field, value}]
            )

          changed
        else
          _none -> 0
        end
      end)
    end

    defp changed(files, match?, store) when is_list(files) do
      Enum.map_reduce(files, 0, fn file, n ->
        if match?.(file), do: {%{file | store: store}, n + 1}, else: {file, n}
      end)
    end

    defp changed(%Storehouse.File{} = file, match?, store),
      do: if(match?.(file), do: {%{file | store: store}, 1}, else: {file, 0})

    defp changed(_none, _match?, _store), do: {nil, 0}

    defp field_store(schema, field),
      do: Storehouse.Ecto.store(schema, field) || Storehouse.adapter()

    defp ids(query, repo, primary, batch) do
      nil
      |> Stream.unfold(fn last ->
        page = from(r in query, order_by: [asc: field(r, ^primary)], limit: ^batch)
        page = if is_nil(last), do: page, else: from(r in page, where: field(r, ^primary) > ^last)

        case repo.all(page) do
          [] -> nil
          ids -> {ids, List.last(ids)}
        end
      end)
      |> Stream.flat_map(& &1)
    end
  end
end
