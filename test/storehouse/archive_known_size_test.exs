defmodule Storehouse.ArchiveKnownSizeTest do
  use ExUnit.Case, async: true

  alias Storehouse.{Archive, Memory}

  @harbour Path.expand("../fixtures/harbour.jpg", __DIR__)

  setup do
    Memory.checkout()
    {:ok, file} = Storehouse.store(@harbour, adapter: Memory)
    %{photo: file}
  end

  test "a stored file of a size the app knows: no question to the store", %{photo: file} do
    Memory.fail_next(:head, :unavailable)
    entries = [{"photos/harbour.jpg", {:stored, file.key, file.bytes}}]

    assert {:ok, size} = Archive.size(entries, adapter: Memory, compression: :none)
    assert size > file.bytes

    {:ok, stream} = Archive.stream(entries, adapter: Memory, compression: :none)
    path = Path.join(System.tmp_dir!(), "known-#{System.unique_integer([:positive])}.zip")
    File.write!(path, Enum.into(stream, []))
    on_exit(fn -> File.rm(path) end)
    assert File.stat!(path).size == size
  end

  test "a size that is not the file's stops the archive", %{photo: file} do
    entries = [{"photos/harbour.jpg", {:stored, file.key, file.bytes - 1}}]
    {:ok, stream} = Archive.stream(entries, adapter: Memory, compression: :none)
    assert_raise ArgumentError, fn -> Enum.into(stream, []) end
  end
end
