if Code.ensure_loaded?(Ecto.Query) do
  defmodule Storehouse.Ecto.StoreNames do
    @moduledoc false
    # Storehouse.Ecto.backfill_store_names/4 and move/4: the records of a
    # query read a batch at a time in the order of their primary key, and
    # each batch a job of the app's runner, or done here with `now: true`.
    # A batch reads each record again, locked, so that a file a person
    # puts in it meanwhile is never lost, and writes only the field's
    # column (or a blob's store), never its `updated_at`.

    import Ecto.Query, only: [from: 2]

    require Logger

    alias Storehouse.Jobs

    @doc false
    def run(kind, repo, queryable, field, opts) do
      query = Ecto.Queryable.to_query(queryable)
      {_source, schema} = query.from.source
      [primary] = schema.__schema__(:primary_key)
      params = params(kind, schema, field, opts)
      batch = Keyword.get(opts, :batch_size, 500)
      meta = %{schema: schema, field: field, kind: kind}

      :telemetry.span([:storehouse, kind], meta, fn ->
        summary =
          opts[:after]
          |> Stream.unfold(&page(repo, scoped(query, kind, field, params), primary, &1, batch))
          |> Enum.reduce(%{records: 0, files: 0, jobs: 0, failed: []}, fn ids, summary ->
            kind |> batch(repo, schema, field, ids, params, opts, summary) |> progress(ids, opts)
          end)

        summary = %{summary | failed: Enum.reverse(summary.failed)}
        {{:ok, summary}, Map.put(meta, :summary, summary)}
      end)
    end

    defp progress(summary, ids, opts) do
      if fun = opts[:on_progress], do: fun.(Map.put(summary, :last, List.last(ids)))
      summary
    end

    # What a batch needs, checked before any record is read.
    defp params(:backfill_store_names, schema, field, opts) do
      %{
        name: if(store = opts[:store], do: name!(store), else: field && field_name(schema, field))
      }
    end

    defp params(:move, schema, field, opts) do
      from = opts |> Keyword.fetch!(:from) |> to_string()
      to = opts |> Keyword.fetch!(:to) |> name!()

      if from == to,
        do: raise(ArgumentError, "a move is from one store to another, got #{inspect(to)} twice")

      %{
        from: from,
        from_store: Storehouse.store!(from),
        to: to,
        to_store: Storehouse.store!(to),
        default: field && field_name(schema, field),
        keep: Keyword.get(opts, :keep, false)
      }
    end

    # The records a run reads: those with files, or a library's rows of
    # the store.
    defp scoped(query, _kind, field, _params) when not is_nil(field),
      do: from(r in query, where: not is_nil(field(r, ^field)))

    defp scoped(query, :backfill_store_names, nil, _params),
      do: from(b in query, where: b.store not in ^Map.keys(Storehouse.stores()))

    defp scoped(query, :move, nil, %{from: from, from_store: module}),
      do: from(b in query, where: b.store in ^[from, inspect(module)])

    defp page(repo, query, primary, last, batch) do
      page = from(r in query, order_by: [asc: field(r, ^primary)], limit: ^batch)
      page = if is_nil(last), do: page, else: from(r in page, where: field(r, ^primary) > ^last)

      case repo.all(from(r in page, select: field(r, ^primary))) do
        [] -> nil
        ids -> {ids, List.last(ids)}
      end
    end

    defp batch(kind, repo, schema, field, ids, params, opts, summary) do
      summary = %{summary | records: summary.records + length(ids)}

      if opts[:now] do
        {files, failed} = perform(kind, repo, schema, field, ids, params)
        %{summary | files: summary.files + files, failed: Enum.reverse(failed, summary.failed)}
      else
        :ok =
          {kind, repo, schema, field, ids, params}
          |> Jobs.StoreNames.job()
          |> Storehouse.Runner.enqueue(opts)

        %{summary | jobs: summary.jobs + 1}
      end
    end

    @doc false
    # A batch: how many files changed, and the records that failed.
    def perform(kind, repo, schema, field, ids, params) do
      Enum.reduce(ids, {0, []}, fn id, {files, failed} ->
        case one(kind, repo, schema, field, id, params) do
          {:ok, n} -> {files + n, failed}
          {:error, reason} -> {files, [{id, reason} | failed]}
        end
      end)
    end

    defp one(:backfill_store_names, repo, schema, nil, id, _params) do
      locked(repo, schema, id, fn row ->
        case Storehouse.fetch_store(row.store) do
          {:ok, module} -> named(repo, schema, id, module)
          :error -> {:error, {:unknown_store, row.store}}
        end
      end)
    end

    defp one(:backfill_store_names, repo, schema, field, id, %{name: name}) do
      locked(repo, schema, id, fn record ->
        put_files(repo, schema, id, field, record, &is_nil(&1.store), &%{&1 | store: name})
      end)
    end

    # A row of the library: copied, then said to be in `:to`, and its old
    # copy deleted once that is committed.
    defp one(:move, repo, schema, nil, id, params) do
      with %_{key: key} <- repo.get(schema, id) || {:ok, 0},
           {:ok, _copied} <- copy(key, params) do
        repo
        |> locked(schema, id, &move_row(repo, schema, id, &1, params))
        |> forgotten([key], params)
      end
    end

    # A record's files of `:from`: copied, then said to be in `:to`, all in
    # one write, and their old copies deleted once that is committed.
    defp one(:move, repo, schema, field, id, params) do
      from? = &((&1.store || params.default) == params.from)

      with %_{} = record <- repo.get(schema, id) || {:ok, 0},
           keys = for(file <- List.wrap(Map.get(record, field)), from?.(file), do: file.key),
           :ok <- copy_all(keys, params) do
        moved? = &(from?.(&1) and &1.key in keys)
        moved = &%{&1 | store: params.to, url: params.to_store.url(&1.key)}

        repo
        |> locked(schema, id, &put_files(repo, schema, id, field, &1, moved?, moved))
        |> forgotten(keys, params)
      end
    end

    defp move_row(repo, schema, id, row, params) do
      if row.store in [params.from, inspect(params.from_store)],
        do: set_store(repo, schema, id, params.to),
        else: {:ok, 0}
    end

    defp forgotten({:ok, n} = result, keys, params) when n > 0 do
      forget(keys, params)
      result
    end

    defp forgotten(result, _keys, _params), do: result

    defp copy(key, params),
      do: Storehouse.copy(key, from: params.from_store, to: params.to_store)

    defp copy_all(keys, params) do
      Enum.reduce_while(keys, :ok, fn key, :ok ->
        case copy(key, params) do
          {:ok, _copied} -> {:cont, :ok}
          {:error, reason} -> {:halt, {:error, {key, reason}}}
        end
      end)
    end

    # The old store's copies, unless kept. One that fails to go is a file
    # no record has (`Storehouse.Ecto.Orphans`), never a record without
    # its file.
    defp forget(_keys, %{keep: true}), do: :ok

    defp forget(keys, params) do
      for key <- keys,
          {:error, reason} <- [Storehouse.delete(key, adapter: params.from_store)],
          do:
            Logger.warning(
              "Storehouse: #{key} moved, but not deleted from #{params.from}: #{inspect(reason)}"
            )

      :ok
    end

    # The record read again, locked, and `fun` given it.
    defp locked(repo, schema, id, fun) do
      [primary] = schema.__schema__(:primary_key)

      query =
        Storehouse.Ecto.for_update(from(r in schema, where: field(r, ^primary) == ^id), repo)

      result =
        Storehouse.Ecto.locking_transaction(repo, fn ->
          case repo.one(query) do
            nil -> {:ok, 0}
            record -> fun.(record)
          end
        end)

      case result do
        {:ok, {:ok, n}} -> {:ok, n}
        {:ok, {:error, reason}} -> {:error, reason}
        {:error, reason} -> {:error, reason}
      end
    end

    # The files `change?` picks changed by `change`, written in the field's
    # column alone.
    defp put_files(repo, schema, id, field, record, change?, change) do
      {value, n} = changed(Map.get(record, field), change?, change)
      if n > 0, do: write(repo, schema, id, [{field, value}])
      {:ok, n}
    end

    defp changed(files, change?, change) when is_list(files) do
      Enum.map_reduce(files, 0, fn file, n ->
        if change?.(file), do: {change.(file), n + 1}, else: {file, n}
      end)
    end

    defp changed(%Storehouse.File{} = file, change?, change),
      do: if(change?.(file), do: {change.(file), 1}, else: {file, 0})

    defp changed(nil, _change?, _change), do: {nil, 0}

    defp set_store(repo, schema, id, name) do
      write(repo, schema, id, store: name)
      {:ok, 1}
    end

    defp write(repo, schema, id, set) do
      [primary] = schema.__schema__(:primary_key)
      {1, _} = repo.update_all(from(r in schema, where: field(r, ^primary) == ^id), set: set)
    end

    defp field_name(schema, field),
      do: name!(Storehouse.Ecto.store(schema, field) || Storehouse.adapter())

    # A row of a store the list leaves out stays as it is: the app names
    # the store, and runs it again.
    defp named(repo, schema, id, module) do
      case Storehouse.store_name(module) do
        nil -> {:error, {:no_name, module}}
        name -> set_store(repo, schema, id, name)
      end
    end

    defp name!(store) do
      Storehouse.store_name(store) ||
        raise ArgumentError,
              "#{inspect(store)} is not a store of `config :storehouse, stores:` " <>
                "(#{Storehouse.stores() |> Map.keys() |> Enum.sort() |> Enum.join(", ")})"
    end
  end
end
