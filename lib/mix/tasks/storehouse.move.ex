defmodule Mix.Tasks.Storehouse.Move do
  @shortdoc "Moves the files of records from one store to another"

  @moduledoc """
  Moves the files of a field from one store to another, with the records
  that have them (`Storehouse.Ecto.move/4`), with its progress: each file
  is copied, its record then says the new store, and the old copy is
  deleted. With no `--field`, `--schema` is a library of files.

      mix storehouse.move --repo MyApp.Repo --schema MyApp.User --field avatar --from s3 --to r2

  Each batch of records is a job of the app's runner; `--now` does them
  here. It does only what is missing, so it can be stopped and run again.
  For a part of the records, call `Storehouse.Ecto.move/4` with a query.

  ## Options

    * `--repo`, `--schema` - the records.
    * `--field` - their field of files; none for a library of files.
    * `--from`, `--to` - the stores' names (`config :storehouse, stores:`).
    * `--keep` - keep the old copies.
    * `--now` - do the batches here, not as jobs.
    * `--batch-size` - records read at a time. The default is 500.
    * `--after` - the primary key to start after.
  """

  use Mix.Task

  # Storehouse.Ecto is there when the app has Ecto.
  @compile {:no_warn_undefined, Storehouse.Ecto}

  @requirements ["app.start"]
  @switches [
    repo: :string,
    schema: :string,
    field: :string,
    from: :string,
    to: :string,
    keep: :boolean,
    now: :boolean,
    batch_size: :integer,
    after: :string
  ]

  @impl Mix.Task
  def run(args) do
    {opts, _args} = OptionParser.parse!(args, strict: @switches)
    {repo, schema, field} = records!(opts)
    from = opts[:from] || Mix.raise("Give the store the files are in: --from s3")
    to = opts[:to] || Mix.raise("Give the store to move them to: --to r2")

    move_opts =
      run_opts(opts) ++ [from: from, to: to, keep: Keyword.get(opts, :keep, false)]

    {:ok, summary} = Storehouse.Ecto.move(repo, schema, field, move_opts)
    report(summary, opts, "moved")
  end

  @doc false
  def records!(opts) do
    field = if name = opts[:field], do: String.to_existing_atom(name)
    {module!(opts, :repo), module!(opts, :schema), field}
  end

  @doc false
  def run_opts(opts) do
    [
      now: Keyword.get(opts, :now, false),
      batch_size: Keyword.get(opts, :batch_size, 500),
      on_progress: &progress/1
    ] ++ if(last = opts[:after], do: [after: primary_key(last)], else: [])
  end

  @doc false
  def report(summary, opts, done) do
    Mix.shell().info(
      if opts[:now],
        do:
          "#{summary.records} records: #{summary.files} files #{done}, #{length(summary.failed)} failed.",
        else: "#{summary.records} records: #{summary.jobs} jobs given to the runner."
    )

    for {id, reason} <- summary.failed,
        do: Mix.shell().error("#{inspect(id)}: #{inspect(reason)}")

    if summary.failed != [], do: exit({:shutdown, 1})
  end

  defp progress(summary),
    do: Mix.shell().info("#{summary.records} records… (after #{inspect(summary.last)})")

  # An integer key, or another (a UUID) as it is.
  defp primary_key(text) do
    case Integer.parse(text) do
      {id, ""} -> id
      _other -> text
    end
  end

  defp module!(opts, option) do
    name = opts[option] || Mix.raise("Give --#{option}, a module: --#{option} MyApp.…")
    module = Module.concat([name])

    if Code.ensure_loaded?(module),
      do: module,
      else: Mix.raise("No module #{name} for --#{option}")
  end
end
