if Code.ensure_loaded?(Ecto.Migration) do
  defmodule Storehouse.Ecto.Migrations do
    @moduledoc """
    The tables of a library of files (`Storehouse.Ecto.Blob`,
    `Storehouse.Ecto.Usage`), for a migration of the app's:

        defmodule MyApp.Repo.Migrations.AddStorehouseBlobs do
          use Ecto.Migration

          def up, do: Storehouse.Ecto.Migrations.up()
          def down, do: Storehouse.Ecto.Migrations.down()
        end

    It makes two tables:

      * `storehouse_blobs` - a file a row: its key (unique), store, owner,
        name, type, size, checksum, width, height, metadata, analysis,
        `processing_error` and timestamps, with a UUID for its id. The same
        file of the same owner is one row (a unique index of the owner and
        the checksum).
      * `storehouse_usages` - which records use each file: the blob, the
        record's table and id. A blob a record uses cannot be deleted, by
        the database's own foreign key.

    Apps that keep their files in records' columns (`Storehouse.Ecto.File`)
    need neither.

    It runs on PostgreSQL, MySQL (8.0.13 or later) and SQLite. On MySQL,
    the columns that are indexed are `VARCHAR`s, as MySQL indexes no
    `TEXT`: a key of up to 512 characters, and an owner, a record's type
    and a record's id of up to 255.

    ## Options

      * `:blobs` and `:usages` - the tables' names. The defaults are
        `"storehouse_blobs"` and `"storehouse_usages"`.
      * `:unique_checksum` - `false` lets an owner keep the same file twice.
        The default is `true`.
      * `:prefix` - the database schema (PostgreSQL's) of the tables.

    ## Before 0.5

    Tables made by an earlier version on PostgreSQL are as this one makes
    them: there is nothing to migrate.
    """

    use Ecto.Migration

    @doc "Makes the tables."
    @spec up(keyword()) :: :ok
    def up(opts \\ []) do
      blobs = Keyword.get(opts, :blobs, "storehouse_blobs")
      usages = Keyword.get(opts, :usages, "storehouse_usages")
      prefix = opts[:prefix]
      adapter = repo().__adapter__()

      create table(blobs, primary_key: false, prefix: prefix) do
        add(:id, :binary_id, primary_key: true)
        add(:key, indexed(adapter), indexed(adapter, 512, null: false))
        add(:store, :text)
        add(:owner, indexed(adapter), indexed(adapter, 255, []))
        add(:name, :text, null: false)
        add(:content_type, :text, null: false)
        add(:bytes, :bigint, null: false)
        add(:checksum, indexed(adapter), indexed(adapter, 64, []))
        add(:width, :integer)
        add(:height, :integer)
        add(:metadata, :map, null: false, default: empty_map(adapter))
        add(:analysis, :map, null: false, default: empty_map(adapter))
        add(:processing_error, :text)
        timestamps(type: :utc_datetime_usec)
      end

      create(unique_index(blobs, [:key], prefix: prefix))
      create(index(blobs, [:owner], prefix: prefix))

      if Keyword.get(opts, :unique_checksum, true) do
        # MySQL has no partial index, and its unique index lets any number
        # of rows have a NULL checksum anyway.
        where = if adapter != Ecto.Adapters.MyXQL, do: "checksum IS NOT NULL"

        create(
          unique_index(blobs, [:owner, :checksum],
            where: where,
            name: "#{blobs}_owner_checksum_index",
            prefix: prefix
          )
        )
      end

      create table(usages, primary_key: false, prefix: prefix) do
        add(
          :blob_id,
          references(blobs, type: :binary_id, on_delete: :restrict, prefix: prefix),
          primary_key: true
        )

        add(:record_type, indexed(adapter), indexed(adapter, 255, primary_key: true))
        add(:record_id, indexed(adapter), indexed(adapter, 255, primary_key: true))
        add(:inserted_at, :utc_datetime_usec, null: false, default: now(adapter))
      end

      create(index(usages, [:record_type, :record_id], prefix: prefix))
      :ok
    end

    # A column in an index: TEXT, but on MySQL, which indexes no TEXT, a
    # VARCHAR of `size` characters: its type, and its options.
    defp indexed(Ecto.Adapters.MyXQL), do: :string
    defp indexed(_adapter), do: :text

    defp indexed(Ecto.Adapters.MyXQL, size, opts), do: [size: size] ++ opts
    defp indexed(_adapter, _size, opts), do: opts

    # An empty JSON object: MySQL takes it as an expression only.
    defp empty_map(Ecto.Adapters.MyXQL), do: fragment("(JSON_OBJECT())")
    defp empty_map(_adapter), do: %{}

    defp now(Ecto.Adapters.MyXQL), do: fragment("(CURRENT_TIMESTAMP(6))")
    defp now(Ecto.Adapters.SQLite3), do: fragment("(strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))")
    defp now(_postgres), do: fragment("now()")

    @doc "Drops the tables."
    @spec down(keyword()) :: :ok
    def down(opts \\ []) do
      prefix = opts[:prefix]
      drop(table(Keyword.get(opts, :usages, "storehouse_usages"), prefix: prefix))
      drop(table(Keyword.get(opts, :blobs, "storehouse_blobs"), prefix: prefix))
      :ok
    end
  end
end
