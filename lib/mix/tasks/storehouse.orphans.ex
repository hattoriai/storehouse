defmodule Mix.Tasks.Storehouse.Orphans do
  @shortdoc "Lists, or deletes, the stored files that no record has"
  @moduledoc """
  Lists the files of a store that no record has (`Storehouse.Ecto.Orphans`),
  and with `--delete`, deletes them.

      mix storehouse.orphans --repo MyApp.Repo \\
        --field MyApp.User:avatar --field MyApp.User:photos --library MyApp.Photo

  Give every place a record keeps a file: a file of a source left out is
  taken for an orphan. List them first, and look, before `--delete`.

  ## Options

    * `--repo` - the records' repo.
    * `--field` - a schema's field of files, as `Schema:field`; once for
      each.
    * `--library` - a library of files (`Storehouse.Ecto.Blob`, or a schema
      of the app's); once for each.
    * `--store` - the store, by name (`config :storehouse, stores:`). The
      default is `Storehouse.adapter/0`.
    * `--prefix` - only the files under it.
    * `--older-than` - in seconds: newer files are never orphans. The
      default is a day.
    * `--delete` - delete them, with their variants.
  """

  use Mix.Task

  alias Storehouse.Ecto.Orphans

  # Storehouse.Ecto is there when the app has Ecto.
  @compile {:no_warn_undefined, Storehouse.Ecto.Orphans}

  @requirements ["app.start"]

  @switches [
    repo: :string,
    field: :keep,
    library: :keep,
    store: :string,
    prefix: :string,
    older_than: :integer,
    delete: :boolean
  ]

  @impl Mix.Task
  def run(args) do
    {opts, _args} = OptionParser.parse!(args, strict: @switches)
    repo = module!(opts[:repo], "--repo MyApp.Repo")

    sources =
      for({:field, field} <- opts, do: field!(field)) ++
        for {:library, library} <- opts, do: module!(library, "--library MyApp.Photo")

    if sources == [],
      do:
        Mix.raise("Give the fields of files: --field MyApp.User:avatar, or --library MyApp.Photo")

    orphans_opts =
      [older_than: Keyword.get(opts, :older_than, 86_400)] ++
        if(store = opts[:store], do: [store: store!(store)], else: []) ++
        if(prefix = opts[:prefix], do: [prefix: prefix], else: [])

    if opts[:delete] do
      case Orphans.delete(repo, sources, orphans_opts) do
        {:ok, %{files: files, bytes: bytes}} ->
          Mix.shell().info("#{files} files deleted, #{bytes} bytes.")

        {:error, reason} ->
          Mix.raise("Stopped: #{inspect(reason)}")
      end
    else
      {files, bytes} =
        repo
        |> Orphans.find(sources, orphans_opts)
        |> Enum.reduce({0, 0}, fn file, {files, bytes} ->
          Mix.shell().info("#{file.key}\t#{file.bytes}\t#{DateTime.to_iso8601(file.modified_at)}")
          {files + 1, bytes + file.bytes}
        end)

      Mix.shell().info("#{files} files no record has, #{bytes} bytes. --delete deletes them.")
    end
  end

  defp field!(text) do
    case String.split(text, ":") do
      [schema, field] ->
        {module!(schema, "--field MyApp.User:avatar"), String.to_existing_atom(field)}

      _other ->
        Mix.raise("Give a field as Schema:field: --field MyApp.User:avatar")
    end
  end

  defp module!(nil, example), do: Mix.raise("Give #{example}")

  defp module!(name, example) do
    module = Module.concat([name])

    if Code.ensure_loaded?(module),
      do: module,
      else: Mix.raise("No module #{name}: #{example}")
  end

  defp store!(name) do
    case Storehouse.fetch_store(name) do
      {:ok, _store} -> name
      :error -> module!(name, "--store media")
    end
  end
end
