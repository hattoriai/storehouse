defmodule Storehouse.Analyzer.Preview do
  @moduledoc """
  A step (`Storehouse.Analyzer`) that makes the image a file that is not
  one shows in its place: a PDF's first page, a video's frame. It is a
  JPEG of at most `:max_side` pixels a side, stored beside the file's
  variants (`Storehouse.Variants.preview_key/2`): deleted with the file,
  forgotten by a CDN with it, and the image its variants are drawn from,
  so that a PDF or a video has thumbnails and `srcset` sizes as a photo
  does. `Storehouse.preview_url/2` gives its URL.

      Storehouse.store(path, analyze: [Storehouse.Analyzer.Preview])

  Its result: the preview's `"key"`, `"width"`, `"height"` and `"bytes"`.
  An image is its own preview: the step skips it, and any other type.

  It needs, on the app's server, Poppler's `pdftoppm` for a PDF, and
  FFmpeg (`ffmpeg`, `ffprobe`) for a video; without them the step fails,
  with which is missing, and runs again the next time. They read files
  people uploaded: keep them up to date. Each runs for at most `:timeout`
  milliseconds, where the system has `timeout` (Linux, and macOS with
  coreutils).

  ## Options

    * `:max_side` - the preview's largest side, in pixels. The default is
      1600.
    * `:at` - the second of a video its frame is taken at. The default is
      one second in, or the middle of a shorter video.
    * `:timeout` - in milliseconds. The default is a minute.
    * `:pdftoppm`, `:ffmpeg`, `:ffprobe` - the programs, where they are
      not on the `PATH`.
  """

  @behaviour Storehouse.Analyzer

  alias Storehouse.Analyzer.Duration

  @impl true
  def name, do: "preview"

  @impl true
  def analyze(%Storehouse.File{content_type: "application/pdf"} = file, path, opts),
    do: made(file, opts, &page(path, &1, opts))

  def analyze(%Storehouse.File{content_type: "video/" <> _} = file, path, opts),
    do: made(file, opts, &frame(path, &1, opts))

  def analyze(_file, _path, _opts), do: :skip

  # The image drawn to a temporary file, checked as a JPEG, and stored.
  defp made(file, opts, draw) do
    image = Storehouse.tmp_path("preview") <> ".jpg"
    adapter = Keyword.get_lazy(opts, :adapter, &Storehouse.adapter/0)

    try do
      with :ok <- draw.(image),
           {:ok, %{content_type: "image/jpeg"} = drawn} <-
             Storehouse.Check.describe(image, "image/jpeg", []),
           key = Storehouse.Variants.preview_key(file.key, opts),
           meta = %{
             name: "preview.jpg",
             content_type: "image/jpeg",
             bytes: drawn.bytes,
             checksum: Storehouse.checksum(image)
           },
           {:ok, _url} <- adapter.put(key, image, meta) do
        {:ok,
         %{"key" => key, "width" => drawn.width, "height" => drawn.height, "bytes" => drawn.bytes}}
      else
        {:ok, _not_an_image} -> {:error, :no_preview}
        {:error, :enoent} -> {:error, :no_preview}
        {:error, _reason} = error -> error
      end
    after
      File.rm(image)
    end
  end

  # The first page, scaled to `:max_side`, as `image`.
  defp page(path, image, opts) do
    args = [
      "-jpeg",
      "-singlefile",
      "-f",
      "1",
      "-l",
      "1",
      "-scale-to",
      Integer.to_string(max_side(opts)),
      path,
      Path.rootname(image)
    ]

    run(Keyword.get(opts, :pdftoppm, "pdftoppm"), args, opts)
  end

  # The frame at `:at`, else a second in, or the middle of a shorter video.
  defp frame(path, image, opts) do
    with {:ok, at} <- at(path, opts) do
      side = max_side(opts)

      run(
        Keyword.get(opts, :ffmpeg, "ffmpeg"),
        [
          "-v",
          "error",
          "-y",
          "-ss",
          :erlang.float_to_binary(at / 1, decimals: 3),
          "-i",
          path,
          "-frames:v",
          "1",
          "-vf",
          "scale='min(#{side},iw)':'min(#{side},ih)':force_original_aspect_ratio=decrease",
          "-q:v",
          "3",
          image
        ],
        opts
      )
    end
  end

  defp at(path, opts) do
    case opts[:at] do
      at when is_number(at) and at >= 0 ->
        {:ok, at}

      nil ->
        with {:ok, seconds} <- Duration.seconds(path, opts), do: {:ok, min(1.0, seconds / 2)}
    end
  end

  defp max_side(opts), do: Keyword.get(opts, :max_side, 1600)

  @doc false
  # A program run on a file, for at most `:timeout`: `:ok`, or why not.
  def run(program, args, opts) do
    with {:ok, _output} <- output(program, args, opts), do: :ok
  end

  @doc false
  # What the program wrote, when it ended well.
  def output(program, args, opts) do
    seconds = div(Keyword.get(opts, :timeout, 60_000) + 999, 1000)

    with {:found, executable} when is_binary(executable) <-
           {:found, System.find_executable(program)},
         {command, args} = limited(executable, args, seconds),
         {output, 0} <- System.cmd(command, args, stderr_to_stdout: true) do
      {:ok, output}
    else
      {:found, nil} -> {:error, {:not_installed, program}}
      {_output, 124} -> {:error, {Path.basename(program), :timeout}}
      {output, status} -> {:error, {Path.basename(program), status, String.slice(output, 0, 300)}}
    end
  end

  # Under `timeout` where the system has it: stopped after `seconds`.
  defp limited(executable, args, seconds) do
    case System.find_executable("timeout") do
      nil -> {executable, args}
      timeout -> {timeout, ["--kill-after=5", Integer.to_string(seconds), executable | args]}
    end
  end
end
