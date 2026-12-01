defmodule Mix.Tasks.Storehouse.Install.Docs do
  @moduledoc false

  def short_doc, do: "Sets up Storehouse in an application"

  def example, do: "mix storehouse.install --store r2"

  def long_doc do
    """
    #{short_doc()}: where the files go, and the plug that serves them.

        mix igniter.install storehouse
        mix storehouse.install --store r2 --bucket my-app-uploads

    In development and in tests the files go to the local disk (`tmp/`),
    so the app needs no account to run. In production they go to the
    store of `--store`, configured in `config/runtime.exs` from the
    environment variables it names. It adds `plug Storehouse.Local.Plug`
    to the endpoint, before the router, to serve the local disk's files.

    ## Options

      * `--store` - where the files go in production: `local` (the
        default), `s3` (Amazon S3), `r2` (Cloudflare R2), `tigris`,
        `minio`, `b2` (Backblaze B2), `spaces` (DigitalOcean Spaces) or
        `gcs` (Google Cloud Storage's interoperability).
      * `--bucket`, `--region` - the bucket and its region, written in the
        config; by default they are read from environment variables.
      * `--library` - also adds the migration of a library of files
        (`Storehouse.Ecto.Blob`), for an app that keeps its files in a
        table of their own rather than in its records' columns.

    It does not add what the app has already, so it can run again.
    """
  end
end

if Code.ensure_loaded?(Igniter) do
  defmodule Mix.Tasks.Storehouse.Install do
    @shortdoc __MODULE__.Docs.short_doc()
    @moduledoc __MODULE__.Docs.long_doc()

    use Igniter.Mix.Task

    alias Igniter.Libs.Ecto, as: EctoLib
    alias Igniter.Project.Application, as: ProjectApp
    alias Igniter.Project.Config
    alias Storehouse.Igniter.Stores

    @impl Igniter.Mix.Task
    def info(_argv, _composing_task) do
      %Igniter.Mix.Task.Info{
        group: :storehouse,
        example: __MODULE__.Docs.example(),
        schema: [store: :string, bucket: :string, region: :string, library: :boolean],
        defaults: [store: "local", library: false]
      }
    end

    @impl Igniter.Mix.Task
    def igniter(igniter) do
      opts = igniter.args.options

      case Stores.kind(opts[:store]) do
        {:ok, kind} ->
          igniter
          |> Stores.local_in_dev_and_test()
          |> production(kind, opts)
          |> Stores.serve_local_files()
          |> library(opts[:library])

        {:error, message} ->
          Igniter.add_issue(igniter, message)
      end
    end

    defp production(igniter, :local, _opts) do
      app = ProjectApp.app_name(igniter)

      Config.configure_runtime_env(
        igniter,
        :prod,
        :storehouse,
        [Storehouse.Local, :root],
        {:code,
         quote(do: System.get_env("STOREHOUSE_ROOT") || unquote("/var/lib/#{app}/uploads"))}
      )
      |> Igniter.add_notice("""
      Storehouse keeps the files of production on the local disk, at
      STOREHOUSE_ROOT (or /var/lib/#{app}/uploads): a disk that outlives
      a deploy. See the Stores guide for S3 and the stores like it.
      """)
    end

    defp production(igniter, kind, opts) do
      igniter
      |> Config.configure_runtime_env(
        :prod,
        :storehouse,
        [:adapter],
        Storehouse.S3
      )
      |> Config.configure_runtime_env(
        :prod,
        :storehouse,
        [Storehouse.S3],
        {:code, Stores.s3_config(kind, opts)}
      )
      |> Igniter.add_notice(Stores.notice(kind, opts))
    end

    defp library(igniter, false), do: igniter

    defp library(igniter, true) do
      case EctoLib.select_repo(igniter) do
        {igniter, nil} ->
          Igniter.add_issue(igniter, "--library needs an Ecto repo, and the app has none.")

        {igniter, repo} ->
          EctoLib.gen_migration(igniter, repo, "add_storehouse_blobs",
            body: """
            def up, do: Storehouse.Ecto.Migrations.up()
            def down, do: Storehouse.Ecto.Migrations.down()
            """,
            on_exists: :skip
          )
      end
    end
  end
else
  defmodule Mix.Tasks.Storehouse.Install do
    @shortdoc __MODULE__.Docs.short_doc()
    @moduledoc __MODULE__.Docs.long_doc()

    use Mix.Task

    @impl Mix.Task
    def run(_argv) do
      Mix.shell().error("""
      mix storehouse.install needs Igniter: add {:igniter, "~> 0.9", only: [:dev, :test]}
      to the deps, or run `mix igniter.install storehouse`. The README has the
      steps to set Storehouse up by hand.
      """)

      exit({:shutdown, 1})
    end
  end
end
