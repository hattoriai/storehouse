defmodule Storehouse.Analyzer.Exif do
  @moduledoc """
  A step (`Storehouse.Analyzer`) that reads a photo's Exif: the camera
  and lens, the exposure, when it was taken, who made it. A JPEG's, a
  PNG's or a WebP's; other files are skipped (an AVIF's Exif is not read
  yet).

      Storehouse.store(path, analyze: [Storehouse.Analyzer.Exif])

      Storehouse.File.analyzed(file, "exif")
      #=> %{"make" => "FUJIFILM", "model" => "X100V", "f_number" => 2.0,
      #     "exposure_time" => 0.004, "iso" => 400, "focal_length" => 23.0,
      #     "date_time_original" => "2026:10:02 09:12:00", …}

  Its result holds the tags the photo has, as JSON keeps them: text with
  the padding cameras leave (NUL bytes) taken off, fractions as numbers.
  The tags: `make`, `model`, `software`, `date_time`, `orientation`,
  `artist`, `copyright`, `image_description`, `x_resolution`,
  `y_resolution`, `resolution_unit`, `date_time_original`,
  `offset_time_original`, `exposure_time`, `f_number`, `iso`,
  `focal_length`, `lens_make`, `lens_model`, `color_space`. Never where
  the photo was taken.

  Put it before `Storehouse.Analyzer.EditMetadata` when that one keeps
  only some tags: the steps run in their order, and each reads the file
  as the one before left it.
  """

  @behaviour Storehouse.Analyzer

  alias Storehouse.Image.{JPEG, PNG, WebP}

  # A JPEG's Exif is before its image data, in its first 64 KB segments.
  @jpeg_head 1024 * 1024

  @impl true
  def name, do: "exif"

  @impl true
  def analyze(%Storehouse.File{content_type: type}, path, _opts)
      when type in ["image/jpeg", "image/png", "image/webp"] do
    with {:ok, bytes} <- read(path, type),
         {:ok, tags} <- tags(type, bytes) do
      {:ok,
       Map.new(for {tag, value} <- tags, value = json(value), do: {Atom.to_string(tag), value})}
    end
  end

  def analyze(_file, _path, _opts), do: :skip

  defp read(path, "image/jpeg") do
    File.open(path, [:read, :binary], fn io ->
      case IO.binread(io, @jpeg_head) do
        bytes when is_binary(bytes) -> bytes
        _eof -> ""
      end
    end)
  end

  defp read(path, _type), do: File.read(path)

  defp tags("image/jpeg", bytes), do: JPEG.tags(bytes)
  defp tags("image/png", bytes), do: PNG.tags(bytes)
  defp tags("image/webp", bytes), do: WebP.tags(bytes)

  defp json(text) when is_binary(text) do
    text = text |> String.replace(<<0>>, "") |> String.trim()
    if text != "" and String.valid?(text), do: text
  end

  defp json({_numerator, 0}), do: nil
  defp json({numerator, denominator}), do: Float.round(numerator / denominator, 6)
  defp json(number) when is_number(number), do: number
  defp json(_other), do: nil
end
