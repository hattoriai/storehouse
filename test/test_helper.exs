# The tests of Storehouse.S3 run against a store that speaks S3's API
# (moto, LocalStack, MinIO) at S3_ENDPOINT, and those of Storehouse.Ecto
# against the database at DATABASE_URL, PostgreSQL as CI does:
#
#     moto_server -p 4566 &
#     S3_ENDPOINT=http://127.0.0.1:4566 DATABASE_URL=postgres://postgres:postgres@localhost/storehouse_test mix test
#
# or MySQL (mysql://root:root@localhost/storehouse_test) or SQLite
# (sqlite:/tmp/storehouse_test.db).
exclude =
  [
    s3: !System.get_env("S3_ENDPOINT"),
    ecto: !System.get_env("DATABASE_URL"),
    node: !System.find_executable("node"),
    # An encrypted zip opened by 7-Zip, where it is installed.
    sevenzip: !System.find_executable("7z"),
    # A PDF's and a video's previews, with Poppler and FFmpeg.
    media: !(System.find_executable("pdftoppm") && System.find_executable("ffmpeg")),
    # A tus client: Python's tuspy, where it is installed.
    tuspy:
      System.cmd(System.get_env("STOREHOUSE_PYTHON", "python3"), ["-c", "import tusclient"],
        stderr_to_stdout: true
      )
      |> elem(1) != 0,
    # A zip past 4 GB, on the disk: STOREHOUSE_LARGE=1.
    large: !System.get_env("STOREHOUSE_LARGE")
  ]
  |> Enum.filter(&elem(&1, 1))
  |> Keyword.keys()

if url = System.get_env("DATABASE_URL") do
  adapter = StorehouseTest.DB.adapter(url)

  defmodule StorehouseTest.Repo do
    @moduledoc "The repo of Storehouse.Ecto's tests, on the database of DATABASE_URL."
    use Ecto.Repo, otp_app: :storehouse, adapter: adapter
  end

  Application.put_env(
    :storehouse,
    StorehouseTest.Repo,
    StorehouseTest.DB.config(url) ++ [pool_size: 5, log: false]
  )

  _ = adapter.storage_up(StorehouseTest.Repo.config())
  {:ok, _pid} = StorehouseTest.Repo.start_link()

  # Oban's table, for the analysis run in Oban jobs.
  defmodule StorehouseTest.ObanMigration do
    use Ecto.Migration
    def up, do: Oban.Migrations.up()
    def down, do: Oban.Migrations.down()
  end

  Ecto.Migrator.up(StorehouseTest.Repo, 1, StorehouseTest.ObanMigration, log: false)

  # A library of files: Storehouse's tables, and an app's own of its own
  # names, with a column of its own.
  defmodule StorehouseTest.LibraryMigration do
    use Ecto.Migration

    alias Storehouse.Ecto.Migrations

    def up do
      Migrations.up()

      Migrations.up(
        blobs: "storehouse_test_photos",
        usages: "storehouse_test_photo_usages"
      )

      alter(table("storehouse_test_photos"), do: add(:alt_text, :text))
    end

    def down do
      Migrations.down(
        blobs: "storehouse_test_photos",
        usages: "storehouse_test_photo_usages"
      )

      Migrations.down()
    end
  end

  Ecto.Migrator.up(StorehouseTest.Repo, 2, StorehouseTest.LibraryMigration, log: false)

  # Records with files in their columns. A list of files is an array of
  # maps on PostgreSQL, as apps made them before 0.5, and a JSON array in
  # a :map column everywhere else, as the docs say now.
  defmodule StorehouseTest.RecordsMigration do
    use Ecto.Migration

    def change do
      postgres? = repo().__adapter__() == Ecto.Adapters.Postgres

      create table(:storehouse_stories) do
        add(:title, :text)
        add(:blocks, :map, null: false)
      end

      create table(:storehouse_users) do
        add(:name, :text)
        add(:avatar, :map)
        add(:photos, if(postgres?, do: {:array, :map}, else: :map), null: false)
        add(:invoice, :map)
      end
    end
  end

  Ecto.Migrator.up(StorehouseTest.Repo, 3, StorehouseTest.RecordsMigration, log: false)
end

{:ok, _memory} = Storehouse.Memory.start_link()

ExUnit.start(exclude: exclude)
