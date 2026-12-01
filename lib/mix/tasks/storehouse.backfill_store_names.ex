defmodule Mix.Tasks.Storehouse.BackfillStoreNames do
  @shortdoc "Writes their store's name into the files of records that have none"

  @moduledoc """
  Writes the name of their store into the files of a field that have none
  (`Storehouse.Ecto.backfill_store_names/4`), with its progress: the files
  kept before files had their store. With no `--field`, `--schema` is a
  library of files, whose rows that keep their store's module get its
  name.

      mix storehouse.backfill_store_names --repo MyApp.Repo --schema MyApp.User --field avatar
      mix storehouse.backfill_store_names --repo MyApp.Repo --schema Storehouse.Ecto.Blob

  Each batch of records is a job of the app's runner; `--now` does them
  here. It does only what is missing, so it can be stopped and run again.

  ## Options

    * `--repo`, `--schema` - the records.
    * `--field` - their field of files; none for a library of files.
    * `--store` - the name to give the files, in place of their field's.
    * `--now` - do the batches here, not as jobs.
    * `--batch-size` - records read at a time. The default is 500.
    * `--after` - the primary key to start after.
  """

  use Mix.Task

  alias Mix.Tasks.Storehouse.Move

  # Storehouse.Ecto is there when the app has Ecto.
  @compile {:no_warn_undefined, Storehouse.Ecto}

  @requirements ["app.start"]
  @switches [
    repo: :string,
    schema: :string,
    field: :string,
    store: :string,
    now: :boolean,
    batch_size: :integer,
    after: :string
  ]

  @impl Mix.Task
  def run(args) do
    {opts, _args} = OptionParser.parse!(args, strict: @switches)
    {repo, schema, field} = Move.records!(opts)
    run_opts = Move.run_opts(opts) ++ Keyword.take(opts, [:store])

    {:ok, summary} = Storehouse.Ecto.backfill_store_names(repo, schema, field, run_opts)
    Move.report(summary, opts, "given their store's name")
  end
end
