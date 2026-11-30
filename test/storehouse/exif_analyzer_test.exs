defmodule Storehouse.ExifAnalyzerTest do
  use ExUnit.Case, async: true

  alias Storehouse.Analyzer.{EditMetadata, Exif}
  alias Storehouse.Memory

  @exif Path.expand("../fixtures/exif", __DIR__)

  setup do
    Memory.checkout()
    :ok
  end

  defp stored(path, steps), do: Storehouse.store(path, adapter: Memory, analyze: steps)

  defp jpeg_with_fractions(dir) do
    ifd0 = 8
    exif_ifd = ifd0 + 2 + 2 * 12 + 4
    make = exif_ifd + 2 + 2 * 12 + 4
    f_number = make + 8
    exposure = f_number + 8

    tiff =
      <<"II", 42::little-16, ifd0::little-32>> <>
        <<2::little-16>> <>
        <<0x010F::little-16, 2::little-16, 8::little-32, make::little-32>> <>
        <<0x8769::little-16, 4::little-16, 1::little-32, exif_ifd::little-32>> <>
        <<0::little-32>> <>
        <<2::little-16>> <>
        <<0x829D::little-16, 5::little-16, 1::little-32, f_number::little-32>> <>
        <<0x829A::little-16, 5::little-16, 1::little-32, exposure::little-32>> <>
        <<0::little-32>> <>
        "FUJI\0\0\0\0" <>
        <<28::little-32, 10::little-32>> <> <<1::little-32, 250::little-32>>

    app1 = "Exif\0\0" <> tiff
    sof = <<0xFF, 0xC0, 17::16, 8, 2::16, 3::16, 3, 1, 0x11, 0, 2, 0x11, 0, 3, 0x11, 0>>
    jpeg = <<0xFF, 0xD8, 0xFF, 0xE1, byte_size(app1) + 2::16>> <> app1 <> sof <> <<0xFF, 0xD9>>

    path = Path.join(dir, "fractions.jpg")
    File.write!(path, jpeg)
    path
  end

  test "a JPEG's camera, exposure and dates, never where it was taken" do
    {:ok, file} = stored(Path.join(@exif, "camera.jpg"), [Exif])

    assert %{"make" => "Maker", "model" => "Camera One", "iso" => 200, "orientation" => 6} =
             tags = Storehouse.File.analyzed(file, "exif")

    assert tags["date_time_original"] == "2026:10:01 10:00:00"
    refute Enum.any?(Map.keys(tags), &String.contains?(&1, "gps"))
  end

  @tag :tmp_dir
  test "fractions as numbers, and text without the NULs cameras pad it with", %{tmp_dir: dir} do
    file =
      struct(Storehouse.File, content_type: "image/jpeg", key: "k", url: "u", name: "n", bytes: 1)

    assert {:ok, %{"make" => "FUJI", "f_number" => 2.8, "exposure_time" => 0.004}} =
             Exif.analyze(file, jpeg_with_fractions(dir), [])
  end

  test "a PNG's and a WebP's; other files skipped" do
    for name <- ["photo.png", "photo.webp"] do
      {:ok, file} = stored(Path.join(@exif, name), [Exif])

      assert %{"model" => "Phone Two", "artist" => "Old Name"} =
               Storehouse.File.analyzed(file, "exif")
    end

    {:ok, gif} = stored(Path.expand("../fixtures/small.gif", __DIR__), [Exif])
    assert %Storehouse.Analysis{status: :skipped} = gif.analysis["exif"]
  end

  test "read before EditMetadata keeps only some tags, it has the camera's" do
    keep = {EditMetadata, strip: {:keep, [:orientation]}}

    {:ok, before} = stored(Path.join(@exif, "camera.jpg"), [Exif, keep])
    assert %{"model" => "Camera One"} = Storehouse.File.analyzed(before, "exif")

    {:ok, afterwards} = stored(Path.join(@exif, "camera.jpg"), [keep, Exif])
    refute Map.has_key?(Storehouse.File.analyzed(afterwards, "exif"), "model")
  end
end
