defmodule Storehouse.StoreBytesTest do
  # A file held in memory, or sent as a data URL, checked and stored as a
  # file on the disk is.
  use ExUnit.Case, async: false

  @fixtures Path.expand("../fixtures", __DIR__)

  setup do
    root = Path.join(System.tmp_dir!(), "storehouse-bytes-#{System.unique_integer([:positive])}")
    tmp = Path.join(root, "tmp")
    Application.put_env(:storehouse, Storehouse.Local, root: Path.join(root, "files"))
    Application.put_env(:storehouse, :tmp_dir, tmp)

    on_exit(fn ->
      Application.delete_env(:storehouse, Storehouse.Local)
      Application.delete_env(:storehouse, :tmp_dir)
      File.rm_rf!(root)
    end)

    %{png: File.read!(Path.join(@fixtures, "small.png")), tmp: tmp}
  end

  defp data_url(bytes, type \\ "image/png"), do: "data:#{type};base64," <> Base.encode64(bytes)

  describe "store_bytes/2" do
    test "checks and stores them, and leaves no temporary file", %{png: png, tmp: tmp} do
      assert {:ok, %Storehouse.File{} = file} = Storehouse.store_bytes(png, name: "chart.png")

      assert file.content_type == "image/png"
      assert file.name == "chart.png"
      assert file.bytes == byte_size(png)
      assert {file.width, file.height} != {nil, nil}
      assert file.checksum == Base.encode64(:crypto.hash(:sha256, png))
      assert {:ok, ^png} = Storehouse.read(file)
      assert File.ls!(tmp) == []
    end

    test "a name is not needed: the key's extension is the checked type's", %{png: png} do
      assert {:ok, file} = Storehouse.store_bytes(png)
      assert file.name == "file"
      assert String.ends_with?(file.key, ".png")
    end

    test "takes store/2's options", %{png: png} do
      assert {:error, :not_accepted} =
               Storehouse.store_bytes(png, accept: ["application/pdf"])

      assert {:ok, file} =
               Storehouse.store_bytes(png, owner: "accounts/7", metadata: %{alt: "A chart"})

      assert String.starts_with?(file.key, "accounts/7/")
      assert file.metadata == %{"alt" => "A chart"}
    end

    test "bytes past :max_bytes are refused before any is written", %{png: png, tmp: tmp} do
      assert {:error, :too_large} = Storehouse.store_bytes(png, max_bytes: byte_size(png) - 1)
      refute File.exists?(tmp) and File.ls!(tmp) != []
    end

    test "a page is not an image for being named one" do
      assert {:ok, file} =
               Storehouse.store_bytes("<html><script>alert(1)</script>", name: "x.png")

      assert file.content_type == "application/octet-stream"
      refute String.ends_with?(file.key, ".png")
    end
  end

  describe "store_data_url/2" do
    test "decodes and stores the file, its type the claim", %{png: png} do
      assert {:ok, file} = Storehouse.store_data_url(data_url(png), name: "drawing.png")
      assert file.content_type == "image/png"
      assert {:ok, ^png} = Storehouse.read(file)
    end

    test "only the bytes make an image an image" do
      assert {:ok, file} =
               Storehouse.store_data_url(data_url("<svg onload=alert(1)>", "image/png"))

      assert file.content_type == "application/octet-stream"

      assert {:error, :not_accepted} =
               Storehouse.store_data_url(data_url("<svg/>", "image/png"),
                 accept: Storehouse.Check.images()
               )
    end

    test "parameters, upper case and line breaks, as clients send them", %{png: png} do
      encoded =
        png |> Base.encode64() |> String.split_at(20) |> Tuple.to_list() |> Enum.join("\n")

      assert {:ok, %{content_type: "image/png"}} =
               Storehouse.store_data_url("data:IMAGE/PNG;name=x.png;base64," <> encoded)
    end

    test "a URL that is not a base64 data URL is refused" do
      for url <- [
            "https://example.com/a.png",
            "data:image/png,%89PNG",
            "data:image/png;base64",
            "data:image/png;base64,not base64!"
          ] do
        assert {:error, :invalid_data_url} = Storehouse.store_data_url(url), url
      end
    end

    test "bytes past :max_bytes are refused before they are decoded", %{png: png} do
      url = data_url(png)
      assert {:error, :too_large} = Storehouse.store_data_url(url, max_bytes: byte_size(png) - 1)
      assert {:ok, _file} = Storehouse.store_data_url(url, max_bytes: byte_size(png))
    end
  end
end
