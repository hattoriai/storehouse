if Code.ensure_loaded?(Igniter) do
  defmodule Storehouse.Igniter.Stores do
    @moduledoc false
    # What mix storehouse.install writes: the local disk in development and
    # tests, a store of S3's API in production by its provider's preset,
    # and the endpoint's plug of the local disk's files.

    alias Igniter.Code.Common
    alias Igniter.Code.Function, as: Call
    alias Igniter.Libs.Phoenix
    alias Igniter.Project.Config
    alias Igniter.Project.Module, as: ProjectModule

    @kinds ~w(local s3 r2 tigris minio b2 spaces gcs)a

    # Each provider's environment variables, endpoint and region, as their
    # docs give them. `nil` takes the region from the environment.
    @presets %{
      s3: %{env: "AWS", endpoint: nil, region: nil},
      r2: %{
        env: "R2",
        endpoint: {:interpolate, "https://", "R2_ACCOUNT_ID", ".r2.cloudflarestorage.com"},
        region: "auto"
      },
      tigris: %{env: "TIGRIS", endpoint: "https://fly.storage.tigris.dev", region: "auto"},
      minio: %{env: "MINIO", endpoint: {:env, "MINIO_ENDPOINT"}, region: "us-east-1"},
      b2: %{env: "B2", endpoint: {:region, "https://s3.", ".backblazeb2.com"}, region: nil},
      spaces: %{
        env: "SPACES",
        endpoint: {:region, "https://", ".digitaloceanspaces.com"},
        region: nil
      },
      gcs: %{env: "GCS", endpoint: "https://storage.googleapis.com", region: "auto"}
    }

    # The providers whose support of `If-None-Match` on an upload straight
    # to the bucket Storehouse's docs do not say.
    @unverified [:tigris, :b2, :spaces, :gcs]

    @doc false
    def kind(name) do
      case Enum.find(@kinds, &(Atom.to_string(&1) == name)) do
        nil ->
          {:error,
           "Unknown store #{inspect(name)}: give --store one of #{Enum.join(@kinds, ", ")}."}

        kind ->
          {:ok, kind}
      end
    end

    @doc false
    # The local disk under tmp/, which Phoenix's .gitignore leaves out.
    def local_in_dev_and_test(igniter) do
      igniter
      |> Config.configure_new(
        "dev.exs",
        :storehouse,
        [Storehouse.Local, :root],
        {:code, quote(do: Path.expand("../tmp/uploads", __DIR__))}
      )
      |> Config.configure_new(
        "test.exs",
        :storehouse,
        [Storehouse.Local, :root],
        {:code, quote(do: Path.expand("../tmp/test_uploads", __DIR__))}
      )
    end

    @doc false
    # The options of a store of S3's API, as code that reads the
    # environment in config/runtime.exs.
    def s3_config(kind, opts) do
      %{env: env, endpoint: endpoint, region: region} = Map.fetch!(@presets, kind)
      region = value(opts[:region] || region, "#{env}_REGION")

      [
        bucket: value(opts[:bucket], "#{env}_BUCKET"),
        region: region,
        endpoint: endpoint(endpoint, region),
        access_key_id: value(nil, "#{env}_ACCESS_KEY_ID"),
        secret_access_key: value(nil, "#{env}_SECRET_ACCESS_KEY")
      ]
      |> Enum.reject(fn {_key, code} -> is_nil(code) end)
    end

    defp value(nil, variable), do: quote(do: System.fetch_env!(unquote(variable)))
    defp value(literal, _variable), do: literal

    defp endpoint(nil, _region), do: nil
    defp endpoint(url, _region) when is_binary(url), do: url
    defp endpoint({:env, variable}, _region), do: value(nil, variable)

    defp endpoint({:interpolate, before, variable, rest}, _region),
      do: quote(do: unquote(before) <> System.fetch_env!(unquote(variable)) <> unquote(rest))

    defp endpoint({:region, before, rest}, region),
      do: quote(do: unquote(before) <> unquote(region) <> unquote(rest))

    @doc false
    def notice(kind, opts) do
      variables =
        kind
        |> s3_config(opts)
        |> Macro.prewalk([], fn
          {{:., _, [{:__aliases__, _, [:System]}, :fetch_env!]}, _, [name]} = node, acc ->
            {node, [name | acc]}

          node, acc ->
            {node, acc}
        end)
        |> elem(1)
        |> Enum.reverse()

      """
      Storehouse keeps the files of production in #{kind}, configured in
      config/runtime.exs from: #{Enum.join(variables, ", ")}.
      Development and tests keep them on the local disk, in tmp/.
      Uploads straight from the browser need the bucket's CORS: see
      "Uploads straight to the bucket" in Storehouse.S3's docs.
      """ <> unverified(kind)
    end

    defp unverified(kind) when kind in @unverified do
      """
      If the bucket refuses those uploads, set `if_none_match: false` in
      its config (Storehouse.S3's options).
      """
    end

    defp unverified(_kind), do: ""

    @doc false
    # `plug Storehouse.Local.Plug` in the endpoint, before the router: the
    # local disk's files at /uploads.
    def serve_local_files(igniter) do
      case Phoenix.select_endpoint(igniter) do
        {igniter, nil} ->
          Igniter.add_notice(igniter, """
          No Phoenix endpoint: serve the local disk's files with
          `plug Storehouse.Local.Plug` in the app's Plug pipeline.
          """)

        {igniter, endpoint} ->
          ProjectModule.find_and_update_module!(igniter, endpoint, &add_plug/1)
      end
    end

    defp add_plug(zipper) do
      if match?({:ok, _}, move_to_plug(zipper, &plug?(&1, [:Storehouse, :Local, :Plug]))) do
        {:ok, zipper}
      else
        case move_to_plug(zipper, &router?/1) do
          {:ok, router} ->
            {:ok, Common.add_code(router, "plug Storehouse.Local.Plug", placement: :before)}

          :error ->
            {:warning,
             "No `plug ...Router` in the endpoint: add `plug Storehouse.Local.Plug` before the router."}
        end
      end
    end

    defp move_to_plug(zipper, predicate) do
      Call.move_to_function_call(zipper, :plug, [1, 2], fn call ->
        Call.argument_matches_predicate?(call, 0, predicate)
      end)
    end

    defp plug?(zipper, parts), do: match?({:__aliases__, _, ^parts}, zipper.node)

    defp router?(%{node: {:__aliases__, _, parts}}), do: List.last(parts) == :Router
    defp router?(_zipper), do: false
  end
end
