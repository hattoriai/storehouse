defmodule Storehouse.Image.HashesTest do
  use ExUnit.Case, async: true

  import Bitwise

  alias Storehouse.Analyzer
  alias Storehouse.Memory

  doctest Storehouse.Image.ThumbHash
  doctest Storehouse.Image.BlurHash

  @fixtures Path.expand("../../fixtures", __DIR__)
  # Photographs' pixels, and the hashes the reference implementations make
  # of them.
  @references @fixtures |> Path.join("hashes.json") |> File.read!() |> Storehouse.JSON.decode!()

  setup do
    Memory.checkout()
    :ok
  end

  # The reference's ThumbHash, but for the varying terms of a channel whose
  # scale rounds to 0, as a grey image's colour or a photo's one alpha:
  # those terms are only the floats' noise, divided by a scale that is
  # noise too, so they come from the last bit of each cos, which macOS's
  # libm and glibc give differently. A decoder multiplies them by that 0
  # scale: they change nothing in the image.
  defp assert_thumbhash(hash, reference, width, height) do
    assert byte_size(hash) == byte_size(reference)
    assert significant(hash, width, height) == significant(reference, width, height)
  end

  defp significant(hash, width, height) do
    <<header24::little-24, header16::little-16, rest::binary>> = hash
    alpha? = (header24 >>> 23 &&& 1) == 1
    limit = if alpha?, do: 5, else: 7
    lx = max(1, floor(limit * width / max(width, height) + 0.5))
    ly = max(1, floor(limit * height / max(width, height) + 0.5))

    {header, acs, scales} =
      if alpha? do
        <<alpha, acs::binary>> = rest
        {binary_part(hash, 0, 6), acs, [alpha >>> 4]}
      else
        {binary_part(hash, 0, 5), rest, []}
      end

    channels =
      Enum.zip(
        [terms(max(3, lx), max(3, ly)), terms(3, 3), terms(3, 3), terms(5, 5)],
        [header24 >>> 18 &&& 31, header16 >>> 3 &&& 63, header16 >>> 9 &&& 63] ++ scales
      )

    nibbles = for <<high::4, low::4 <- acs>>, nibble <- [low, high], do: nibble

    {kept, _rest} =
      Enum.flat_map_reduce(channels, nibbles, fn {count, scale}, nibbles ->
        {ac, nibbles} = Enum.split(nibbles, count)
        {if(scale == 0, do: List.duplicate(:noise, count), else: ac), nibbles}
      end)

    {header, kept}
  end

  # The varying terms of a channel of nx × ny, as the encoder takes them.
  defp terms(nx, ny) do
    length(for cy <- 0..(ny - 1), cx <- 0..(nx - 1), cx * ny < nx * (ny - cy), do: 1) - 1
  end

  defp analyzed(name, step) do
    {:ok, file} = Storehouse.store(Path.join(@fixtures, name), adapter: Memory)
    {:ok, file} = Storehouse.analyze(file, [step], adapter: Memory)
    file
  end

  describe "encoders" do
    for image <- @references["images"] do
      test "the reference's ThumbHash and BlurHash of #{image["name"]}" do
        image = unquote(Macro.escape(image))
        rgba = Base.decode64!(image["rgba"])
        rgb = Base.decode64!(image["rgb"])

        assert_thumbhash(
          Storehouse.Image.ThumbHash.encode(image["w"], image["h"], rgba),
          Base.decode64!(image["thumbhash"]),
          image["w"],
          image["h"]
        )

        assert Storehouse.Image.BlurHash.encode(image["w"], image["h"], rgb, 4, 3) ==
                 image["blurhash"]
      end
    end

    test "a ThumbHash of at most 100 pixels a side" do
      assert_raise FunctionClauseError, fn ->
        Storehouse.Image.ThumbHash.encode(101, 1, :binary.copy(<<0, 0, 0, 255>>, 101))
      end
    end

    test "a BlurHash as long as its components" do
      rgb = :binary.copy(<<10, 200, 30>>, 16)

      for {x, y} <- [{1, 1}, {4, 3}, {9, 9}] do
        assert byte_size(Storehouse.Image.BlurHash.encode(4, 4, rgb, x, y)) == 6 + 2 * (x * y - 1)
      end
    end
  end

  describe "Storehouse.Analyzer.ThumbHash" do
    test "a photograph's, its colour and proportions" do
      result =
        "harbour.jpg" |> analyzed(Analyzer.ThumbHash) |> Storehouse.File.analyzed(:thumbhash)

      assert %{"color" => "#9a7b76", "width" => 100, "height" => 67} = result
      assert byte_size(Base.decode64!(result["thumbhash"])) in 20..30
    end

    test "transparency kept, unless laid on a background" do
      kept =
        "exif/photo.png" |> analyzed(Analyzer.ThumbHash) |> Storehouse.File.analyzed(:thumbhash)

      flat = analyzed("exif/photo.png", {Analyzer.ThumbHash, background: "#000000"})
      flat = Storehouse.File.analyzed(flat, :thumbhash)

      assert alpha?(kept["thumbhash"])
      refute alpha?(flat["thumbhash"])
    end

    # The header's 24th bit.
    defp alpha?(hash) do
      <<_::binary-2, flag::1, _::7, _::binary>> = Base.decode64!(hash)
      flag == 1
    end
  end

  describe "Storehouse.Analyzer.BlurHash" do
    test "a photograph's, its colour and proportions" do
      result = "harbour.jpg" |> analyzed(Analyzer.BlurHash) |> Storehouse.File.analyzed(:blurhash)

      assert %{"color" => "#9a7b76", "width" => 32, "height" => 21} = result
      assert byte_size(result["blurhash"]) == 28
    end

    test "with more components, from more pixels" do
      result =
        "harbour.jpg"
        |> analyzed({Analyzer.BlurHash, components: {9, 9}, size: 64})
        |> Storehouse.File.analyzed(:blurhash)

      assert byte_size(result["blurhash"]) == 6 + 2 * 80
      assert result["width"] == 64
    end
  end

  @tag :tmp_dir
  test "what is not an image is skipped, an image libvips cannot read fails", %{tmp_dir: dir} do
    words = Path.join(dir, "words.txt")
    File.write!(words, "Not a photograph.")
    cut = Path.join(dir, "cut.jpg")
    File.write!(cut, binary_part(File.read!(Path.join(@fixtures, "harbour.jpg")), 0, 200))

    for step <- [Analyzer.ThumbHash, Analyzer.BlurHash] do
      {:ok, file} = Storehouse.store(words, adapter: Memory)
      {:ok, file} = Storehouse.analyze(file, [step], adapter: Memory)
      assert Storehouse.File.analysis(file, step.name()).status == :skipped

      {:ok, file} = Storehouse.store(cut, adapter: Memory)
      {:ok, file} = Storehouse.analyze(file, [step], adapter: Memory)
      assert Storehouse.File.analysis(file, step.name()).status == :failed
    end
  end
end
