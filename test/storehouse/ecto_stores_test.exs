defmodule Storehouse.EctoStoresTest do
  # The store's name records' files say they are in: given to the files
  # kept before files had their store, and changed after files moved. The
  # names are the test config's: private, scratch and media.
  use ExUnit.Case, async: false

  @moduletag :ecto

  import ExUnit.CaptureIO

  alias Storehouse.Ecto.{Blob, Stores}
  alias StorehouseTest.{PrivateFiles, Repo, User}

  @fixtures Path.expand("../fixtures", __DIR__)
  @sources [{User, :avatar}, {User, :photos}, {User, :invoice}]

  setup do
    root = Path.join(System.tmp_dir!(), "storehouse-stores-#{System.unique_integer([:positive])}")
    Application.put_env(:storehouse, Storehouse.Local, root: Path.join(root, "default"))
    Application.put_env(:storehouse, PrivateFiles, root: Path.join(root, "private"))
    StorehouseTest.DB.clear!(~w(storehouse_users storehouse_usages storehouse_blobs))

    on_exit(fn ->
      Application.delete_env(:storehouse, Storehouse.Local)
      Application.delete_env(:storehouse, PrivateFiles)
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

  test "fill gives the files with no store their field's" do
    user =
      user(
        avatar: old("small.png"),
        photos: [old("small.gif"), old("small.webp")],
        invoice: old("small.png", store: :private)
      )

    assert Repo.get!(User, user.id).avatar.store == nil

    assert {:ok, %{records: 3, files: 4}} = Stores.fill(Repo, @sources, batch_size: 1)

    user = Repo.get!(User, user.id)
    assert user.avatar.store == "default"
    assert Enum.map(user.photos, & &1.store) == ["default", "default"]
    assert user.invoice.store == "private"

    # Run again, nothing is left to give.
    assert {:ok, %{records: 0, files: 0}} = Stores.fill(Repo, @sources)
  end

  test "fill leaves a file that has its store, and gives another with :store" do
    user = user(photos: [stored("small.png", store: :private), old("small.gif")])

    assert {:ok, %{records: 1, files: 1}} = Stores.fill(Repo, [{User, :photos}], store: :scratch)
    assert Enum.map(Repo.get!(User, user.id).photos, & &1.store) == ["private", "scratch"]

    assert_raise ArgumentError, ~r/"gone" is not a store/, fn ->
      Stores.fill(Repo, [{User, :photos}], store: "gone")
    end
  end

  test "fill gives a library's rows that keep their store's module its name" do
    {:ok, blob} = Blob.insert(Repo, stored("small.png", store: :private))
    assert blob.store == "private"

    # A row as a library kept it before stores had names.
    Repo.update_all(Blob, set: [store: "StorehouseTest.PrivateFiles"])
    # It is read as it is meanwhile.
    assert Blob.to_file(Repo.get!(Blob, blob.id)).store == "private"

    assert {:ok, %{records: 1}} = Stores.fill(Repo, [Blob])
    assert Repo.get!(Blob, blob.id).store == "private"
  end

  test "a blob of a store the list no longer has raises, never uses another" do
    {:ok, blob} = Blob.insert(Repo, stored("small.png"))
    Repo.update_all(Blob, set: [store: "gone"])

    assert_raise ArgumentError, ~r/no store "gone"/, fn ->
      Blob.to_file(Repo.get!(Blob, blob.id))
    end
  end

  test "move gives the files of one store the other, and a library's rows" do
    private = stored("small.png", store: :private)
    user = user(avatar: private, photos: [old("small.gif")])
    {:ok, blob} = Blob.insert(Repo, private)

    assert {:ok, %{records: 2, files: 2}} =
             Stores.move(Repo, [{User, :avatar}, {User, :photos}, Blob],
               from: "private",
               to: "scratch"
             )

    user = Repo.get!(User, user.id)
    assert user.avatar.store == "scratch"
    # Its field's store is the default, not the one moved from.
    assert Enum.map(user.photos, & &1.store) == [nil]
    assert Repo.get!(Blob, blob.id).store == "scratch"

    assert_raise ArgumentError, fn -> Stores.move(Repo, [Blob], from: "scratch", to: "gone") end
  end

  test "the task fills, and moves" do
    user = user(avatar: old("small.png"))

    assert capture_io(fn ->
             Mix.Tasks.Storehouse.Stores.run(
               ~w(--repo StorehouseTest.Repo --field StorehouseTest.User:avatar)
             )
           end) =~ "1 files in 1 records"

    assert Repo.get!(User, user.id).avatar.store == "default"

    capture_io(fn ->
      Mix.Tasks.Storehouse.Stores.run(
        ~w(--repo StorehouseTest.Repo --field StorehouseTest.User:avatar --from default --to scratch)
      )
    end)

    assert Repo.get!(User, user.id).avatar.store == "scratch"
  end
end
