defmodule Storehouse.CheckTest do
  use ExUnit.Case, async: true

  alias Storehouse.Check

  doctest Storehouse.Check

  setup do
    dir = Path.join(System.tmp_dir!(), "storehouse-check-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  defp describe_bytes(dir, bytes, type) do
    path = Path.join(dir, "file")
    File.write!(path, bytes)
    {:ok, description} = Check.describe(path, type)
    description
  end

  test "reads PNG, GIF, JPEG and WebP sizes from the bytes", %{dir: dir} do
    png = <<0x89, "PNG\r\n", 0x1A, "\n", 13::32, "IHDR", 640::32, 480::32, 8, 6, 0, 0, 0>>
    gif = <<"GIF89a", 10::little-16, 20::little-16, 0, 0, 0>>

    jpeg =
      <<0xFF, 0xD8, 0xFF, 0xE0, 16::16, "JFIF", 0, 1, 1, 0, 0, 1, 0, 1, 0, 0>> <>
        <<0xFF, 0xDB, 4::16, 0, 0>> <> <<0xFF, 0xC0, 17::16, 8, 300::16, 400::16, 3>>

    webp_x =
      <<"RIFF", 0::little-32, "WEBPVP8X", 10::little-32, 0::32, 99::little-24, 49::little-24>>

    webp_l = <<"RIFF", 0::little-32, "WEBPVP8L", 5::little-32, 0x2F, 0x0C0027::little-32>>

    assert %{content_type: "image/png", width: 640, height: 480} =
             describe_bytes(dir, png, "application/octet-stream")

    assert %{content_type: "image/gif", width: 10, height: 20} = describe_bytes(dir, gif, nil)

    assert %{content_type: "image/jpeg", width: 400, height: 300} =
             describe_bytes(dir, jpeg, "image/jpeg")

    assert %{content_type: "image/webp", width: 100, height: 50} = describe_bytes(dir, webp_x, "")
    assert %{content_type: "image/webp", width: 40, height: 49} = describe_bytes(dir, webp_l, "")
  end

  @png <<0x89, "PNG\r\n", 0x1A, "\n", 13::32, "IHDR", 2::32, 3::32, 8, 6, 0, 0, 0>>

  test "active and unknown claims become application/octet-stream", %{dir: dir} do
    for {bytes, claim} <- [
          {"<html><script>alert(1)</script></html>", "text/html"},
          {"<html><script>alert(1)</script></html>", "TEXT/HTML; charset=utf-8"},
          {"<html xmlns=\"http://www.w3.org/1999/xhtml\"/>", "application/xhtml+xml"},
          {"alert(1)", "text/javascript"},
          {"alert(1)", "application/javascript"},
          {"<svg xmlns=\"http://www.w3.org/2000/svg\" onload=\"alert(1)\"/>", "image/svg+xml"},
          {"<svg/>", "image/png"},
          {"<?xml version=\"1.0\"?><x/>", "text/xml"},
          {"a,b", "text/csv"},
          {"anything", "application/x-custom"},
          {"", nil}
        ] do
      assert %{content_type: "application/octet-stream", width: nil} =
               describe_bytes(dir, bytes, claim),
             "#{inspect(claim)} was kept"
    end
  end

  test "a PDF is proven by its bytes", %{dir: dir} do
    assert %{content_type: "application/pdf", bytes: 8} =
             describe_bytes(dir, "%PDF-1.7", "application/octet-stream")

    assert %{content_type: "application/octet-stream"} =
             describe_bytes(dir, "not a pdf", "application/pdf")
  end

  # The start of a WebM file: the EBML header, with the "webm" DocType.
  @webm <<0x1A, 0x45, 0xDF, 0xA3, 0x9F, 0x42, 0x86, 0x81, 0x01, 0x42, 0xF7, 0x81, 0x01, 0x42,
          0xF2, 0x81, 0x04, 0x42, 0xF3, 0x81, 0x08, 0x42, 0x82, 0x84, "webm", 0x42, 0x87, 0x81,
          0x04, 0x42, 0x85, 0x81, 0x02, 0x18, 0x53, 0x80, 0x67>>

  defp ftyp(major, compatible) do
    body = major <> <<0::32>> <> Enum.join(compatible)
    <<8 + byte_size(body)::32, "ftyp", body::binary, 0, 0, 0, 8, "free">>
  end

  test "MP4 and WebM videos are proven by their bytes", %{dir: dir} do
    assert %{content_type: "video/webm", width: nil} = describe_bytes(dir, @webm, nil)
    assert %{content_type: "video/mp4"} = describe_bytes(dir, ftyp("isom", ["isom", "avc1"]), "")
    assert %{content_type: "video/mp4"} = describe_bytes(dir, ftyp("abcd", ["mp42"]), "")

    # A phone's video: QuickTime, whatever the claim.
    for claim <- ["video/quicktime", "video/mp4", "text/html", ""] do
      assert %{content_type: "video/quicktime"} =
               describe_bytes(dir, ftyp("qt  ", ["qt  "]), claim)
    end

    assert Storehouse.Check.extension("video/quicktime") == ".mov"
    assert Storehouse.Check.inline?("video/quicktime")

    # A phone's photo has an ftyp box too: an image, never a video.
    assert %{content_type: "image/heic"} =
             describe_bytes(dir, ftyp("heic", ["mif1"]), "video/mp4")

    matroska = :binary.replace(@webm, "webm", "mkvx")

    for {bytes, claim} <- [
          {matroska, "video/webm"},
          {ftyp("M4A ", ["isom"]), "video/mp4"},
          {ftyp("abcd", ["abcd"]), "video/mp4"},
          {<<0x1A, 0x45, 0xDF, 0xA3>>, "video/webm"},
          {<<0::32, "ftyp">>, "video/mp4"},
          {"not a video", "video/mp4"}
        ] do
      assert %{content_type: "application/octet-stream"} = describe_bytes(dir, bytes, claim),
             "#{inspect(bytes)} is not a video"
    end
  end

  test "a renamed PNG is a PNG, whatever the claim", %{dir: dir} do
    for claim <- ["text/html", "image/svg+xml", "application/pdf", nil] do
      assert %{content_type: "image/png", width: 2, height: 3} = describe_bytes(dir, @png, claim)
    end
  end

  test "text/plain needs the claim and valid UTF-8 with no NUL", %{dir: dir} do
    assert %{content_type: "text/plain"} = describe_bytes(dir, "héllo", "text/plain")

    assert %{content_type: "text/plain"} =
             describe_bytes(dir, "héllo", "text/plain; charset=utf-8")

    assert %{content_type: "application/octet-stream"} = describe_bytes(dir, "héllo", nil)

    assert %{content_type: "application/octet-stream"} =
             describe_bytes(dir, <<"a", 0, "b">>, "text/plain")

    assert %{content_type: "application/octet-stream"} =
             describe_bytes(dir, <<0xFF, 0xFE>>, "text/plain")
  end

  test "a long text file may cut a character at the end of the head", %{dir: dir} do
    text = String.duplicate("a", 65_535) <> "é" <> "more"
    assert %{content_type: "text/plain"} = describe_bytes(dir, text, "text/plain")
  end

  @docx "application/vnd.openxmlformats-officedocument.wordprocessingml.document"

  test "a ZIP is an Office document by its parts, never by the claim", %{dir: dir} do
    zip = <<"PK", 3, 4, "rest">>

    for claim <- [@docx, "text/html", nil],
        do: assert(%{content_type: "application/zip"} = describe_bytes(dir, zip, claim))

    assert %{content_type: "application/octet-stream"} = describe_bytes(dir, "no", @docx)
  end

  # Documents made by LibreOffice and by python-docx and python-pptx: their
  # parts in the orders those write them.
  test "Office documents by their contents, whatever the browser claims" do
    office = Path.expand("../fixtures/office", __DIR__)

    for {file, type} <- [
          {"libreoffice.docx", @docx},
          {"word.docx", @docx},
          # Written as a stream: its local headers have no sizes.
          {"streamed.docx", @docx},
          {"sheet.xlsx", "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"},
          {"deck.pptx",
           "application/vnd.openxmlformats-officedocument.presentationml.presentation"},
          {"doc.odt", "application/vnd.oasis.opendocument.text"},
          {"sheet.ods", "application/vnd.oasis.opendocument.spreadsheet"},
          {"deck.odp", "application/vnd.oasis.opendocument.presentation"},
          {"doc.doc", "application/msword"},
          {"sheet.xls", "application/vnd.ms-excel"},
          # A ZIP renamed .docx, and a document with macros named .docx.
          {"plain.zip", "application/zip"},
          {"macro.docx", "application/zip"}
        ],
        claim <- [nil, @docx, "application/octet-stream"] do
      assert {:ok, %{content_type: ^type}} = Check.describe(Path.join(office, file), claim),
             "#{file}, claimed #{inspect(claim)}"
    end
  end

  test "an older Office file whose directory is past the head: the claim stands", %{dir: dir} do
    header = fn first_directory_sector ->
      <<0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1, 0::size(22)-unit(8), 9::little-16,
        0::size(16)-unit(8), first_directory_sector::little-32, 0::size(1024)-unit(8)>>
    end

    # Its directory at the end of a large file, past what was read.
    far = header.(100_000)
    assert %{content_type: "application/msword"} = describe_bytes(dir, far, "application/msword")
    assert %{content_type: "application/octet-stream"} = describe_bytes(dir, far, "text/html")

    # Its directory read, and no Office stream in it: none of the three.
    near = header.(0)

    assert %{content_type: "application/octet-stream"} =
             describe_bytes(dir, near, "application/msword")
  end

  test "every checked type has an extension, and content_type/1 reverses it" do
    for type <- ["image/png", "application/pdf", "text/plain", "application/zip"] do
      assert type |> Check.extension() |> Check.content_type() == type
    end

    assert Check.content_type(".PNG") == "image/png"
    assert Check.content_type(".html") == "application/octet-stream"
  end

  test "describe/2 gives an error for a missing file" do
    assert {:error, :enoent} = Check.describe("/no/such/file", "text/plain")
  end

  test "clean_name/1 limits the length and never gives an empty name" do
    assert String.length(Storehouse.clean_name(String.duplicate("é", 300))) == 200
    assert Storehouse.clean_name("\u0000") == "file"
    assert Storehouse.clean_name(<<0xFF, "a">>) == "a"
    assert Storehouse.clean_name(nil) == "file"
    assert Storehouse.clean_name("a\u200Eb\u2066c\u2069\uFEFF.pdf") == "abc.pdf"
  end

  describe "Storehouse.store/2" do
    defmodule RecordingStorage do
      @moduledoc false
      @behaviour Storehouse.Adapter

      @impl true
      def put(key, path, meta) do
        send(self(), {:put, key, File.read!(path), meta})
        {:ok, url(key)}
      end

      @impl true
      def url(key), do: "/files/" <> key

      @impl true
      def delete(key), do: send(self(), {:deleted, key})
    end

    @png <<0x89, "PNG\r\n", 0x1A, "\n", 13::32, "IHDR", 1280::32, 800::32, 8, 6, 0, 0, 0>>

    test "stores a file and returns it, as an upload makes it", %{dir: dir} do
      path = Path.join(dir, "Timeline view.png")
      File.write!(path, @png)

      assert {:ok, %Storehouse.File{} = node} = Storehouse.store(path, adapter: RecordingStorage)

      assert %Storehouse.File{
               name: "Timeline view.png",
               content_type: "image/png",
               width: 1280,
               height: 800,
               bytes: 29
             } = node

      assert node.key =~ ~r"^\d{4}/\d{2}/[0-9a-f-]+-Timeline_view\.png$"
      assert node.url == "/files/" <> node.key
      assert_received {:put, key, @png, %{name: "Timeline view.png", content_type: "image/png"}}
      assert key == node.key
      assert File.exists?(path)
    end

    test "takes a name, a key and a preview", %{dir: dir} do
      path = Path.join(dir, "shot")
      File.write!(path, @png)

      assert {:ok, node} =
               Storehouse.store(path,
                 adapter: RecordingStorage,
                 name: "Share dialog.png",
                 key: fn name, type -> "seeds/" <> name <> "." <> type end,
                 preview: fn node, ^path -> "/previews/" <> node.key end
               )

      assert node.key == "seeds/Share dialog.png.image/png"
      assert node.preview == "/previews/" <> node.key
    end

    test "the bytes make the type: a page named .png is not an image", %{dir: dir} do
      path = Path.join(dir, "page.png")
      File.write!(path, "<html><script>alert(1)</script></html>")

      assert {:ok, node} = Storehouse.store(path, adapter: RecordingStorage)
      assert node.content_type == "application/octet-stream"
      assert node.key =~ ~r"\.bin$"
    end

    test "deletes the stored file when the store gives an unsafe URL", %{dir: dir} do
      path = Path.join(dir, "a.png")
      File.write!(path, @png)

      defmodule UnsafeUrlStorage do
        @moduledoc false
        @behaviour Storehouse.Adapter
        @impl true
        def put(_key, _path, _meta), do: {:ok, "javascript:alert(1)"}
        @impl true
        def url(_key), do: "javascript:alert(1)"
        @impl true
        def delete(key), do: send(self(), {:deleted, key})
      end

      assert {:error, {:unsafe_url, "javascript:alert(1)"}} =
               Storehouse.store(path, adapter: UnsafeUrlStorage)

      assert_received {:deleted, _key}
    end

    test "returns the error of a missing file or a bad key", %{dir: dir} do
      assert {:error, :enoent} =
               Storehouse.store(Path.join(dir, "nope.png"), adapter: RecordingStorage)

      path = Path.join(dir, "a.png")
      File.write!(path, @png)

      assert {:error, {:invalid_key, nil}} =
               Storehouse.store(path, adapter: RecordingStorage, key: fn _, _ -> nil end)

      refute_received {:put, _, _, _}
    end
  end

  describe ":max_pixels, of an image whose size is not plain" do
    # A little-endian TIFF whose first directory gives its size.
    defp tiff(width, height, ifd_at) do
      entries =
        for {tag, value} <- [{0x0100, width}, {0x0101, height}],
            do: <<tag::little-16, 4::little-16, 1::little-32, value::little-32>>

      ifd = <<2::little-16>> <> IO.iodata_to_binary(entries) <> <<0::32>>
      <<"II", 42::little-16, ifd_at::little-32>> <> :binary.copy(<<0>>, ifd_at - 8) <> ifd
    end

    test "a side of a million pixels or more is refused, not taken as unknown" do
      head = tiff(100_000, 100_000, 8)

      assert {:error, :too_large} =
               Storehouse.Check.describe_head(head, byte_size(head), "image/tiff",
                 max_pixels: 50_000_000
               )

      head = tiff(2_000_000, 10, 8)

      assert {:error, :too_large} =
               Storehouse.Check.describe_head(head, byte_size(head), "image/tiff",
                 max_pixels: 50_000_000
               )

      # Without the limit, the size is not one to show.
      assert {:ok, %{width: nil, height: 10}} =
               Storehouse.Check.describe_head(head, byte_size(head), "image/tiff")
    end

    test "one whose directory is past the first bytes has no size to check here" do
      tiff = tiff(100_000, 100_000, 300_000)
      head = binary_part(tiff, 0, Storehouse.Check.head_size())

      # The renderer checks it again before it draws a pixel.
      assert {:ok, %{content_type: "image/tiff", width: nil}} =
               Storehouse.Check.describe_head(head, byte_size(tiff), "image/tiff",
                 max_pixels: 50_000_000
               )
    end
  end
end
