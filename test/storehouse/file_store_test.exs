defmodule Storehouse.FileStoreTest do
  # A file says which store it is kept in, in its JSON too: an app with
  # more than one store (videos in one, other files in another) knows
  # where each one is.
  use ExUnit.Case, async: false

  @fixtures Path.expand("../fixtures", __DIR__)

  setup do
    root = Path.join(System.tmp_dir!(), "storehouse-store-#{System.unique_integer([:positive])}")
    Application.put_env(:storehouse, Storehouse.Local, root: Path.join(root, "default"))

    Application.put_env(:storehouse, StorehouseTest.PrivateFiles,
      root: Path.join(root, "private")
    )

    on_exit(fn ->
      Application.delete_env(:storehouse, Storehouse.Local)
      Application.delete_env(:storehouse, StorehouseTest.PrivateFiles)
      File.rm_rf!(root)
    end)
  end

  defp store(opts \\ []), do: Storehouse.store(Path.join(@fixtures, "small.png"), opts)

  test "a stored file has its store: the default one, or the one given" do
    assert {:ok, %Storehouse.File{store: Storehouse.Local}} = store()

    assert {:ok, %Storehouse.File{store: StorehouseTest.PrivateFiles}} =
             store(adapter: StorehouseTest.PrivateFiles)
  end

  test "a promoted file keeps its store" do
    {:ok, cached} = store(adapter: StorehouseTest.PrivateFiles, cache: true)
    {:ok, file} = Storehouse.promote(cached, adapter: StorehouseTest.PrivateFiles)
    refute Storehouse.cached?(file)
    assert file.store == StorehouseTest.PrivateFiles
  end

  test "in JSON the store is its module's name" do
    {:ok, file} = store(adapter: StorehouseTest.PrivateFiles)
    assert Storehouse.File.to_map(file)["store"] == "StorehouseTest.PrivateFiles"

    assert Storehouse.JSON.decode!(Storehouse.JSON.encode!(file))["store"] ==
             "StorehouseTest.PrivateFiles"

    assert Storehouse.File.to_map(%{file | store: nil})["store"] == nil
  end

  if Code.ensure_loaded?(Ecto.Type) do
    test "a record's column keeps the store, and gives the module back" do
      {:ok, file} = store(adapter: StorehouseTest.PrivateFiles)
      params = Storehouse.Ecto.File.init([])

      {:ok, dumped} = Storehouse.Ecto.File.dump(file, nil, params)
      assert dumped["store"] == "StorehouseTest.PrivateFiles"

      json = dumped |> Storehouse.JSON.encode!() |> Storehouse.JSON.decode!()

      assert {:ok, %Storehouse.File{store: StorehouseTest.PrivateFiles}} =
               Storehouse.Ecto.File.load(json, nil, params)
    end

    test "a column without a store, or with a module that is gone, loads with none" do
      {:ok, file} = store()
      params = Storehouse.Ecto.File.init([])
      {:ok, dumped} = Storehouse.Ecto.File.dump(file, nil, params)

      assert {:ok, %Storehouse.File{store: nil}} =
               Storehouse.Ecto.File.load(Map.delete(dumped, "store"), nil, params)

      assert {:ok, %Storehouse.File{store: nil}} =
               Storehouse.Ecto.File.load(%{dumped | "store" => "MyApp.Gone"}, nil, params)
    end
  end
end
