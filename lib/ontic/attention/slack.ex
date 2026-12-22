defmodule Ontic.Attention.Slack do
  @moduledoc """
  Home's Slack source: the owner's unread DMs and the channels that mention
  them, from mcpd's `slack_unreads` read tool called as client ontic
  (ontic.attention.six_sources). It only reads: nothing here posts, reacts
  or marks a message read (ontic.attention.slack_never_replies).

  It asks twice, narrowly: the unread DMs, and the channels that mention
  them, each with its newest message. mcpd fetches a channel's newest
  message one Slack call at a time, so one read over every unread channel
  ran past the timeout for anyone with many unread channels.

  Each conversation keeps its newest message's ts as its marker, so an ack
  holds until a newer message arrives (ontic.attention.ack_until_newer_marker),
  and the newest message's first line in plain words
  (`Ontic.Attention.SlackText`) as a preview. The preview stays in
  memory with the refresh's items, never in the database.
  """
  alias Ontic.Attention.SlackText
  alias Ontic.Mcpd.{Client, Poller}

  @newest %{"include_messages" => true, "max_messages_per_channel" => 1, "max_channels" => 50}
  @reads [
    Map.put(@newest, "channel_types", "im,mpim"),
    Map.merge(@newest, %{
      "channel_types" => "public_channel,private_channel",
      "mentions_only" => true
    })
  ]
  @receive_timeout to_timeout(second: 40)

  @typedoc "One unread conversation: a DM or a channel that mentions the owner."
  @type conversation :: %{
          id: String.t(),
          kind: :dm | :mention,
          mentions: non_neg_integer(),
          unread: non_neg_integer(),
          marker: String.t(),
          preview: String.t()
        }

  @doc """
  Reads the unread DMs and mentions. Options: `:client`, passed to
  `Ontic.Mcpd.Client` (default: the poller's).
  """
  @spec read(keyword()) :: {:ok, [conversation()]} | {:error, String.t()}
  def read(opts \\ []) do
    client =
      opts
      |> Keyword.get_lazy(:client, &Poller.client/0)
      |> Keyword.put_new(:receive_timeout, @receive_timeout)

    @reads
    |> Task.async_stream(&unreads(&1, client), timeout: :infinity, ordered: true)
    |> Enum.reduce_while({:ok, []}, fn
      {:ok, {:ok, found}}, {:ok, acc} -> {:cont, {:ok, acc ++ found}}
      {:ok, {:error, message}}, _acc -> {:halt, {:error, message}}
    end)
    |> case do
      {:ok, found} -> {:ok, Enum.uniq_by(found, & &1.id)}
      error -> error
    end
  end

  defp unreads(args, client) do
    case Client.call("slack_unreads", args, client) do
      {:ok, %{"isError" => true} = result} ->
        {:error,
         "mcpd's slack_unreads failed: #{result |> text() |> unref() |> String.slice(0, 200)}"}

      {:ok, result} ->
        parse(text(result))

      {:error, message} ->
        {:error, unref(message)}
    end
  end

  defp text(%{"content" => [%{"text" => text} | _]}) when is_binary(text), do: text
  defp text(_result), do: ""

  @op_ref ~r/'op:\/\/[^']*'|"op:\/\/[^"]*"|op:\/\/\S+/
  @op_or_auth ~r/1password|authorization timeout|biometric|not signed in|session expired|account is locked|invalid_auth|token_revoked|token_expired|not_authed|unauthorized/i

  # mcpd names the 1Password item it could not read; home shows the error,
  # so the item's reference stays out of it, quoted (with spaces) or bare,
  # and 1Password/auth errors surface an actionable diagnostic.
  defp unref(text) do
    has_op? = Regex.match?(@op_ref, text)
    cleaned = String.replace(text, @op_ref, "a 1Password item")

    if has_op? or Regex.match?(@op_or_auth, cleaned) do
      "1Password locked or MCP auth expired (#{cleaned})"
    else
      cleaned
    end
  end

  defp parse(text) do
    case Jason.decode(text) do
      {:ok, %{"channels" => channels}} when is_list(channels) ->
        {:ok, Enum.flat_map(channels, &conversation/1)}

      _ ->
        {:error, "mcpd's slack_unreads answered something other than its channel list."}
    end
  end

  defp conversation(%{"id" => id} = entry) when is_binary(id) and id != "" do
    mentions = count(entry["mention_count"])

    kind =
      cond do
        entry["kind"] in ["im", "mpim"] -> :dm
        mentions > 0 -> :mention
        true -> nil
      end

    newest = newest(entry["recent"])

    if kind do
      [
        %{
          id: id,
          kind: kind,
          mentions: mentions,
          unread: count(entry["unread_count"]),
          marker: to_string(newest["ts"] || entry["last_read"] || ""),
          preview: preview(newest["text"])
        }
      ]
    else
      []
    end
  end

  defp conversation(_entry), do: []

  defp newest([%{} = message | _]), do: message
  defp newest(_recent), do: %{}

  defp count(n) when is_integer(n) and n > 0, do: n
  defp count(_n), do: 0

  # The first line in plain words (`Ontic.Attention.SlackText`), cleaned
  # before the cut so the cut never splits a link or a date token.
  defp preview(text) when is_binary(text) do
    text
    |> String.split("\n", parts: 2)
    |> hd()
    |> SlackText.plain()
    |> String.trim()
    |> String.slice(0, 140)
  end

  defp preview(_text), do: ""

  @doc """
  Whether Slack marker `a` is newer than `b`: Slack ts strings compare as
  seconds, then the fraction. An empty marker is the oldest.
  """
  @spec newer?(String.t(), String.t()) :: boolean()
  def newer?(a, b), do: ts(a) > ts(b)

  defp ts(marker) do
    case String.split(to_string(marker), ".", parts: 2) do
      [secs, frac] -> {int(secs), int(String.pad_trailing(frac, 6, "0"))}
      [secs] -> {int(secs), 0}
    end
  end

  defp int(text) do
    case Integer.parse(text) do
      {n, _rest} -> n
      :error -> 0
    end
  end
end
