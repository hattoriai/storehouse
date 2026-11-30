defmodule Storehouse.PreviewTest do
  # The image a PDF or a video shows in its place, its length, and its
  # variants, drawn from that image. With Poppler's pdftoppm and FFmpeg,
  # on files they wrote (LibreOffice's PDF, FFmpeg's videos).
  use ExUnit.Case, async: true

  @moduletag :media

  alias Storehouse.Analyzer.{Duration, Preview}
  alias Storehouse.Memory

  @media Path.expand("../fixtures/media", __DIR__)

  setup do
    Memory.checkout()
    :ok
  end

  defp stored(name, steps),
    do: Storehouse.store(Path.join(@media, name), adapter: Memory, analyze: steps)

  defp jpeg?(key) do
    {:ok, bytes} = Storehouse.read(key, adapter: Memory)
    match?(<<0xFF, 0xD8, 0xFF, _rest::binary>>, bytes)
  end

  test "a PDF's first page, beside its variants, and its URL" do
    assert {:ok, file} = stored("page.pdf", [Preview])
    assert file.content_type == "application/pdf"

    assert %{"key" => key, "width" => width, "height" => height, "bytes" => bytes} =
             Storehouse.File.analyzed(file, "preview")

    assert key == Storehouse.Variants.preview_key(file.key)
    assert key == "variants/#{file.key}/preview.jpg"
    # A page, upright, its largest side the default 1600.
    assert height > width and height == 1600 and bytes > 0
    assert jpeg?(key)
    assert Storehouse.preview_url(file, adapter: Memory) == Memory.url(key)
  end

  test "a video's frame, and its length: MP4, WebM, and a phone's QuickTime" do
    for {name, type, seconds} <- [
          {"small.mp4", "video/mp4", 3.0},
          {"small.webm", "video/webm", 2.0},
          {"small.mov", "video/quicktime", 2.0}
        ] do
      assert {:ok, file} = stored(name, [Preview, Duration])
      assert file.content_type == type

      assert %{"key" => key, "width" => width, "height" => height} =
               Storehouse.File.analyzed(file, "preview")

      # Never larger than the video.
      assert width <= 320 and height <= 320, name
      assert jpeg?(key)
      assert %{"seconds" => ^seconds} = Storehouse.File.analyzed(file, "duration")
    end
  end

  test ":max_side, and a video's frame at :at" do
    assert {:ok, file} = stored("page.pdf", [{Preview, max_side: 200}])
    assert %{"width" => width, "height" => 200} = Storehouse.File.analyzed(file, "preview")
    assert width < 200

    assert {:ok, file} = stored("small.mp4", [{Preview, at: 2.5}])
    assert %{"width" => 320, "height" => 240} = Storehouse.File.analyzed(file, "preview")
  end

  test "an image is its own preview, and other files have none: skipped" do
    harbour = Path.expand("../fixtures/harbour.jpg", __DIR__)
    {:ok, image} = Storehouse.store(harbour, adapter: Memory, analyze: [Preview, Duration])

    assert %Storehouse.Analysis{status: :skipped} = image.analysis["preview"]
    assert %Storehouse.Analysis{status: :skipped} = image.analysis["duration"]
    assert Storehouse.preview_url(image, adapter: Memory) == nil
  end

  test "without the program, the step fails, saying which, and nothing is stored" do
    assert {:ok, file} = stored("page.pdf", [{Preview, pdftoppm: "no-such-pdftoppm"}])

    assert %Storehouse.Analysis{status: :failed, error: error} = file.analysis["preview"]
    assert error =~ ~s({:not_installed, "no-such-pdftoppm"})

    assert {:error, :enoent} =
             Storehouse.read(Storehouse.Variants.preview_key(file.key), adapter: Memory)
  end

  test "a file that is not what its type says: the step fails" do
    path = Path.join(System.tmp_dir!(), "broken-#{System.unique_integer([:positive])}.pdf")
    File.write!(path, "%PDF-1.4 not really a document")
    on_exit(fn -> File.rm(path) end)

    assert {:ok, file} = Storehouse.store(path, adapter: Memory, analyze: [Preview])

    assert %Storehouse.Analysis{status: :failed, error: error} = file.analysis["preview"]
    assert error =~ ~s({"pdftoppm", )
  end

  test "a PDF's variants are drawn from its preview" do
    {:ok, file} = stored("page.pdf", [Preview])

    assert {:ok, thumb} =
             Storehouse.Variants.get(file, :thumb,
               presets: [thumb: [width: 320]],
               adapter: Memory
             )

    assert thumb.content_type == "image/jpeg" and thumb.width == 320
    assert String.starts_with?(thumb.key, "variants/#{file.key}/thumb-320-")
    assert jpeg?(thumb.key)
  end

  test "deleted with its file, with no variants configured too" do
    {:ok, file} = stored("small.mp4", [Preview])
    preview = Storehouse.Variants.preview_key(file.key)
    assert jpeg?(preview)

    :ok = Storehouse.delete(file.key, adapter: Memory)
    assert {:error, :enoent} = Storehouse.read(preview, adapter: Memory)
  end

  test "a PDF with no preview yet has no variants" do
    {:ok, file} = stored("page.pdf", [])

    assert {:error, :enoent} =
             Storehouse.Variants.get(file, :thumb,
               presets: [thumb: [width: 320]],
               adapter: Memory
             )
  end
end
