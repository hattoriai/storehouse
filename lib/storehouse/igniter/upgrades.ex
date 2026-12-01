if Code.ensure_loaded?(Igniter) do
  defmodule Storehouse.Igniter.Upgrades do
    @moduledoc false
    # The changes to an app's code each version asks for, by the version
    # that asks (`mix storehouse.upgrade`). The Upgrading guide says the
    # same, for an app without Igniter.

    @doc false
    def all, do: %{"0.6.0" => [&name_stores/2]}

    alias Igniter.Project.Config

    @store_kinds [Storehouse.S3, Storehouse.Local, Storehouse.Mirror]

    @doc false
    # 0.6: files record their store by name. The app's store modules get a
    # name each in `config :storehouse, stores:`, and the notice says how
    # to write the names into the files stored before.
    def name_stores(igniter, _opts) do
      {igniter, modules} =
        Igniter.Project.Module.find_all_matching_modules(igniter, fn _module, zipper ->
          match?({:ok, _}, Igniter.Code.Module.move_to_use(zipper, @store_kinds))
        end)

      igniter
      |> configure_stores(Enum.sort(modules))
      |> Igniter.add_notice(backfill_notice(igniter))
    end

    defp configure_stores(igniter, []), do: igniter

    defp configure_stores(igniter, modules) do
      stores = Enum.map(modules, &{name(&1, modules), &1})

      Config.configure_new(
        igniter,
        "config.exs",
        :storehouse,
        [:stores],
        {:code, quote(do: unquote(stores))}
      )
    end

    # A module's last part, underscored (MyApp.PrivateFiles: private_files),
    # or more of it when two modules end the same.
    defp name(module, modules) do
      parts = Module.split(module)
      last = List.last(parts)

      if Enum.count(modules, &(List.last(Module.split(&1)) == last)) > 1,
        do: parts |> Enum.drop(1) |> Enum.map_join("_", &Macro.underscore/1) |> String.to_atom(),
        else: last |> Macro.underscore() |> String.to_atom()
    end

    # The fields of files the app's schemas have, and its libraries, as the
    # commands that write the names in.
    defp backfill_notice(igniter) do
      fields = file_fields(igniter)

      commands =
        for {schema, field} <- fields do
          "mix storehouse.backfill_store_names --repo <Repo> --schema #{schema} --field #{field}"
        end

      library =
        if uses?(igniter, "Storehouse.Ecto.Blob"),
          do: [
            "mix storehouse.backfill_store_names --repo <Repo> --schema Storehouse.Ecto.Blob"
          ],
          else: []

      case commands ++ library do
        [] ->
          "Storehouse 0.6: files record the name of their store (config :storehouse, stores:)."

        lines ->
          """
          Storehouse 0.6: files record the name of their store. The files stored
          before have none: when you choose, write the names in with

              #{Enum.join(lines, "\n    ")}

          See the Upgrading guide.
          """
      end
    end

    @field ~r/field[\s(]+:(\w+),\s*(?:\{:array,\s*)?Storehouse\.Ecto\.File\b/

    defp file_fields(igniter) do
      for {module, source} <- sources(igniter),
          [_, field] <- Regex.scan(@field, source),
          do: {module, field}
    end

    defp uses?(igniter, text),
      do: Enum.any?(sources(igniter), fn {_module, source} -> source =~ text end)

    # Each module of lib/, by its name, with its source.
    defp sources(igniter) do
      igniter
      |> Igniter.include_glob("lib/**/*.ex")
      |> Map.fetch!(:rewrite)
      |> Rewrite.sources()
      |> Enum.filter(&String.starts_with?(&1.path, "lib/"))
      |> Enum.flat_map(fn source ->
        content = Rewrite.Source.get(source, :content)

        case Regex.run(~r/defmodule\s+([\w.]+)/, content) do
          [_, module] -> [{module, content}]
          nil -> []
        end
      end)
    end
  end
end
