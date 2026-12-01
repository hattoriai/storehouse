defmodule Storehouse.S3EncryptionTest do
  # How a bucket keeps each file, its encryption and its storage class,
  # however the file came in: stored, uploaded from the browser, streamed,
  # promoted. At S3_ENDPOINT (moto in CI).
  use ExUnit.Case, async: false

  @moduletag :s3

  alias Storehouse.S3

  @fixtures Path.expand("../fixtures", __DIR__)
  @key "arn:aws:kms:us-east-1:123456789012:key/0b6a5c1e-1111-2222-3333-444455556666"

  setup do
    endpoint = System.fetch_env!("S3_ENDPOINT")
    bucket = "storehouse-sse-#{System.unique_integer([:positive])}"

    Application.put_env(:storehouse, S3,
      bucket: bucket,
      region: "us-east-1",
      endpoint: endpoint,
      access_key_id: "test",
      secret_access_key: "test",
      server_side_encryption: "aws:kms",
      kms_key_id: @key,
      storage_class: "STANDARD_IA"
    )

    on_exit(fn -> Application.delete_env(:storehouse, S3) end)
    {:ok, _apps} = Application.ensure_all_started(:inets)

    {:ok, {{_, 200, _}, _, _}} =
      :httpc.request(:put, {~c"#{endpoint}/#{bucket}", [], ~c"", ""}, [], [])

    :ok
  end

  # How the bucket keeps the file, as its HEAD says.
  defp kept(key) do
    {:ok, url} = Storehouse.signed_url(key, adapter: S3)

    {:ok, {{_, 200, _}, headers, _body}} =
      :httpc.request(:head, {String.to_charlist(url), []}, [], [])

    header = fn name ->
      headers
      |> List.keyfind(String.to_charlist(name), 0)
      |> then(&(&1 && to_string(elem(&1, 1))))
    end

    %{
      encryption: header.("x-amz-server-side-encryption"),
      key: header.("x-amz-server-side-encryption-aws-kms-key-id"),
      class: header.("x-amz-storage-class")
    }
  end

  @kept %{encryption: "aws:kms", key: @key, class: "STANDARD_IA"}

  test "a file stored, and read back" do
    path = Path.join(@fixtures, "harbour.jpg")
    {:ok, file} = Storehouse.store(path, adapter: S3)
    assert kept(file.key) == @kept
    assert {:ok, bytes} = Storehouse.read(file, adapter: S3)
    assert bytes == File.read!(path)
  end

  test "a file uploaded from the browser, its headers signed" do
    data = File.read!(Path.join(@fixtures, "small.png"))

    {:ok, upload} =
      Storehouse.presign_upload("small.png", "image/png", byte_size(data), adapter: S3)

    assert upload.headers["x-amz-server-side-encryption"] == "aws:kms"
    assert upload.headers["x-amz-server-side-encryption-aws-kms-key-id"] == @key
    assert upload.headers["x-amz-storage-class"] == "STANDARD_IA"
    assert upload.url =~ "x-amz-server-side-encryption"

    headers =
      Enum.map(upload.headers, fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end)

    {:ok, {{_, 200, _}, _, _}} =
      :httpc.request(:put, {String.to_charlist(upload.url), headers, ~c"image/png", data}, [], [])

    assert kept(upload.key) == @kept
  end

  test "a file streamed in, whole or in parts" do
    {:ok, file} = Storehouse.Archive.store([{"a.txt", "words"}], "exports/a.zip", adapter: S3)
    assert kept(file.key) == @kept

    # Past a part (8 MB, the default), it goes in parts: a multipart upload.
    noise = :crypto.strong_rand_bytes(9 * 1_048_576)

    {:ok, large} =
      Storehouse.Archive.store([{"noise.bin", noise}], "exports/large.zip",
        adapter: S3,
        compression: :none
      )

    assert kept(large.key) == @kept
  end

  test "a file promoted, and one copied from a store that keeps it otherwise" do
    {:ok, cached} =
      Storehouse.store(Path.join(@fixtures, "harbour.jpg"), adapter: S3, cache: true)

    {:ok, promoted} = Storehouse.promote(cached, adapter: S3)
    assert kept(promoted.key) == @kept

    config = Application.get_env(:storehouse, S3)

    Application.put_env(
      :storehouse,
      S3,
      Keyword.drop(config, [:server_side_encryption, :kms_key_id, :storage_class])
    )

    {:ok, bare} = Storehouse.store(Path.join(@fixtures, "harbour.jpg"), adapter: S3)
    assert kept(bare.key).encryption != "aws:kms"

    Application.put_env(:storehouse, S3, config)
    assert :ok = S3.copy(bare.key, "copies/harbour.jpg")
    assert kept("copies/harbour.jpg") == @kept
  end

  test "S3's own keys, with no KMS key, and a Bucket Key" do
    config = Application.get_env(:storehouse, S3)

    Application.put_env(
      :storehouse,
      S3,
      Keyword.merge(Keyword.drop(config, [:kms_key_id, :storage_class]),
        server_side_encryption: "AES256"
      )
    )

    {:ok, file} = Storehouse.store(Path.join(@fixtures, "small.png"), adapter: S3)
    assert %{encryption: "AES256", key: nil} = kept(file.key)

    Application.put_env(:storehouse, S3, Keyword.put(config, :bucket_key, true))

    {:ok, upload} = Storehouse.presign_upload("small.png", "image/png", 10, adapter: S3)
    assert upload.headers["x-amz-server-side-encryption-bucket-key-enabled"] == "true"
  end

  test "an encryption S3 does not have is refused" do
    config = Application.get_env(:storehouse, S3)
    Application.put_env(:storehouse, S3, Keyword.put(config, :server_side_encryption, "rot13"))

    assert_raise ArgumentError, ~r/server_side_encryption/, fn ->
      Storehouse.presign_upload("small.png", "image/png", 10, adapter: S3)
    end
  end
end
