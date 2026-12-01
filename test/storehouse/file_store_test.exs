defmodule Storehouse.FileStoreTest do
  # A file says which store it is kept in, by the store's name, in its
  # JSON too: an app with more than one store (videos in one, other files
  # in another) knows where each one is. The names are the test config's
  # (config/config.exs): private, scratch and media.
  use ExUnit.Case, async: false

  alias StorehouseTest.{PrivateFiles, Scratch}

  @fixtures Path.expand("../fixtures", __DIR__)

  setup do
    root = Path.join(System.tmp_dir!(), "storehouse-store-#{System.unique_integer([:positive])}")
    Application.put_env(:storehouse, Storehouse.Local, root: Path.join(root, "default"))
    Application.put_env(:storehouse, PrivateFiles, root: Path.join(root, "private"))

    on_exit(fn ->
      Application.delete_env(:storehouse, Storehouse.Local)
      Application.delete_env(:storehouse, PrivateFiles)
      File.rm_rf!(root)
    end)
  end

  defp store(opts \\ []), do: Storehouse.store(Path.join(@fixtures, "small.png"), opts)

  test "the stores by name, with the default one" do
    assert %{"default" => Storehouse.Local, "private" => PrivateFiles, "scratch" => Scratch} =
             Storehouse.stores()

    assert Storehouse.store_name(PrivateFiles) == "private"
    assert Storehouse.store_name(:private) == "private"
    assert Storehouse.store_name(Storehouse.Local) == "default"
    assert Storehouse.store_name(StorehouseTest.Flaky) == nil

    assert Storehouse.fetch_store("private") == {:ok, PrivateFiles}
    # A module's own name, as a library of files kept it before names.
    assert Storehouse.fetch_store("StorehouseTest.PrivateFiles") == {:ok, PrivateFiles}
    assert Storehouse.fetch_store("gone") == :error
  end

  test "a stored file has its store's name: the default one, or the one given" do
    assert {:ok, %Storehouse.File{store: "default"}} = store()
    assert {:ok, %Storehouse.File{store: "private"}} = store(adapter: PrivateFiles)
    assert {:ok, %Storehouse.File{store: "private"}} = store(store: :private)
    assert {:ok, %Storehouse.File{store: "private"}} = store(store: "private")
    assert_raise ArgumentError, ~r/no store "gone"/, fn -> store(store: "gone") end
  end

  test "a renamed module keeps the name: the list changes, not the files" do
    {:ok, file} = store(store: :private)

    stores = Application.get_env(:storehouse, :stores)
    on_exit(fn -> Application.put_env(:storehouse, :stores, stores) end)
    Application.put_env(:storehouse, :stores, Keyword.put(stores, :private, Scratch))

    assert file.store == "private"
    assert Storehouse.store!(file.store) == Scratch
  end

  test "a file of a store the list leaves out has none" do
    stores = Application.get_env(:storehouse, :stores)
    on_exit(fn -> Application.put_env(:storehouse, :stores, stores) end)
    Application.put_env(:storehouse, :stores, Keyword.delete(stores, :private))

    assert {:ok, %Storehouse.File{store: nil}} = store(adapter: PrivateFiles)
  end

  test "a promoted file keeps its store" do
    {:ok, cached} = store(store: :private, cache: true)
    {:ok, file} = Storehouse.promote(cached, store: :private)
    refute Storehouse.cached?(file)
    assert file.store == "private"
  end

  test "in JSON the store is its name" do
    {:ok, file} = store(store: :private)
    assert Storehouse.File.to_map(file)["store"] == "private"
    assert Storehouse.JSON.decode!(Storehouse.JSON.encode!(file))["store"] == "private"
  end

  if Code.ensure_loaded?(Ecto.Type) do
    test "a record's column keeps the name, whether the list has it or not" do
      {:ok, file} = store(store: :private)
      params = Storehouse.Ecto.File.init([])

      {:ok, dumped} = Storehouse.Ecto.File.dump(file, nil, params)
      assert dumped["store"] == "private"

      json = dumped |> Storehouse.JSON.encode!() |> Storehouse.JSON.decode!()

      assert {:ok, %Storehouse.File{store: "private"}} =
               Storehouse.Ecto.File.load(json, nil, params)

      assert {:ok, %Storehouse.File{store: "gone"}} =
               Storehouse.Ecto.File.load(%{json | "store" => "gone"}, nil, params)

      assert {:ok, %Storehouse.File{store: nil}} =
               Storehouse.Ecto.File.load(Map.delete(json, "store"), nil, params)
    end

    test "a field's store: takes a name" do
      assert Storehouse.Ecto.store(StorehouseTest.User, :invoice) == PrivateFiles
      assert Storehouse.Ecto.store(StorehouseTest.User, :avatar) == nil
    end
  end
end
