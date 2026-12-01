defmodule Storehouse.IgniterTest do
  # mix storehouse.install and the upgrades of mix igniter.upgrade, on
  # projects of Igniter's tests: their files changed in memory only.
  use ExUnit.Case, async: true

  import Igniter.Test

  @endpoint """
  defmodule TestWeb.Endpoint do
    use Phoenix.Endpoint, otp_app: :test

    plug Plug.Static, at: "/", from: :test
    plug Plug.Session, store: :cookie
    plug TestWeb.Router
  end
  """

  # A Phoenix app's: Phoenix's formatter writes `plug` without parentheses.
  @formatter """
  [inputs: ["{config,lib}/**/*.{ex,exs}"], locals_without_parens: [plug: 1, plug: 2]]
  """

  defp phoenix(files \\ %{}) do
    test_project(
      files:
        Map.merge(
          %{
            ".formatter.exs" => @formatter,
            "lib/test_web/endpoint.ex" => @endpoint,
            "lib/test_web/router.ex" => "defmodule TestWeb.Router do\n  use Phoenix.Router\nend\n"
          },
          files
        )
    )
  end

  defp install(igniter, argv \\ []), do: Igniter.compose_task(igniter, "storehouse.install", argv)

  defp content(igniter, path),
    do: igniter.rewrite |> Rewrite.source!(path) |> Rewrite.Source.get(:content)

  describe "mix storehouse.install" do
    test "the local disk everywhere, and its plug before the router" do
      igniter = install(phoenix())

      assert content(igniter, "config/dev.exs") =~
               ~s|config :storehouse, Storehouse.Local, root: Path.expand("../tmp/uploads", __DIR__)|

      assert content(igniter, "config/test.exs") =~
               ~s|Path.expand("../tmp/test_uploads", __DIR__)|

      assert content(igniter, "config/runtime.exs") =~
               ~s|root: System.get_env("STOREHOUSE_ROOT") \|\| "/var/lib/test/uploads"|

      assert_has_patch(igniter, "lib/test_web/endpoint.ex", """
      5 5   |  plug Plug.Session, store: :cookie
        6 + |  plug Storehouse.Local.Plug
      6 7   |  plug TestWeb.Router
      """)

      assert_has_notice(igniter, &(&1 =~ "STOREHOUSE_ROOT"))
    end

    test "a provider in production, from the environment, and the local disk in development" do
      igniter = install(phoenix(), ~w(--store r2))
      runtime = content(igniter, "config/runtime.exs")

      assert runtime =~ "if config_env() == :prod do"
      assert runtime =~ "config :storehouse, adapter: Storehouse.S3"
      assert runtime =~ ~s|bucket: System.fetch_env!("R2_BUCKET")|
      assert runtime =~ ~s|region: "auto"|

      assert runtime =~
               ~s|endpoint: "https://" <> System.fetch_env!("R2_ACCOUNT_ID") <> ".r2.cloudflarestorage.com"|

      assert runtime =~ ~s|secret_access_key: System.fetch_env!("R2_SECRET_ACCESS_KEY")|
      assert content(igniter, "config/dev.exs") =~ "Storehouse.Local"

      assert_has_notice(igniter, &(&1 =~ "R2_BUCKET, R2_ACCOUNT_ID, R2_ACCESS_KEY_ID"))
    end

    test "--bucket and --region are written as they are" do
      runtime =
        phoenix()
        |> install(~w(--store s3 --bucket my-uploads --region eu-west-1))
        |> content("config/runtime.exs")

      assert runtime =~ ~s|bucket: "my-uploads"|
      assert runtime =~ ~s|region: "eu-west-1"|
      refute runtime =~ "endpoint:"
    end

    test "each provider's endpoint" do
      for {store, endpoint} <- [
            tigris: ~s|endpoint: "https://fly.storage.tigris.dev"|,
            minio: ~s|endpoint: System.fetch_env!("MINIO_ENDPOINT")|,
            b2:
              ~s|endpoint: "https://s3." <> System.fetch_env!("B2_REGION") <> ".backblazeb2.com"|,
            spaces: ~s|endpoint: "https://" <> "nyc3" <> ".digitaloceanspaces.com"|,
            gcs: ~s|endpoint: "https://storage.googleapis.com"|
          ] do
        argv =
          if store == :spaces, do: ~w(--store spaces --region nyc3), else: ["--store", "#{store}"]

        igniter = install(phoenix(), argv)

        assert content(igniter, "config/runtime.exs") =~ endpoint, "#{store}"
        # MinIO takes If-None-Match, as Storehouse.S3's docs say.
        if store != :minio, do: assert_has_notice(igniter, &(&1 =~ "if_none_match: false"))
      end
    end

    test "run again, it changes nothing" do
      phoenix()
      |> install(~w(--store r2))
      |> apply_igniter!()
      |> install(~w(--store r2))
      |> assert_unchanged()
    end

    test "an unknown store is refused" do
      phoenix()
      |> install(~w(--store dropbox))
      |> assert_has_issue(&(&1 =~ ~s|Unknown store "dropbox"|))
    end

    test "with no endpoint, it says where the plug goes" do
      test_project()
      |> install()
      |> assert_has_notice(&(&1 =~ "plug Storehouse.Local.Plug"))
    end

    test "--library adds the migration of a library of files" do
      repo =
        "defmodule Test.Repo do\n  use Ecto.Repo, otp_app: :test, adapter: Ecto.Adapters.Postgres\nend\n"

      igniter = install(phoenix(%{"lib/test/repo.ex" => repo}), ~w(--library))

      [migration] =
        igniter.rewrite
        |> Rewrite.sources()
        |> Enum.map(& &1.path)
        |> Enum.filter(&(&1 =~ ~r/_add_storehouse_blobs\.exs$/))

      assert content(igniter, migration) =~ "def up, do: Storehouse.Ecto.Migrations.up()"
    end
  end

  describe "mix storehouse.upgrade, to 0.6" do
    @user """
    defmodule Test.User do
      use Ecto.Schema

      schema "users" do
        field :avatar, Storehouse.Ecto.File
        field(:photos, {:array, Storehouse.Ecto.File}, default: [])
      end
    end
    """

    defp upgrade(igniter, from \\ "0.5.0", to \\ "0.6.0"),
      do: Igniter.compose_task(igniter, "storehouse.upgrade", [from, to])

    test "names the app's stores, and says how to write the names into its files" do
      igniter =
        test_project(
          files: %{
            "lib/test/media.ex" => "defmodule Test.Media do\n  use Storehouse.S3\nend\n",
            "lib/test/private_files.ex" =>
              "defmodule Test.PrivateFiles do\n  use Storehouse.Local, otp_app: :test\nend\n",
            "lib/test/user.ex" => @user
          }
        )
        |> upgrade()

      assert content(igniter, "config/config.exs") =~
               "config :storehouse, stores: [media: Test.Media, private_files: Test.PrivateFiles]"

      assert_has_notice(igniter, fn notice ->
        notice =~ "--schema Test.User --field avatar" and
          notice =~ "--schema Test.User --field photos"
      end)
    end

    test "two stores that end the same get longer names, and a library its command" do
      igniter =
        test_project(
          files: %{
            "lib/test/videos/store.ex" =>
              "defmodule Test.Videos.Store do\n  use Storehouse.S3\nend\n",
            "lib/test/images/store.ex" =>
              "defmodule Test.Images.Store do\n  use Storehouse.S3\nend\n",
            "lib/test/photos.ex" =>
              "defmodule Test.Photos do\n  def get(id), do: Storehouse.Ecto.Blob.to_file(id)\nend\n"
          }
        )
        |> upgrade()

      assert content(igniter, "config/config.exs") =~
               "stores: [images_store: Test.Images.Store, videos_store: Test.Videos.Store]"

      assert_has_notice(igniter, &(&1 =~ "--schema Storehouse.Ecto.Blob"))
    end

    test "an app with no store of its own, or from 0.6, has nothing to change" do
      test_project() |> upgrade() |> assert_unchanged()

      test_project(
        files: %{"lib/test/media.ex" => "defmodule Test.Media do\n  use Storehouse.S3\nend\n"}
      )
      |> upgrade("0.6.0", "0.6.1")
      |> assert_unchanged()
    end
  end
end
