defmodule Ontic.Harness.Command do
  @moduledoc """
  What a session asks of its harness (03 section 5.1): a prompt, an answer
  to an approval request, a cancel of the running turn, a close, or a drop
  from run free to ask-first or gate-answered mid-session, which Claude does
  with `set_permission_mode`, or a fresh report of its MCP servers
  (`:mcp_status`), which a harness that cannot ask refuses.

  A prompt carries its Ontic message id and, on a fresh session's first
  prompt that does not start with a command, the `<ontic-context>` block
  that goes at its top (`text/1`).
  """

  alias Ontic.Attachments

  @type prompt :: %{
          optional(:turn_seq) => pos_integer(),
          optional(:attachments) => [map()],
          message_id: String.t(),
          text: String.t(),
          context: String.t() | nil
        }

  @raster ~w(image/png image/jpeg image/gif image/webp)

  @doc """
  The attachments that go to a harness as image input: PNG, JPEG, GIF and
  WebP, in order, while they total at most 8 MB. A provider refuses more, or
  a picture too wide or tall, so the rest go as paths (`text/1`).
  """
  @spec images(prompt()) :: [map()]
  def images(prompt) do
    {images, _spent} =
      prompt
      |> Map.get(:attachments, [])
      |> Enum.filter(&(&1.mime in @raster and edge(&1) <= Attachments.max_dimension()))
      |> Enum.flat_map_reduce(0, fn image, spent ->
        spent_with = spent + bytes(image)

        if spent_with <= Attachments.max_bytes(),
          do: {[image], spent_with},
          else: {[], spent}
      end)

    images
  end

  defp edge(image), do: max(image[:width] || 0, image[:height] || 0)

  defp bytes(%{path: path}) do
    case File.stat(path) do
      {:ok, %File.Stat{size: size}} -> size
      {:error, _reason} -> 0
    end
  end

  @doc "The encoded bytes and MIME type for each readable image."
  def encoded_images(prompt) do
    for %{mime: mime, path: path} <- images(prompt), {:ok, bytes} <- [File.read(path)] do
      {mime, Base.encode64(bytes)}
    end
  end

  @type t ::
          {:steer, prompt()}
          | {:unsteer, String.t()}
          | {:prompt, prompt()}
          | {:approval, request_id :: term(), :allow | :deny, note :: String.t() | nil}
          | :cancel
          | :close
          | {:permission_mode, :ask | :gate_answered}
          | :mcp_status

  @doc """
  A prompt's text as the harness gets it, with one `Attached file (name):
  path` line for each attachment that does not go as image input (a video, a
  PDF, a text file, an SVG, a very large picture), so every harness can read
  it from disk.
  """
  @spec text(prompt()) :: String.t()
  def text(prompt) do
    files =
      for %{path: path} = ref <- Map.get(prompt, :attachments, []) -- images(prompt) do
        "Attached file (#{one_line(ref[:name] || Path.basename(path))}): " <> path
      end

    [prompt.context, prompt.text | files]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join("\n\n")
  end

  # A file name can hold a line break, which would read as prompt text of its own.
  defp one_line(name), do: String.replace(name, ~r/[\p{Cc}\x{2028}\x{2029}]+/u, " ")

  @doc "An optional text block shared by the three wire formats."
  def text_blocks(text) do
    if String.trim(text) == "", do: [], else: [%{"type" => "text", "text" => text}]
  end
end
