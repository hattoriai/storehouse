defmodule Storehouse.ClientMultipartLocalTest do
  # The JavaScript client, run by Node, sending a large file in parts
  # through the app's Storehouse.Plug.Multipart to the local disk, through
  # Storehouse.Local.Plug, as a browser would.
  use ExUnit.Case, async: false

  @moduletag :node

  setup do
    root = Path.join(System.tmp_dir!(), "storehouse-client-#{System.unique_integer([:positive])}")

    Application.put_env(:storehouse, Storehouse.Local,
      root: root,
      secret: String.duplicate("client-local-secret-", 2)
    )

    server =
      start_supervised!({Bandit, plug: StorehouseTest.ClientApp, port: 0, startup_log: false})

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)

    on_exit(fn ->
      Application.delete_env(:storehouse, Storehouse.Local)
      File.rm_rf!(root)
    end)

    %{base: "http://127.0.0.1:#{port}", root: root}
  end

  test "a large file in parts, to the local disk, put together, checked and kept", %{
    base: base,
    root: root
  } do
    script = Path.expand("../js/e2e_multipart.mjs", __DIR__)
    {output, status} = System.cmd("node", [script, base, "/files/multipart-local"])

    assert status == 0, output

    assert %{"status" => "registered", "value" => %{"file" => file}} =
             Storehouse.JSON.decode!(output)

    assert "accounts/42/" <> _ = file["key"]
    assert file["bytes"] == 12 * 1_048_576
    assert file["content_type"] == "application/zip"

    # The node script's bytes: a ZIP's first four, then i rem 251 at i.
    n = 12 * 1_048_576
    cycle = :binary.copy(:binary.list_to_bin(Enum.to_list(0..250)), div(n, 251) + 1)
    expected = <<0x50, 0x4B, 0x03, 0x04>> <> binary_part(cycle, 4, n - 4)

    assert File.read!(Path.join(root, file["key"])) == expected
    assert File.ls!(Path.join(root, "@multipart")) == []
  end
end
