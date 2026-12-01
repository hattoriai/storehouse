defmodule Storehouse.DimensionsTest do
  # An image's sides and shape, checked as its bytes give them: harbour.jpg
  # is 1200 × 800, a landscape of 3:2.
  use ExUnit.Case, async: false

  alias Storehouse.Check

  @fixtures Path.expand("../fixtures", __DIR__)
  @harbour Path.join(@fixtures, "harbour.jpg")

  setup do
    root = Path.join(System.tmp_dir!(), "storehouse-dims-#{System.unique_integer([:positive])}")
    Application.put_env(:storehouse, Storehouse.Local, root: root)

    on_exit(fn ->
      Application.delete_env(:storehouse, Storehouse.Local)
      File.rm_rf!(root)
    end)
  end

  describe "Check.dimensions/3" do
    test "the smallest and largest sides" do
      assert Check.dimensions(1200, 800, min_width: 1200, min_height: 800) == :ok
      assert Check.dimensions(1200, 800, min_width: 1201) == {:error, :too_small}
      assert Check.dimensions(1200, 800, min_height: 801) == {:error, :too_small}
      assert Check.dimensions(1200, 800, max_width: 1200, max_height: 800) == :ok
      assert Check.dimensions(1200, 800, max_width: 1199) == {:error, :too_large}
      assert Check.dimensions(1200, 800, max_height: 799) == {:error, :too_large}
    end

    test "a shape, to 1%, or square, landscape or portrait" do
      assert Check.dimensions(1920, 1080, aspect_ratio: {16, 9}) == :ok
      assert Check.dimensions(1920, 1081, aspect_ratio: {16, 9}) == :ok
      assert Check.dimensions(1920, 1200, aspect_ratio: {16, 9}) == {:error, :wrong_aspect_ratio}
      assert Check.dimensions(500, 500, aspect_ratio: :square) == :ok
      assert Check.dimensions(500, 501, aspect_ratio: :square) == :ok
      assert Check.dimensions(500, 600, aspect_ratio: :square) == {:error, :wrong_aspect_ratio}
      assert Check.dimensions(1200, 800, aspect_ratio: :landscape) == :ok
      assert Check.dimensions(1200, 800, aspect_ratio: :portrait) == {:error, :wrong_aspect_ratio}
      assert Check.dimensions(800, 1200, aspect_ratio: :portrait) == :ok
    end

    test "a file with no sides passes, and a shape not known raises" do
      assert Check.dimensions(nil, nil, min_width: 400, aspect_ratio: :square) == :ok

      assert_raise ArgumentError, ~r/aspect_ratio/, fn ->
        Check.dimensions(10, 10, aspect_ratio: 1.5)
      end
    end
  end

  test "describe/3 checks them from the bytes" do
    assert {:ok, %{width: 1200, height: 800}} = Check.describe(@harbour, nil, min_width: 1000)
    assert {:error, :too_small} = Check.describe(@harbour, nil, min_width: 2000)
    assert {:error, :wrong_aspect_ratio} = Check.describe(@harbour, nil, aspect_ratio: :square)
    assert {:ok, _} = Check.describe(@harbour, nil, aspect_ratio: {3, 2})
  end

  test "store/2 refuses an image of the wrong size, and stores nothing" do
    assert {:error, :too_small} = Storehouse.store(@harbour, min_width: 2000)
    assert {:error, :wrong_aspect_ratio} = Storehouse.store(@harbour, aspect_ratio: :portrait)

    assert {:ok, %{width: 1200}} =
             Storehouse.store(@harbour, min_width: 400, aspect_ratio: {3, 2})
  end

  if Code.ensure_loaded?(Ecto.Changeset) do
    test "Storehouse.Ecto.put_file/4 gives the field an error" do
      {:ok, file} = Storehouse.store(@harbour)
      types = %{photo: :map}

      changeset =
        {%{}, types}
        |> Ecto.Changeset.change()
        |> Storehouse.Ecto.put_file(:photo, file, aspect_ratio: :square)

      assert {"is not of the right shape", opts} = changeset.errors[:photo]
      assert opts[:reason] == :wrong_aspect_ratio

      changeset =
        {%{}, types}
        |> Ecto.Changeset.change()
        |> Storehouse.Ecto.put_file(:photo, file, min_width: 2000)

      assert {"is too small", _opts} = changeset.errors[:photo]
    end
  end
end
