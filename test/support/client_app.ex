defmodule StorehouseTest.ClientApp do
  @moduledoc """
  An app for the JavaScript client's end-to-end test: its presign and
  register endpoints, and the local store's plug, which takes the uploads.
  """
  use Plug.Router

  plug(Storehouse.Local.Plug)
  plug(:secret)
  plug(:match)
  plug(:dispatch)

  forward("/files/presign",
    to: Storehouse.Plug.Presign,
    init_opts: [owner: "accounts/42", accept: Storehouse.Check.images(), room: 100_000]
  )

  forward("/files/register",
    to: Storehouse.Plug.Register,
    init_opts: [owner: "accounts/42", accept: Storehouse.Check.images()]
  )

  # Large files in parts, straight to the bucket at S3_ENDPOINT.
  forward("/files/multipart",
    to: Storehouse.Plug.Multipart,
    init_opts: [owner: "accounts/42", adapter: Storehouse.S3, part_bytes: 5_242_880]
  )

  # The same, to the local disk, through the local store's plug.
  forward("/files/multipart-local",
    to: Storehouse.Plug.Multipart,
    init_opts: [owner: "accounts/42", adapter: Storehouse.Local, part_bytes: 5_242_880]
  )

  # What a Phoenix endpoint gives every conn.
  defp secret(conn, _opts), do: %{conn | secret_key_base: String.duplicate("s", 64)}

  match _ do
    send_resp(conn, 404, "")
  end
end
