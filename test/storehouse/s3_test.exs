defmodule Storehouse.S3Test do
  # Storehouse.S3 against a store that speaks S3's API, at S3_ENDPOINT:
  # moto in CI, and LocalStack or MinIO as well (see test_helper.exs).
  use ExUnit.Case, async: false

  @moduletag :s3

  alias Storehouse.S3

  @fixtures Path.expand("../fixtures", __DIR__)

  setup do
    bucket = "storehouse-#{System.unique_integer([:positive])}"
    endpoint = System.fetch_env!("S3_ENDPOINT")

    Application.put_env(:storehouse, S3,
      bucket: bucket,
      region: "us-east-1",
      endpoint: endpoint,
      access_key_id: System.get_env("S3_ACCESS_KEY_ID", "test"),
      secret_access_key: System.get_env("S3_SECRET_ACCESS_KEY", "test")
    )

    {:ok, 200, _body} = http(:put, "#{endpoint}/#{bucket}")
    on_exit(fn -> Application.delete_env(:storehouse, S3) end)
    %{bucket: bucket, endpoint: endpoint}
  end

  # The bucket's config as a function gives it: keys from a vault.
  def vault_config(config), do: config

  test "takes its config from a function, each time", %{bucket: bucket} do
    config = Application.get_env(:storehouse, S3)
    Application.put_env(:storehouse, S3, {__MODULE__, :vault_config, [config]})
    source = Path.join(@fixtures, "harbour.jpg")

    assert {:ok, _url} = S3.put("vault/harbour.jpg", source, %{content_type: "image/jpeg"})
    assert {:ok, %{bytes: 35_367}} = S3.head("vault/harbour.jpg")
    assert S3.config()[:bucket] == bucket
  end

  # A bucket made, or a signed URL read, as a browser does: no keys.
  defp http(method, url) do
    {:ok, _apps} = Application.ensure_all_started(:inets)

    {:ok, {{_version, status, _reason}, headers, body}} =
      :httpc.request(method, {String.to_charlist(url), []}, [], body_format: :binary)

    if method == :get,
      do: {:ok, status, body, Map.new(headers, fn {k, v} -> {to_string(k), to_string(v)} end)},
      else: {:ok, status, body}
  end

  # The browser's part of an upload straight to the bucket.
  defp put_upload(upload, body) do
    {:ok, _apps} = Application.ensure_all_started(:inets)
    type = String.to_charlist(upload.headers["content-type"])

    headers =
      for {k, v} <- upload.headers,
          k != "content-type",
          do: {String.to_charlist(k), String.to_charlist(v)}

    {:ok, {{_version, status, _reason}, _headers, _body}} =
      :httpc.request(:put, {String.to_charlist(upload.url), headers, type, body}, [], [])

    status
  end

  describe "a file past :multipart_threshold" do
    setup do
      config = Application.get_env(:storehouse, S3)

      Application.put_env(
        :storehouse,
        S3,
        config ++ [multipart_threshold: 6_291_456, part_size: 5_242_880]
      )

      :ok
    end

    @tag :tmp_dir
    test "goes in parts, and is read back whole", %{tmp_dir: dir} do
      # 12 MiB: three parts of 5, 5 and 2 MiB.
      data = :crypto.strong_rand_bytes(12_582_912)
      path = Path.join(dir, "site.zip")
      File.write!(path, data)

      assert {:ok, _url} = S3.put("exports/site.zip", path, %{content_type: "application/zip"})

      assert {:ok, %{bytes: 12_582_912, content_type: "application/zip"}} =
               S3.head("exports/site.zip")

      assert {:ok, ^data} = Storehouse.read("exports/site.zip", adapter: S3)
    end

    @tag :tmp_dir
    test "no file goes in parts with :infinity", %{tmp_dir: dir} do
      config = Application.get_env(:storehouse, S3)
      Application.put_env(:storehouse, S3, Keyword.put(config, :multipart_threshold, :infinity))
      data = :crypto.strong_rand_bytes(12_582_912)
      path = Path.join(dir, "whole.zip")
      File.write!(path, data)

      assert {:ok, _url} = S3.put("exports/whole.zip", path, %{content_type: "application/zip"})
      assert {:ok, ^data} = Storehouse.read("exports/whole.zip", adapter: S3)
    end

    @tag :tmp_dir
    test "a file under it still goes whole", %{tmp_dir: dir} do
      data = :crypto.strong_rand_bytes(1_048_576)
      path = Path.join(dir, "small.zip")
      File.write!(path, data)

      assert {:ok, _url} = S3.put("exports/small.zip", path, %{content_type: "application/zip"})
      assert {:ok, ^data} = Storehouse.read("exports/small.zip", adapter: S3)
    end
  end

  test "stores a file, serves it at a signed URL, and deletes it" do
    assert {:ok, file} = Storehouse.store(Path.join(@fixtures, "harbour.jpg"), adapter: S3)
    assert file.url =~ ~r"/storehouse-\d+/\d{4}/\d{2}/[0-9a-f-]+-harbour\.jpg\z"

    {:ok, url} = Storehouse.signed_url(file.key, adapter: S3, filename: "The quay.jpg")
    assert {:ok, 200, body, headers} = http(:get, url)
    assert body == File.read!(Path.join(@fixtures, "harbour.jpg"))
    assert headers["content-type"] == "image/jpeg"
    assert headers["content-disposition"] == ~s(attachment; filename="The quay.jpg")

    # Sent with its checksum, which the bucket checks and keeps.
    assert file.checksum == Storehouse.checksum(Path.join(@fixtures, "harbour.jpg"))
    assert {:ok, checksum} = S3.checksum(file.key)
    assert checksum == file.checksum

    assert {:ok, head, 35_367} = S3.read_head(file.key, 4)
    assert head == <<0xFF, 0xD8, 0xFF, 0xE0>>

    assert :ok = Storehouse.delete(file.key, adapter: S3)
    assert {:error, :enoent} = S3.read_head(file.key, 4)
    assert :ok = Storehouse.delete(file.key, adapter: S3)
  end

  test "stores a page as a download, never as a page" do
    assert {:ok, file} = Storehouse.store(Path.join(@fixtures, "not-an-image.png"), adapter: S3)
    assert file.content_type == "application/octet-stream"
    assert String.ends_with?(file.key, ".bin")

    {:ok, url} = Storehouse.signed_url(file.key, adapter: S3)
    assert {:ok, 200, _body, headers} = http(:get, url)
    assert headers["content-type"] == "application/octet-stream"
    assert headers["content-disposition"] == "attachment"
  end

  test "takes an upload straight to the bucket, and checks it there" do
    data = File.read!(Path.join(@fixtures, "small.png"))

    assert {:ok, upload} =
             Storehouse.presign_upload("Small.png", "image/png", byte_size(data), adapter: S3)

    assert upload.headers == %{
             "content-type" => "image/png",
             "content-disposition" => "inline",
             "if-none-match" => "*"
           }

    assert upload.url =~
             "X-Amz-SignedHeaders=content-disposition%3Bcontent-length%3Bcontent-type%3Bhost%3Bif-none-match"

    assert put_upload(upload, data) == 200

    # The browser sent no checksum: the bucket keeps none.
    assert {:ok, %Storehouse.File{name: "Small.png", width: 4, height: 3, checksum: nil}} =
             Storehouse.verify_upload(upload.key, adapter: S3, name: "Small.png")

    # Checked: the same URL puts nothing in its place, not even bytes of the
    # same size.
    page = String.pad_trailing("<html><script>alert(1)</script>", byte_size(data))
    assert put_upload(upload, page) in [403, 412]
    assert {:ok, ^data} = Storehouse.read(upload.key, adapter: S3)
  end

  test "deletes an upload whose bytes are not what it said" do
    page = "<html><script>alert(1)</script></html>"
    {:ok, upload} = Storehouse.presign_upload("a.png", "image/png", byte_size(page), adapter: S3)
    assert put_upload(upload, page) == 200

    assert {:error, :not_accepted} = Storehouse.verify_upload(upload.key, adapter: S3)
    assert {:error, :enoent} = S3.read_head(upload.key, 4)
  end

  test "reads the head of an empty file, and of a missing one" do
    empty = Path.join(System.tmp_dir!(), "storehouse-empty-#{System.unique_integer([:positive])}")
    File.write!(empty, "")
    {:ok, url} = S3.put("2026/10/empty.txt", empty, %{content_type: "text/plain"})
    File.rm!(empty)
    assert is_binary(url)
    assert {:ok, "", 0} = S3.read_head("2026/10/empty.txt", 10)
    assert {:error, :enoent} = S3.read_head("2026/10/none.txt", 10)
    assert {:error, :invalid_key} = S3.read_head("../x", 10)
  end

  test "reads a file back: its head, all of it, a stream of it, and a download" do
    harbour = File.read!(Path.join(@fixtures, "harbour.jpg"))
    {:ok, file} = Storehouse.store(Path.join(@fixtures, "harbour.jpg"), adapter: S3)

    assert {:ok, head} = Storehouse.head(file, adapter: S3)

    assert %{bytes: 35_367, content_type: "image/jpeg", checksum: checksum, modified_at: at} =
             head

    assert checksum == file.checksum
    assert DateTime.diff(DateTime.utc_now(), at) in -60..60

    assert Storehouse.read(file, adapter: S3) == {:ok, harbour}
    assert Storehouse.read(file, adapter: S3, max_bytes: 100) == {:error, {:too_large, 35_367}}

    assert {:ok, stream} = Storehouse.stream(file, adapter: S3, chunk_bytes: 10_000)
    chunks = Enum.to_list(stream)
    assert Enum.map(chunks, &byte_size/1) == [10_000, 10_000, 10_000, 5_367]
    assert IO.iodata_to_binary(chunks) == harbour

    path = Path.join(System.tmp_dir!(), "storehouse-s3-download-#{System.unique_integer()}")
    on_exit(fn -> File.rm(path) end)
    assert Storehouse.download(file, path, adapter: S3, chunk_bytes: 8_192) == :ok
    assert File.read!(path) == harbour

    assert S3.read_range(file.key, 35_000, 99_999) == {:ok, binary_part(harbour, 35_000, 367)}
    assert S3.read_range(file.key, 40_000, 40_100) == {:ok, ""}

    :ok = Storehouse.delete(file.key, adapter: S3)
    assert Storehouse.head(file, adapter: S3) == {:error, :enoent}
    assert Storehouse.read(file, adapter: S3) == {:error, :enoent}
    assert S3.read_range(file.key, 0, 10) == {:error, :enoent}
  end

  test "lists the files under a prefix, a page at a time, and deletes them a thousand at a time" do
    source = Path.join(System.tmp_dir!(), "storehouse-s3-list-#{System.unique_integer()}")
    File.write!(source, "x")
    on_exit(fn -> File.rm(source) end)

    keys =
      for n <- 1..1_050, do: "accounts/1/#{String.pad_leading(Integer.to_string(n), 4, "0")}.txt"

    keys
    |> Task.async_stream(&S3.put(&1, source, %{content_type: "text/plain"}), max_concurrency: 16)
    |> Stream.run()

    {:ok, _url} = S3.put("accounts/10/kept.txt", source, %{content_type: "text/plain"})

    assert {:ok, entries} = Storehouse.list("accounts/1/", adapter: S3)
    listed = Enum.to_list(entries)
    assert Enum.map(listed, & &1.key) == keys
    assert %{bytes: 1, modified_at: %DateTime{}} = hd(listed)

    # From where another listing stopped: the bucket starts there itself.
    assert {:ok, rest} = Storehouse.list("accounts/1/", adapter: S3, after: "accounts/1/1000.txt")
    assert Enum.map(rest, & &1.key) == Enum.drop(keys, 1_000)
    assert {:ok, every} = Storehouse.list("", adapter: S3, after: "accounts/1/1049.txt")
    assert Enum.map(every, & &1.key) == ["accounts/1/1050.txt", "accounts/10/kept.txt"]

    ref = :telemetry_test.attach_event_handlers(self(), [[:storehouse, :delete_prefix, :stop]])
    assert Storehouse.delete_prefix("accounts/1/", adapter: S3) == {:ok, 1_050}
    assert_received {[:storehouse, :delete_prefix, :stop], ^ref, _measurements, %{result: :ok}}

    {:ok, left} = Storehouse.list("accounts/", adapter: S3)
    assert Enum.map(left, & &1.key) == ["accounts/10/kept.txt"]

    assert S3.delete_many(["accounts/10/kept.txt", "accounts/none.txt"]) == :ok

    assert {:ok, []} =
             with(
               {:ok, s} <- Storehouse.list("accounts/", adapter: S3),
               do: {:ok, Enum.to_list(s)}
             )
  end

  test "an upload is signed with its checksum, which the bucket keeps" do
    body = File.read!(Path.join(@fixtures, "harbour.jpg"))
    checksum = Base.encode64(:crypto.hash(:sha256, body))

    {:ok, upload} =
      Storehouse.presign_upload("harbour.jpg", "image/jpeg", byte_size(body),
        adapter: S3,
        checksum: checksum
      )

    # Signed, so the browser must send it: S3 then refuses other bytes
    # (BadDigest). moto keeps the checksum but does not check it.
    assert upload.headers["x-amz-checksum-sha256"] == checksum
    signed = upload.url |> URI.parse() |> Map.get(:query) |> URI.decode_query()
    assert signed["X-Amz-SignedHeaders"] =~ "x-amz-checksum-sha256"
    assert put_upload(upload, body) == 200

    assert {:ok, file} = Storehouse.verify_upload(upload.key, adapter: S3)
    assert file.checksum == checksum
  end
end
