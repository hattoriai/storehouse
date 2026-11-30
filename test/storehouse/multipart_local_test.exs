defmodule Storehouse.MultipartLocalTest do
  # Very large files sent from the browser in parts to the local disk:
  # signed PUTs to Storehouse.Local.Plug, as S3 takes them.
  use ExUnit.Case, async: false

  import Plug.Test

  alias Storehouse.Local

  @mib 1_048_576
  @secret String.duplicate("local-multipart-secret-", 2)

  setup do
    root = Path.join(System.tmp_dir!(), "storehouse-parts-#{System.unique_integer([:positive])}")
    Application.put_env(:storehouse, Local, root: root, secret: @secret)

    on_exit(fn ->
      Application.delete_env(:storehouse, Local)
      File.rm_rf!(root)
    end)

    %{root: root}
  end

  defp zip(bytes), do: <<"PK", 3, 4>> <> :crypto.strong_rand_bytes(bytes - 4)
  defp sha(part), do: Base.encode64(:crypto.hash(:sha256, part))

  defp chunks(data, size) do
    for {offset, n} <-
          Stream.iterate(0, &(&1 + size))
          |> Stream.take_while(&(&1 < byte_size(data)))
          |> Stream.with_index(1),
        do: {n, binary_part(data, offset, min(size, byte_size(data) - offset))}
  end

  # The browser's PUT of a signed URL, to the store's plug.
  defp put(%{url: url, headers: headers}, body) do
    conn =
      Enum.reduce(headers, conn(:put, url, body), fn {k, v}, conn ->
        Plug.Conn.put_req_header(conn, k, v)
      end)

    Local.Plug.call(conn, Local.Plug.init([])).status
  end

  defp start(data, opts \\ []) do
    Storehouse.presign_multipart(
      "export.zip",
      "application/zip",
      byte_size(data),
      [adapter: Local, owner: "accounts/7", part_bytes: 5 * @mib] ++ opts
    )
  end

  defp sign(upload, parts) do
    numbered = for {n, part} <- parts, do: {n, sha(part)}

    {:ok, signed} =
      Storehouse.presign_parts(upload.key, upload.upload_id, numbered,
        adapter: Local,
        bytes: upload.bytes,
        part_bytes: upload.part_bytes
      )

    signed
  end

  test "a file in parts to the local disk, sent again from where it stopped, then checked", %{
    root: root
  } do
    data = zip(11 * @mib)
    assert {:ok, upload} = start(data)
    assert upload.parts == 3
    upload = Map.put(upload, :bytes, byte_size(data))
    [one, two, three] = chunks(data, 5 * @mib)

    # Two parts, then the browser reloads.
    for {signed, {_n, part}} <- Enum.zip(sign(upload, [one, two]), [one, two]),
        do: assert(put(signed, part) == 200)

    assert {:ok, [%{number: 1}, %{number: 2}]} =
             Storehouse.multipart_parts(upload.key, upload.upload_id, adapter: Local)

    # A part signed again and sent again takes the first one's place.
    [again] = sign(upload, [two])
    assert put(again, elem(two, 1)) == 200

    # Not done yet: what is missing is said, and nothing is at the key.
    assert {:error, {:missing_parts, [3]}} =
             Storehouse.complete_multipart(upload.key, upload.upload_id, byte_size(data),
               adapter: Local
             )

    # An upload in parts is never a file of the store.
    assert {:ok, files} = Storehouse.list("", adapter: Local)
    assert Enum.to_list(files) == []

    [signed] = sign(upload, [three])
    assert put(signed, elem(three, 1)) == 200

    assert {:ok, file} =
             Storehouse.complete_multipart(upload.key, upload.upload_id, byte_size(data),
               adapter: Local
             )

    assert file.content_type == "application/zip" and file.bytes == byte_size(data)
    assert File.read!(Path.join(root, file.key)) == data
    assert File.ls!(Path.join(root, "@multipart")) == []
  end

  test "a part with other bytes, of another size, or signed for something else, is refused" do
    data = zip(6 * @mib)
    {:ok, upload} = start(data)
    upload = Map.put(upload, :bytes, byte_size(data))
    [{1, part} | _rest] = chunks(data, 5 * @mib)
    [signed] = sign(upload, [{1, part}])

    # Other bytes than the checksum signed, and another size than signed.
    assert put(signed, :binary.copy("x", byte_size(part))) == 400
    assert put(signed, binary_part(part, 0, 100)) == 400

    # The signature tampered with, and another key's URL.
    assert put(%{signed | url: String.replace(signed.url, "part=1", "part=2")}, part) == 403

    other =
      String.replace(signed.url, upload.key, String.replace(upload.key, "export", "other"))

    assert put(%{signed | url: other}, part) in [403, 404]

    assert {:ok, []} = Storehouse.multipart_parts(upload.key, upload.upload_id, adapter: Local)

    # Signed for an upload that is not there (given up meanwhile).
    :ok = Storehouse.abort_multipart(upload.key, upload.upload_id, adapter: Local)
    assert put(signed, part) == 404
  end

  test "parts from the app (tus), the uploads the sweeper finds, and one given up", %{root: root} do
    data = zip(6 * @mib)
    {:ok, upload} = start(data)

    for {n, part} <- chunks(data, 5 * @mib),
        do:
          assert(
            {:ok, %{number: ^n}} = Local.multipart_put(upload.key, upload.upload_id, n, part)
          )

    assert {:ok, [%{key: key, upload_id: id, started_at: %DateTime{}}]} =
             Local.multipart_uploads("accounts/7/")

    assert {key, id} == {upload.key, upload.upload_id}
    assert {:ok, []} = Local.multipart_uploads("accounts/8/")

    :ok = Storehouse.abort_multipart(upload.key, upload.upload_id, adapter: Local)
    assert File.ls!(Path.join(root, "@multipart")) == []
    assert {:ok, []} = Local.multipart_uploads("")

    # Given up twice, and an id that is not one: nothing to do.
    assert :ok = Storehouse.abort_multipart(upload.key, upload.upload_id, adapter: Local)
    assert :ok = Storehouse.abort_multipart(upload.key, "../../etc", adapter: Local)
  end

  test "the sweeper gives up an upload in parts started too long ago", %{root: root} do
    {:ok, young} = start(zip(6 * @mib))
    {:ok, old} = start(zip(6 * @mib))

    # Started two days ago.
    upload_json = Path.join([root, "@multipart", old.upload_id, "upload.json"])
    started = DateTime.utc_now() |> DateTime.add(-2 * 86_400) |> DateTime.to_iso8601()
    upload = upload_json |> File.read!() |> Storehouse.JSON.decode!()
    File.write!(upload_json, Storehouse.JSON.encode!(%{upload | "started_at" => started}))

    assert {:ok, 1} = Storehouse.Sweeper.sweep(adapter: Local, max_age: 86_400)
    assert File.ls!(Path.join(root, "@multipart")) == [young.upload_id]
  end
end
