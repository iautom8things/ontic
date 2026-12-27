defmodule Ontic.Threads.Said do
  @moduledoc """
  What a person or an agent wrote in one prompt of a transcript
  (ontic.house.req.prose). A transcript keeps each prompt as the harness got
  it, so Ontic's own words sit in it too: the context block at its top, a
  recovery note, a watch's text. A thread's name must not come from those.
  """
  alias Ontic.Agents.HouseLines
  alias Ontic.Runtime.Inbox

  # A prompt can start with more than one block. One that a reader cut off
  # before its end runs to the end of the text.
  @context ~r/\A(?:\s*<ontic-context>\n.*?(?:<\/ontic-context>(?=\n|\z)|\z))+/s
  @routine ~r/\A[^\n]+'s routine "[^"\n]*", (?:sent on schedule|run manually)\.\z/

  # What Claude writes as the user when a background task ends and when it
  # goes on from a summary.
  @harness ["<task-notification>", "This session is being continued from a previous conversation"]

  @doc "Who wrote `prompt` and their words, or nil when Ontic or the harness did."
  @spec by(String.t()) :: {:person | :agent, String.t()} | nil
  def by(prompt) when is_binary(prompt) do
    text = prompt |> without_launch_lines() |> String.replace(@context, "") |> String.trim()

    case Inbox.stamped(text) do
      {%{from_kind: :watch}, _body} -> nil
      {%{by: :peer}, body} -> {:agent, body}
      {%{by: :system, via: via}, body} -> if via =~ @routine, do: {:person, body}
      nil -> if not String.starts_with?(text, ["[Ontic: " | @harness]), do: {:person, text}
    end
  end

  @doc """
  `prompt` from its context block on. Grok puts the launch instructions before
  the block on its first prompt when it has no system prompt channel. House
  lines can follow the provenance rule before the context begins.
  """
  @spec without_launch_lines(String.t()) :: String.t()
  def without_launch_lines(prompt) do
    with true <- String.contains?(prompt, "<ontic-context>"),
         [_, tail] <- Regex.split(launch_lines(), prompt, parts: 2) do
      "<ontic-context>" <> tail
    else
      _ -> prompt
    end
  end

  defp launch_lines do
    provenance =
      [HouseLines.provenance(:home), HouseLines.provenance(:starter)]
      |> Enum.uniq()
      |> Enum.map_join("|", &Regex.escape/1)

    ~r/(?:#{provenance})(?:\n- [^\n]+)*\n\n<ontic-context>/
  end
end
