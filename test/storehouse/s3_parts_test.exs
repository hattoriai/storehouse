defmodule Storehouse.S3PartsTest do
  # Which files Storehouse.S3 stores in parts, and in parts of what size:
  # no bucket needed.
  use ExUnit.Case, async: true

  alias Storehouse.S3

  @mib 1_048_576
  @gib 1024 * @mib

  describe "in_parts?/2" do
    test "a file past 100 MiB goes in parts, by default" do
      refute S3.in_parts?([], 100 * @mib)
      assert S3.in_parts?([], 100 * @mib + 1)
    end

    test "a store sets its own threshold" do
      assert S3.in_parts?([multipart_threshold: 10 * @mib], 11 * @mib)
      refute S3.in_parts?([multipart_threshold: 10 * @mib], 9 * @mib)
    end

    test ":infinity always sends one PUT, for a store with no multipart API" do
      refute S3.in_parts?([multipart_threshold: :infinity], 4 * @gib)
    end
  end

  describe "stream_open/3" do
    @config [
      bucket: "b",
      region: "us-east-1",
      endpoint: "https://s3.test",
      access_key_id: "k",
      secret_access_key: "s"
    ]

    test "the store's part size, with no size known" do
      assert {:ok, %{part_size: part}} = S3.stream_open(@config, "a.zip", %{})
      assert part == 8 * @mib
    end

    test "larger parts for a size, or the most it can be, past 10,000 of them" do
      assert {:ok, %{part_size: part}} = S3.stream_open(@config, "a.zip", %{bytes: 500 * @gib})
      assert part == 52 * @mib

      assert {:ok, %{part_size: part}} =
               S3.stream_open(@config, "a.zip", %{max_bytes: 500 * @gib})

      assert part == 52 * @mib

      assert {:ok, %{part_size: part}} = S3.stream_open(@config, "a.zip", %{bytes: 30 * @mib})
      assert part == 8 * @mib
    end

    test "never under 5 MiB, S3's least" do
      config = Keyword.put(@config, :part_size, @mib)
      assert {:ok, %{part_size: part}} = S3.stream_open(config, "a.zip", %{bytes: 30 * @mib})
      assert part == 5 * @mib
    end
  end

  describe "part_size/2" do
    test "the store's part size, for a file of up to 10,000 parts" do
      assert S3.part_size(8 * @mib, 200 * @mib) == 8 * @mib
      assert S3.part_size(8 * @mib, 10_000 * 8 * @mib) == 8 * @mib
    end

    test "larger parts, in whole MiB, for a file that needs more than 10,000" do
      size = 500 * @gib
      part = S3.part_size(8 * @mib, size)

      assert part == 52 * @mib
      assert rem(part, @mib) == 0
      assert div(size + part - 1, part) <= 10_000
    end

    test "a file one byte past 10,000 parts of the store's size" do
      size = 10_000 * 8 * @mib + 1
      part = S3.part_size(8 * @mib, size)

      assert part == 9 * @mib
      assert div(size + part - 1, part) <= 10_000
    end
  end
end
