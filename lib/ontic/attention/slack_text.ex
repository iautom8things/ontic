defmodule Ontic.Attention.SlackText do
  @moduledoc """
  A Slack message's mrkdwn as plain words for Home's titles
  (ontic.attention.slack_plain_preview): a date token reads its fallback,
  a broadcast or group mention its handle, a link its label or its short
  address, a channel `#name` and a user `@name`; the bold, italic, strike
  and code markers drop, and `&amp;`, `&lt;` and `&gt;` read as the
  characters they stand for.
  """

  @token ~r/<([^<>]*)>/
  @markers ~r/(?<![\w*_~`])([*_~`])(?=\S)(.+?)(?<=\S)\1(?![\w*_~`])/u

  @doc """
  The plain words of `text`, a Slack mrkdwn message:

      iex> Ontic.Attention.SlackText.plain("*Today*-<!date^1796965200^{date_long}|2026-12-11>")
      "Today-2026-12-11"
  """
  @spec plain(String.t() | nil) :: String.t()
  def plain(text) when is_binary(text) do
    text
    |> then(&Regex.replace(@token, &1, fn _all, inner -> token(inner) end))
    |> strip_markers()
    |> String.replace("&lt;", "<")
    |> String.replace("&gt;", ">")
    |> String.replace("&amp;", "&")
  end

  def plain(_text), do: ""

  defp token("!date^" <> rest), do: label(rest) || ""
  defp token("!subteam^" <> rest), do: handle(label(rest) || id(rest))
  defp token("!" <> special), do: "@" <> id(special)
  defp token("#" <> rest), do: "#" <> (label(rest) || id(rest))
  defp token("@" <> rest), do: "@" <> (label(rest) || id(rest))

  defp token(link) do
    case String.split(link, "|", parts: 2) do
      [_url, label] when label != "" -> label
      [url | _none] -> short_url(url)
    end
  end

  # The words after a token's last pipe, else nil. Slack often sends a
  # mention with an empty label (`<#C0123|>`), which reads as none.
  defp label(rest) do
    case String.split(rest, "|") do
      [_only] -> nil
      parts -> if List.last(parts) == "", do: nil, else: List.last(parts)
    end
  end

  # A token's id, before its first pipe: "C0123" in `C0123|general`.
  defp id(rest), do: rest |> String.split("|", parts: 2) |> hd()

  defp handle("@" <> _rest = handle), do: handle
  defp handle(name), do: "@" <> name

  # An address without its scheme or a trailing slash: "example.com/a".
  defp short_url(url) do
    url
    |> String.replace(~r{\A(https?://|mailto:)}, "")
    |> String.trim_trailing("/")
  end

  # Markers can nest (`*_both_*`), so strip until nothing changes.
  defp strip_markers(text) do
    case Regex.replace(@markers, text, "\\2") do
      ^text -> text
      stripped -> strip_markers(stripped)
    end
  end
end
