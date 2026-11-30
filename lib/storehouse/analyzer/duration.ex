defmodule Storehouse.Analyzer.Duration do
  @moduledoc """
  A step (`Storehouse.Analyzer`) that reads a video's length, with
  FFmpeg's `ffprobe`: `%{"seconds" => 12.48}`. It skips every other type.

      Storehouse.store(path, analyze: [Storehouse.Analyzer.Duration])

  Options: `:ffprobe`, the program where it is not on the `PATH`, and
  `:timeout`, in milliseconds (a minute), as `Storehouse.Analyzer.Preview`.
  """

  @behaviour Storehouse.Analyzer

  alias Storehouse.Analyzer.Preview

  @impl true
  def name, do: "duration"

  @impl true
  def analyze(%Storehouse.File{content_type: "video/" <> _}, path, opts) do
    with {:ok, seconds} <- seconds(path, opts), do: {:ok, %{"seconds" => seconds}}
  end

  def analyze(_file, _path, _opts), do: :skip

  @doc false
  # The length of the media at `path`, in seconds.
  def seconds(path, opts) do
    args = ["-v", "error", "-show_entries", "format=duration", "-of", "default=nw=1:nk=1", path]

    with {:ok, output} <- Preview.output(Keyword.get(opts, :ffprobe, "ffprobe"), args, opts) do
      case Float.parse(String.trim(output)) do
        {seconds, ""} when seconds >= 0 -> {:ok, Float.round(seconds, 3)}
        _other -> {:error, :no_duration}
      end
    end
  end
end
