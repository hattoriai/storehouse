defmodule Storehouse.ArchiveExtractTest do
  use ExUnit.Case, async: true

  alias Storehouse.Archive

  @moduletag :tmp_dir

  @harbour File.read!(Path.expand("../fixtures/harbour.jpg", __DIR__))

  defp zip(dir, entries, opts \\ []) do
    path = Path.join(dir, "in-#{System.unique_integer([:positive])}.zip")
    files = for {name, body} <- entries, do: {String.to_charlist(name), body}
    {:ok, _} = :zip.create(String.to_charlist(path), files, opts)
    path
  end

  defp out(dir), do: Path.join(dir, "out-#{System.unique_integer([:positive])}")

  test "unpacks a zip Storehouse.Archive made, and gives its names", %{tmp_dir: dir} do
    entries = [
      {"story.maquette", String.duplicate("words ", 2_000)},
      {"photos/harbour.jpg", @harbour}
    ]

    {:ok, stream} = Archive.stream(entries)
    path = Path.join(dir, "export.zip")
    File.write!(path, Enum.into(stream, []))
    to = out(dir)

    assert {:ok, names} = Archive.extract(path, to)
    assert Enum.sort(names) == ["photos/harbour.jpg", "story.maquette"]
    assert File.read!(Path.join(to, "photos/harbour.jpg")) == @harbour
    assert File.read!(Path.join(to, "story.maquette")) == String.duplicate("words ", 2_000)
  end

  test "a name outside the directory, or the same name twice, is refused", %{tmp_dir: dir} do
    for name <- ["../evil.txt", "a/../../evil.txt", "C:/evil.txt", "a\\..\\evil.txt"] do
      to = out(dir)

      assert {:error, {:unsafe_path, ^name}} =
               Archive.extract(zip(dir, [{"fine.txt", "ok"}, {name, "no"}]), to)

      refute File.exists?(Path.join(to, "fine.txt"))
    end

    assert {:error, {:unsafe_path, "photo.jpg"}} =
             Archive.extract(zip(dir, [{"Photo.jpg", "a"}, {"photo.jpg", "b"}]), out(dir))
  end

  test "more entries or bytes than the limits are refused", %{tmp_dir: dir} do
    three = zip(dir, [{"a", "1"}, {"b", "2"}, {"c", "3"}])
    assert {:error, :too_many_entries} = Archive.extract(three, out(dir), max_entries: 2)
    assert {:error, :too_large} = Archive.extract(three, out(dir), max_bytes: 2)
    assert {:ok, _names} = Archive.extract(three, out(dir), max_entries: 3, max_bytes: 3)
  end

  test "a zip bomb is refused before a byte is unpacked", %{tmp_dir: dir} do
    bomb = zip(dir, [{"zeros.bin", :binary.copy(<<0>>, 5 * 1024 * 1024)}])
    to = out(dir)

    assert {:error, {:too_compressed, "zeros.bin"}} = Archive.extract(bomb, to)
    refute File.exists?(to)

    words = zip(dir, [{"words.txt", :binary.copy("a", 500_000)}])
    assert {:ok, ["words.txt"]} = Archive.extract(words, out(dir))
  end

  test "a file already in the directory is never replaced", %{tmp_dir: dir} do
    to = out(dir)
    File.mkdir_p!(to)
    File.write!(Path.join(to, "a.txt"), "mine")

    assert {:error, {:exists, "a.txt"}} = Archive.extract(zip(dir, [{"a.txt", "theirs"}]), to)
    assert File.read!(Path.join(to, "a.txt")) == "mine"
  end

  test "a file that is not a zip, and an entry that lies about its size", %{tmp_dir: dir} do
    junk = Path.join(dir, "junk.zip")
    File.write!(junk, "not a zip at all")
    assert {:error, {:not_a_zip, _reason}} = Archive.extract(junk, out(dir))

    path = zip(dir, [{"a.txt", "twelve bytes"}], uncompress: :all)
    body = File.read!(path)
    [{at, _}] = :binary.matches(body, <<"PK", 1, 2>>)
    <<before::binary-size(at + 24), _size::little-32, rest::binary>> = body
    File.write!(path, <<before::binary, 99::little-32, rest::binary>>)
    to = out(dir)

    assert {:error, _reason} = Archive.extract(path, to)
    refute File.exists?(Path.join(to, "a.txt"))
  end
end
