defmodule Mix.Tasks.Storehouse.Stores do
  @shortdoc "Sets the store that records' files say they are in"
  @moduledoc """
  Sets the store in records' files (`Storehouse.Ecto.Stores`): with no
  `--from`, gives the files with no store the store of their field; with
  `--from` and `--to`, gives the files of one store the other, after
  `mix storehouse.copy` copied them there.

      mix storehouse.stores --repo MyApp.Repo \\
        --field MyApp.User:avatar --field MyApp.User:photos

      mix storehouse.stores --repo MyApp.Repo \\
        --field MyApp.User:avatar --library MyApp.Photo \\
        --from MyApp.OldMedia --to MyApp.Media

  ## Options

    * `--repo` - the records' repo.
    * `--field` - a schema's field of files, as `Schema:field`; once for
      each.
    * `--library` - a library of files (`Storehouse.Ecto.Blob`, or a schema
      of the app's); once for each. Only for `--from` and `--to`: a
      library's rows have their store.
    * `--store` - with no `--from`: the store to give the files, in place
      of their field's.
    * `--from`, `--to` - the store the files were in, and the one they are
      in now.
  """

  use Mix.Task

  alias Storehouse.Ecto.Stores

  # Storehouse.Ecto is there when the app has Ecto.
  @compile {:no_warn_undefined, Storehouse.Ecto.Stores}

  @requirements ["app.start"]

  @switches [
    repo: :string,
    field: :keep,
    library: :keep,
    store: :string,
    from: :string,
    to: :string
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

    result = set(repo, sources, opts)

    case result do
      {:ok, %{records: records, files: files}} ->
        Mix.shell().info("#{files} files in #{records} records given their store.")

      {:error, reason} ->
        Mix.raise("Stopped: #{inspect(reason)}")
    end
  end

  defp set(repo, sources, opts) do
    case {opts[:from], opts[:to]} do
      {nil, nil} ->
        store =
          if name = opts[:store], do: [store: module!(name, "--store MyApp.Files")], else: []

        Stores.fill(repo, sources, store)

      {from, to} when is_binary(from) and is_binary(to) ->
        Stores.move(repo, sources,
          from: module!(from, "--from MyApp.OldMedia"),
          to: module!(to, "--to MyApp.Media")
        )

      _one ->
        Mix.raise("Give both --from and --to, or neither")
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
end
