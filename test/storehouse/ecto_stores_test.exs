defmodule Storehouse.EctoStoresTest do
  # The store records' files say they are in: given to the files kept
  # before Storehouse gave it, and changed after files moved.
  use ExUnit.Case, async: false

  @moduletag :ecto

  import ExUnit.CaptureIO

  alias Storehouse.Ecto.{Blob, Stores}
  alias StorehouseTest.{PrivateFiles, Repo, Scratch, User}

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

  # A file as a record kept it before it had a store.
  defp old(name, opts \\ []) do
    {:ok, file} = Storehouse.store(Path.join(@fixtures, name), opts)
    %{file | store: nil}
  end

  defp user(fields), do: Repo.insert!(struct(User, fields))

  test "fill gives the files with no store their field's" do
    user =
      user(
        avatar: old("small.png"),
        photos: [old("small.gif"), old("small.webp")],
        invoice: old("small.png", adapter: PrivateFiles)
      )

    assert Repo.get!(User, user.id).avatar.store == nil

    assert {:ok, %{records: 3, files: 4}} = Stores.fill(Repo, @sources, batch_size: 1)

    user = Repo.get!(User, user.id)
    assert user.avatar.store == Storehouse.Local
    assert Enum.map(user.photos, & &1.store) == [Storehouse.Local, Storehouse.Local]
    assert user.invoice.store == PrivateFiles

    # Run again, nothing is left to give.
    assert {:ok, %{records: 0, files: 0}} = Stores.fill(Repo, @sources)
  end

  test "fill leaves a file that has its store, and gives another with :store" do
    {:ok, kept} = Storehouse.store(Path.join(@fixtures, "small.png"), adapter: PrivateFiles)
    user = user(photos: [kept, old("small.gif")])

    assert {:ok, %{records: 1, files: 1}} = Stores.fill(Repo, [{User, :photos}], store: Scratch)
    assert Enum.map(Repo.get!(User, user.id).photos, & &1.store) == [PrivateFiles, Scratch]
  end

  test "move gives the files of one store the other, and a library's rows" do
    {:ok, private} = Storehouse.store(Path.join(@fixtures, "small.png"), adapter: PrivateFiles)
    user = user(avatar: private, photos: [old("small.gif")])
    {:ok, blob} = Blob.insert(Repo, private, store: PrivateFiles)

    assert {:ok, %{records: 2, files: 2}} =
             Stores.move(Repo, [{User, :avatar}, {User, :photos}, Blob],
               from: PrivateFiles,
               to: Scratch
             )

    user = Repo.get!(User, user.id)
    assert user.avatar.store == Scratch
    # Its field's store is the default, not the one moved from.
    assert Enum.map(user.photos, & &1.store) == [nil]
    assert Repo.get!(Blob, blob.id).store == inspect(Scratch)
  end

  test "the task fills, and moves" do
    user = user(avatar: old("small.png"))

    assert capture_io(fn ->
             Mix.Tasks.Storehouse.Stores.run(
               ~w(--repo StorehouseTest.Repo --field StorehouseTest.User:avatar)
             )
           end) =~ "1 files in 1 records"

    assert Repo.get!(User, user.id).avatar.store == Storehouse.Local

    capture_io(fn ->
      Mix.Tasks.Storehouse.Stores.run(
        ~w(--repo StorehouseTest.Repo --field StorehouseTest.User:avatar --from Storehouse.Local --to StorehouseTest.Scratch)
      )
    end)

    assert Repo.get!(User, user.id).avatar.store == Scratch
  end
end
