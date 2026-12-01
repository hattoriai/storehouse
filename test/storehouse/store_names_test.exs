defmodule Storehouse.StoreNamesTest do
  # The store's name in records' files: written into the files kept
  # before files had their store, and changed with the files when they
  # move to another store. The names are the test config's: private,
  # scratch and media.
  use ExUnit.Case, async: false

  @moduletag :ecto

  import Ecto.Query, only: [from: 2]

  alias Mix.Tasks.Storehouse.{BackfillStoreNames, Move}
  alias Storehouse.Ecto.Blob
  alias StorehouseTest.{PrivateFiles, Repo, Scratch, User}

  @fixtures Path.expand("../fixtures", __DIR__)

  # A runner that keeps the jobs in the test's mailbox.
  defmodule Mailbox do
    @behaviour Storehouse.Runner
    @impl true
    def enqueue(job, _opts), do: send(self(), {:job, Storehouse.Job.to_map(job)}) && :ok
  end

  setup do
    root = Path.join(System.tmp_dir!(), "storehouse-names-#{System.unique_integer([:positive])}")

    for {store, dir} <- [
          {Storehouse.Local, "default"},
          {PrivateFiles, "private"},
          {Scratch, "scratch"}
        ] do
      Application.put_env(:storehouse, store, root: Path.join(root, dir))
    end

    Application.put_env(:storehouse_test, Scratch, root: Path.join(root, "scratch"))
    StorehouseTest.DB.clear!(~w(storehouse_users storehouse_usages storehouse_blobs))

    on_exit(fn ->
      for store <- [Storehouse.Local, PrivateFiles, Scratch],
          do: Application.delete_env(:storehouse, store)

      Application.delete_env(:storehouse_test, Scratch)
      File.rm_rf!(root)
    end)
  end

  defp stored(name, opts \\ []) do
    {:ok, file} = Storehouse.store(Path.join(@fixtures, name), opts)
    file
  end

  # A file as a record kept it before files had their store.
  defp old(name, opts \\ []), do: %{stored(name, opts) | store: nil}

  defp user(fields), do: Repo.insert!(struct(User, fields))

  defp there?(store, key), do: match?({:ok, _}, store.head(key))

  # The jobs the runner was given, run as a runner would: from JSON.
  defp run_jobs do
    receive do
      {:job, map} ->
        {:ok, job} = Storehouse.Job.from_map(map)
        :ok = Storehouse.Job.run(job)
        1 + run_jobs()
    after
      0 -> 0
    end
  end

  describe "backfill_store_names" do
    test "writes the field's store's name into the files that have none" do
      user =
        user(
          avatar: old("small.png"),
          photos: [old("small.gif"), stored("small.webp", store: :scratch)],
          invoice: old("small.png", store: :private)
        )

      for {field, files} <- [avatar: 1, photos: 1, invoice: 1] do
        assert {:ok, %{records: 1, files: ^files, failed: []}} =
                 Storehouse.Ecto.backfill_store_names(Repo, User, field, now: true)
      end

      user = Repo.get!(User, user.id)
      assert user.avatar.store == "default"
      assert Enum.map(user.photos, & &1.store) == ["default", "scratch"]
      assert user.invoice.store == "private"

      # Run again, nothing is left.
      assert {:ok, %{files: 0}} =
               Storehouse.Ecto.backfill_store_names(Repo, User, :photos, now: true)
    end

    test "as jobs of the runner, a batch each" do
      for _ <- 1..5, do: user(avatar: old("small.png"))

      assert {:ok, %{records: 5, jobs: 3}} =
               Storehouse.Ecto.backfill_store_names(Repo, User, :avatar,
                 runner: Mailbox,
                 batch_size: 2
               )

      assert Repo.all(from(u in User, select: u.avatar)) |> Enum.all?(&is_nil(&1.store))
      assert run_jobs() == 3
      assert Repo.all(from(u in User, select: u.avatar)) |> Enum.all?(&(&1.store == "default"))
    end

    test ":store gives another name, and an unknown one raises" do
      user = user(avatar: old("small.png"))

      assert {:ok, %{files: 1}} =
               Storehouse.Ecto.backfill_store_names(Repo, User, :avatar,
                 store: :scratch,
                 now: true
               )

      assert Repo.get!(User, user.id).avatar.store == "scratch"

      assert_raise ArgumentError, ~r/"gone" is not a store/, fn ->
        Storehouse.Ecto.backfill_store_names(Repo, User, :avatar, store: "gone")
      end
    end

    test "a library's rows that keep their store's module get its name" do
      {:ok, blob} = Blob.insert(Repo, stored("small.png", store: :private))
      assert blob.store == "private"

      # A row as a library kept it before stores had names: read as it is.
      Repo.update_all(Blob, set: [store: "StorehouseTest.PrivateFiles"])
      assert Blob.to_file(Repo.get!(Blob, blob.id)).store == "private"

      assert {:ok, %{records: 1, files: 1}} =
               Storehouse.Ecto.backfill_store_names(Repo, Blob, now: true)

      assert Repo.get!(Blob, blob.id).store == "private"
    end
  end

  describe "move" do
    test "copies each file, says the new store in its record, and deletes the old copy" do
      file = stored("small.png", store: :private)
      kept = stored("small.gif")
      user = user(avatar: file, photos: [kept])

      assert {:ok, %{files: 1}} =
               Storehouse.Ecto.move(Repo, User, :avatar, from: :private, to: :scratch, now: true)

      user = Repo.get!(User, user.id)
      assert user.avatar.store == "scratch"
      assert user.avatar.url == Scratch.url(file.key)
      assert there?(Scratch, file.key)
      refute there?(PrivateFiles, file.key)

      assert {:ok, %{files: 1}} =
               Storehouse.Ecto.move(Repo, User, :photos, from: :default, to: :scratch, now: true)

      assert Enum.map(Repo.get!(User, user.id).photos, & &1.store) == ["scratch"]
    end

    test "a file not in the store its record says fails, and its record stays" do
      # No store, so in its field's, the default: but it is in private.
      file = old("small.png", store: :private)
      user = user(avatar: file)

      assert {:ok, %{files: 0, failed: [{id, {key, :enoent}}]}} =
               Storehouse.Ecto.move(Repo, User, :avatar, from: :default, to: :scratch, now: true)

      assert {id, key} == {user.id, file.key}
      assert Repo.get!(User, user.id).avatar.store == nil
      assert there?(PrivateFiles, file.key)
    end

    test "a part at a time, by a query, both stores in use meanwhile" do
      first = user(avatar: stored("small.png", store: :private))
      second = user(avatar: stored("small.gif", store: :private))

      query = from(u in User, where: u.id == ^first.id)

      assert {:ok, %{files: 1}} =
               Storehouse.Ecto.move(Repo, query, :avatar, from: :private, to: :scratch, now: true)

      assert Repo.get!(User, first.id).avatar.store == "scratch"
      assert Repo.get!(User, second.id).avatar.store == "private"
      assert there?(PrivateFiles, second.avatar.key)
    end

    test ":keep keeps the old copies, and a move again does nothing" do
      file = stored("small.png", store: :private)
      user(avatar: file)

      opts = [from: :private, to: :scratch, keep: true, now: true]
      assert {:ok, %{files: 1}} = Storehouse.Ecto.move(Repo, User, :avatar, opts)
      assert there?(PrivateFiles, file.key) and there?(Scratch, file.key)
      assert {:ok, %{files: 0}} = Storehouse.Ecto.move(Repo, User, :avatar, opts)
    end

    test "a library's rows, as jobs" do
      {:ok, blob} = Blob.insert(Repo, stored("small.png", store: :private))

      assert {:ok, %{records: 1, jobs: 1}} =
               Storehouse.Ecto.move(Repo, Blob, from: :private, to: :scratch, runner: Mailbox)

      assert run_jobs() == 1
      assert Repo.get!(Blob, blob.id).store == "scratch"
      assert there?(Scratch, blob.key)
      refute there?(PrivateFiles, blob.key)
    end

    test "the stores must be two, and named" do
      assert_raise ArgumentError, fn ->
        Storehouse.Ecto.move(Repo, User, :avatar, from: :private, to: :private)
      end

      assert_raise ArgumentError, fn ->
        Storehouse.Ecto.move(Repo, User, :avatar, from: :private, to: "gone")
      end
    end
  end

  describe "an app with no stores: list, as before" do
    setup do
      stores = Application.get_env(:storehouse, :stores)
      Application.delete_env(:storehouse, :stores)
      on_exit(fn -> Application.put_env(:storehouse, :stores, stores) end)
    end

    test "a library keeps a store's module, and reads it, as before" do
      {:ok, blob} =
        Blob.insert(Repo, stored("small.png", adapter: PrivateFiles), store: PrivateFiles)

      assert blob.store == "StorehouseTest.PrivateFiles"
      assert Blob.to_file(Repo.get!(Blob, blob.id)).url == PrivateFiles.url(blob.key)

      {:ok, default} = Blob.insert(Repo, stored("small.gif"))
      assert default.store == "default"
      assert Blob.to_file(default).url == Storehouse.Local.url(default.key)
    end

    test "a row as before, of the default store, is read" do
      {:ok, blob} = Blob.insert(Repo, stored("small.png"))
      Repo.update_all(Blob, set: [store: "Storehouse.Local"])
      assert Blob.to_file(Repo.get!(Blob, blob.id)).url == Storehouse.Local.url(blob.key)
    end
  end

  describe "the mix tasks" do
    setup do
      Mix.shell(Mix.Shell.Process)
      on_exit(fn -> Mix.shell(Mix.Shell.IO) end)
    end

    test "backfill_store_names, then move" do
      user = user(avatar: old("small.png"))

      BackfillStoreNames.run(
        ~w(--repo StorehouseTest.Repo --schema StorehouseTest.User --field avatar --now)
      )

      assert_received {:mix_shell, :info,
                       ["1 records: 1 files given their store's name, 0 failed."]}

      assert Repo.get!(User, user.id).avatar.store == "default"

      Move.run(
        ~w(--repo StorehouseTest.Repo --schema StorehouseTest.User --field avatar --from default --to scratch --now)
      )

      assert_received {:mix_shell, :info, ["1 records: 1 files moved, 0 failed."]}
      assert Repo.get!(User, user.id).avatar.store == "scratch"
    end
  end
end
