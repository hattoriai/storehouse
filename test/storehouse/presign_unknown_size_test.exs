defmodule Storehouse.PresignUnknownSizeTest do
  use ExUnit.Case, async: false

  import Plug.Test

  alias Storehouse.{Local, Memory}

  @secret String.duplicate("unknown-size-secret-", 2)
  @pdf "%PDF-1.7\n" <> String.duplicate("x", 400)

  setup do
    Memory.checkout()

    root =
      Path.join(System.tmp_dir!(), "storehouse-unknown-#{System.unique_integer([:positive])}")

    Application.put_env(:storehouse, Local, root: root, secret: @secret)

    on_exit(fn ->
      Application.delete_env(:storehouse, Local)
      File.rm_rf!(root)
    end)

    %{root: root}
  end

  defp put(%{url: url, headers: headers}, body) do
    conn =
      Enum.reduce(headers, conn(:put, url, body), fn {k, v}, conn ->
        Plug.Conn.put_req_header(conn, k, v)
      end)

    Local.Plug.call(conn, Local.Plug.init([])).status
  end

  test "needs :max_bytes" do
    assert_raise ArgumentError, ~r/needs :max_bytes/, fn ->
      Storehouse.presign_upload("book.pdf", "application/pdf", nil, adapter: Local)
    end
  end

  test "the local plug takes any size up to :max_bytes, and no more", %{root: root} do
    opts = [adapter: Local, max_bytes: 1_000]
    {:ok, upload} = Storehouse.presign_upload("book.pdf", "application/pdf", nil, opts)

    assert put(upload, :binary.copy("x", 1_001)) == 400
    refute File.exists?(Path.join(root, upload.key))

    tampered = %{upload | url: String.replace(upload.url, "max%3A1000", "max%3A9999")}
    assert put(tampered, @pdf) == 403

    assert put(upload, @pdf) == 200
    assert {:ok, %{bytes: bytes}} = Storehouse.verify_upload(upload.key, opts)
    assert bytes == byte_size(@pdf)
  end

  test "S3 signs no length; verify_upload/2 deletes a file past :max_bytes" do
    s3 = [bucket: "b", region: "us-east-1", access_key_id: "a", secret_access_key: "s"]
    Application.put_env(:storehouse, Storehouse.S3, s3)
    on_exit(fn -> Application.delete_env(:storehouse, Storehouse.S3) end)

    {:ok, upload} =
      Storehouse.presign_upload("book.pdf", "application/pdf", nil,
        adapter: Storehouse.S3,
        max_bytes: 1_000
      )

    signed = upload.url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
    refute signed["X-Amz-SignedHeaders"] =~ "content-length"

    {:ok, sized} =
      Storehouse.presign_upload("book.pdf", "application/pdf", 400, adapter: Storehouse.S3)

    assert sized.url
           |> URI.parse()
           |> Map.fetch!(:query)
           |> URI.decode_query()
           |> Map.fetch!("X-Amz-SignedHeaders") =~
             "content-length"

    {:ok, small} =
      Storehouse.presign_upload("small.pdf", "application/pdf", nil,
        adapter: Memory,
        max_bytes: 100
      )

    assert Memory.put_upload(small, :binary.copy("x", 101)) == 403

    path = Path.join(System.tmp_dir!(), "large-#{System.unique_integer([:positive])}.pdf")
    File.write!(path, @pdf)
    on_exit(fn -> File.rm(path) end)
    {:ok, _url} = Memory.put(small.key, path, %{content_type: "application/pdf"})

    assert {:error, :too_large} =
             Storehouse.verify_upload(small.key, adapter: Memory, max_bytes: 100)

    assert {:error, :enoent} = Storehouse.read(small.key, adapter: Memory)
  end
end
