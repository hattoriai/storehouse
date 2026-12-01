if Code.ensure_loaded?(Igniter) do
  defmodule Mix.Tasks.Storehouse.Upgrade do
    @moduledoc false
    # Run by `mix igniter.upgrade storehouse`, from a version to another:
    # the changes each version between them asks of an app's code.
    use Igniter.Mix.Task

    @impl Igniter.Mix.Task
    def info(_argv, _composing_task) do
      %Igniter.Mix.Task.Info{group: :storehouse, positional: [:from, :to]}
    end

    @impl Igniter.Mix.Task
    def igniter(igniter) do
      %{from: from, to: to} = igniter.args.positional

      Igniter.Upgrades.run(igniter, from, to, Storehouse.Igniter.Upgrades.all(),
        custom_opts: igniter.args.options
      )
    end
  end
else
  defmodule Mix.Tasks.Storehouse.Upgrade do
    @moduledoc false
    use Mix.Task

    @impl Mix.Task
    def run(_argv) do
      Mix.shell().error("""
      mix storehouse.upgrade needs Igniter: add {:igniter, "~> 0.9", only: [:dev, :test]}
      to the deps. The Upgrading guide has the steps to upgrade by hand.
      """)

      exit({:shutdown, 1})
    end
  end
end
