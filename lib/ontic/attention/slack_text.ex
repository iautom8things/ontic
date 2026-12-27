defmodule Ontic.Attention.SlackText do
  @moduledoc """
  A Slack message's mrkdwn as plain words for Home's titles
  (ontic.attention.slack_plain_preview): a date token reads its fallback,
  a broadcast or group mention its handle, a link its label or its host, a
  channel `#name` and a user `@name`, or "someone" when nobody knows the
  id. A token mcpd cut in its middle reads the same as far as it goes. The bold, italic, strike
  and code markers drop, and `&amp;`, `&lt;` and `&gt;` read as the
  characters they stand for.
  """

  @token ~r/<([^<>]*)>/
  # Slack writes a typed < as &lt;, so an open one starts a token.
  @cut ~r/<([^<>]*)…\z/u
  @person ~r/<@([A-Z0-9]+)/
  @markers ~r/(?<![\w*_~`])([*_~`])(?=\S)(.+?)(?<=\S)\1(?![\w*_~`])/u

  @doc """
  The plain words of `text`, a Slack mrkdwn message:

      iex> Ontic.Attention.SlackText.plain("*Today*-<!date^1796965200^{date_long}|2026-12-11>")
      "Today-2026-12-11"
  """
  @spec plain(String.t() | nil, %{String.t() => String.t()}) :: String.t()
  def plain(text, names \\ %{})

  def plain(text, names) when is_binary(text) do
    text
    |> then(&Regex.replace(@token, &1, fn _all, inner -> token(inner, names) end))
    |> then(&Regex.replace(@cut, &1, fn _all, inner -> cut(inner) <> "…" end))
    |> strip_markers()
    |> String.replace("&lt;", "<")
    |> String.replace("&gt;", ">")
    |> String.replace("&amp;", "&")
  end

  def plain(_text, _names), do: ""

  @doc "The Slack ids of the people `text` mentions."
  @spec people(String.t() | nil) :: [String.t()]
  def people(text) when is_binary(text),
    do: @person |> Regex.scan(text, capture: :all_but_first) |> List.flatten()

  def people(_text), do: []

  defp token("!date^" <> rest, _names), do: label(rest) || ""
  defp token("!subteam^" <> rest, _names), do: handle(label(rest) || id(rest))
  defp token("!" <> special, _names), do: "@" <> id(special)
  defp token("#" <> rest, _names), do: "#" <> (label(rest) || id(rest))

  defp token("@" <> rest, names) do
    case label(rest) || names[id(rest)] do
      nil -> "someone"
      name -> "@" <> name
    end
  end

  defp token(link, _names) do
    case String.split(link, "|", parts: 2) do
      [_url, label] when label != "" -> if link?(label), do: host(label), else: label
      [url | _none] -> host(url)
    end
  end

  # A cut token keeps its label's start, or a link's host. A cut id names nobody.
  defp cut(inner) do
    case {label(inner), inner} do
      {nil, "http" <> _rest} -> if inner =~ ~r{://[^/]+/}, do: host(inner), else: ""
      {nil, _id} -> ""
      {_label, _token} -> token(inner, %{})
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

  defp link?(text), do: text =~ ~r{\Ahttps?://\S+\z}

  # "example.com" in "https://example.com/a", and a mail link's address.
  defp host(url) do
    case URI.new(url) do
      {:ok, %URI{host: host}} when is_binary(host) and host != "" -> host
      _other -> String.replace(url, ~r{\A(https?://|mailto:)}, "")
    end
  end

  # Markers can nest (`*_both_*`), so strip until nothing changes.
  defp strip_markers(text) do
    case Regex.replace(@markers, text, "\\2") do
      ^text -> text
      stripped -> strip_markers(stripped)
    end
  end
end
