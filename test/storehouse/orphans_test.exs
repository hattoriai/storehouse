defmodule Storehouse.OrphansTest do
  # The stored files no record has: found, and deleted. On the database of
  # DATABASE_URL.
  use ExUnit.Case, async: false

  @moduletag :ecto

  import ExUnit.CaptureIO

  alias Storehouse.Ecto.{Blob, Orphans}
  alias StorehouseTest.{Repo, User}

  @fixtures Path.expand("../fixtures", __DIR__)
  @sources [{User, :avatar}, {User, :photos}, Blob]
  # Every file is old enough: none is newer than a minute from now.
  @old [older_than: -60]

  setup do
    root =
      Path.join(System.tmp_dir!(), "storehouse-orphans-#{System.unique_integer([:positive])}")

    Application.put_env(:storehouse, Storehouse.Local, root: root)
    StorehouseTest.DB.clear!(~w(storehouse_users storehouse_usages storehouse_blobs))

    on_exit(fn ->
      Application.delete_env(:storehouse, Storehouse.Local)
      File.rm_rf!(root)
    end)

    %{root: root}
  end

  defp stored(name, opts \\ []),
    do: elem(Storehouse.store(Path.join(@fixtures, name), opts), 1)

  # A user with an avatar and photos, a file of the library, and the files
  # no one has: one left by an update in SQL, one stored and never saved.
  defp files do
    {:ok, user} =
      %User{}
      |> Ecto.Changeset.change()
      |> Storehouse.Ecto.put_file(:avatar, stored("small.png", cache: true))
      |> Storehouse.Ecto.add_files(:photos, [stored("small.gif", cache: true)])
      |> then(&Storehouse.Ecto.insert(Repo, &1))

    {:ok, blob} = Blob.insert(Repo, stored("harbour.jpg"))

    # An avatar replaced without Storehouse.Ecto: the old one stays.
    replaced = user.avatar
    newer = stored("small.webp")
    Repo.update!(Ecto.Changeset.change(user, avatar: newer))

    %{user: user, blob: blob, replaced: replaced, never_saved: stored("small.png")}
  end

  test "the files no record has, and only those", %{root: root} do
    %{replaced: replaced, never_saved: never_saved} = files()
    # A temporary file, a form's never saved: the sweeper's, not an orphan.
    _cached = stored("small.gif", cache: true)

    found = Orphans.find(Repo, @sources, @old) |> Enum.map(& &1.key) |> Enum.sort()
    assert found == Enum.sort([replaced.key, never_saved.key])

    # A source left out: its files are orphans too. A library's rows count.
    assert length(Enum.to_list(Orphans.find(Repo, [{User, :avatar}, {User, :photos}], @old))) == 3

    # Newer than a day (the default): an upload whose record is not saved yet.
    assert Enum.to_list(Orphans.find(Repo, @sources)) == []

    # Kept by the app's own function.
    keep = &(&1 == never_saved.key)
    assert [%{key: key}] = Enum.to_list(Orphans.find(Repo, @sources, @old ++ [keep: keep]))
    assert key == replaced.key

    assert File.exists?(Path.join(root, replaced.key))
  end

  test "deleted, with how many and their bytes; the files records have stay", %{root: root} do
    %{user: user, blob: blob, replaced: replaced, never_saved: never_saved} = files()
    user = Repo.get!(User, user.id)

    assert {:ok, %{files: 2, bytes: bytes}} = Orphans.delete(Repo, @sources, @old)
    assert bytes == replaced.bytes + never_saved.bytes

    refute File.exists?(Path.join(root, replaced.key))
    refute File.exists?(Path.join(root, never_saved.key))

    for key <- [user.avatar.key, blob.key | Enum.map(user.photos, & &1.key)],
        do: assert(File.exists?(Path.join(root, key)))

    assert {:ok, %{files: 0, bytes: 0}} = Orphans.delete(Repo, @sources, @old)
  end

  test "mix storehouse.orphans lists them, and deletes them with --delete" do
    %{replaced: replaced} = files()
    Mix.Task.reenable("storehouse.orphans")

    args =
      ~w(--repo StorehouseTest.Repo --field StorehouseTest.User:avatar
         --field StorehouseTest.User:photos --library Storehouse.Ecto.Blob --older-than -60)

    listed = capture_io(fn -> Mix.Tasks.Storehouse.Orphans.run(args) end)
    assert listed =~ replaced.key
    assert listed =~ "2 files no record has"

    Mix.Task.reenable("storehouse.orphans")
    deleted = capture_io(fn -> Mix.Tasks.Storehouse.Orphans.run(args ++ ["--delete"]) end)
    assert deleted =~ "2 files deleted"
  end
end
