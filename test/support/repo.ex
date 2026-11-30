if Code.ensure_loaded?(Ecto.Adapters.SQL) do
  # StorehouseTest.Repo itself is defined by test_helper.exs, on the
  # database DATABASE_URL names: PostgreSQL, MySQL or SQLite.
  defmodule StorehouseTest.DB do
    @moduledoc "The database of Storehouse.Ecto's tests, from DATABASE_URL."

    @doc "The Ecto adapter of a DATABASE_URL: postgres://, mysql://, or sqlite:PATH."
    def adapter(url) do
      case URI.parse(url).scheme do
        scheme when scheme in ["postgres", "postgresql", "ecto"] -> Ecto.Adapters.Postgres
        "mysql" -> Ecto.Adapters.MyXQL
        "sqlite" -> Ecto.Adapters.SQLite3
      end
    end

    @doc "The repo's config for a DATABASE_URL."
    def config(url) do
      case adapter(url) do
        Ecto.Adapters.SQLite3 -> [database: String.replace_prefix(url, "sqlite:", "")]
        _adapter -> [url: url]
      end
    end

    @doc "The test repo's adapter."
    def adapter, do: repo().__adapter__()

    # Defined by test_helper.exs, after this module compiles.
    defp repo, do: Module.concat(StorehouseTest, Repo)

    @doc "Oban's options on the test database: its engine for MySQL and SQLite."
    def oban(opts) do
      case adapter() do
        Ecto.Adapters.Postgres ->
          opts

        Ecto.Adapters.MyXQL ->
          opts ++ [engine: Oban.Engines.Dolphin, notifier: Oban.Notifiers.PG, prefix: false]

        Ecto.Adapters.SQLite3 ->
          opts ++ [engine: Oban.Engines.Lite, notifier: Oban.Notifiers.PG, prefix: false]
      end
    end

    @doc "Every row of these tables deleted, the ones that refer to others first."
    def clear!(tables) do
      for table <- tables, do: repo().delete_all(table)
      :ok
    end
  end

  defmodule StorehouseTest.User do
    @moduledoc "A record with files."
    use Ecto.Schema

    schema "storehouse_users" do
      field(:name, :string)
      field(:avatar, Storehouse.Ecto.File)
      field(:photos, {:array, Storehouse.Ecto.File}, default: [])
      field(:invoice, Storehouse.Ecto.File, store: StorehouseTest.PrivateFiles)
    end
  end

  defmodule StorehouseTest.Story do
    @moduledoc "A record whose blocks refer to files of a library, in JSON."
    use Ecto.Schema

    schema "storehouse_stories" do
      field(:title, :string)
      field(:blocks, {:array, :map}, default: [])
    end
  end

  defmodule StorehouseTest.Photo do
    @moduledoc "A library of the app's own: its table, its usages, a column of its own."
    use Storehouse.Ecto.Blob.Schema, usages: "storehouse_test_photo_usages"

    alias Storehouse.Ecto.Blob.Schema, as: BlobSchema

    schema "storehouse_test_photos" do
      BlobSchema.fields()
      field(:alt_text, :string)
    end
  end
end
