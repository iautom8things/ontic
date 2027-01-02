defmodule Ontic.Sources.Fetch do
  @moduledoc """
  Live reads of the sources the backfill and `sources.refresh` take facts
  from, each answering items `%{id:, at:, locator:, text:}` in time order:

    * a Slack channel's messages through mcpd's `slack_conversations_history`,
      and a thread's replies through `slack_conversations_replies`;
    * a Jira filter's issues through mcpd's `jira_search` and
      `jira_get_issue`;
    * a bw board's tickets through `Ontic.Bw`. A board off the list fails
      with the way out: the Add this board item the refused call opened;
    * the text files under an artifact location (.md, .txt, .vtt).

  mcpd answers its read tools with text, not JSON, so the Slack and Jira
  parts read mcpd's own layouts: Slack's full message blocks
  ("─── @user  ts=... ───" then the body) and Jira's one line per issue
  ("KEY [status] type - summary (assignee, updated time)"). Nothing here
  stores what it read.

  Artifact locations are often in the vault, where macOS can hold a read,
  so they are read through `Ontic.Ops.Disk`: a read it holds, or a
  location it cannot read, fails the source with the path and why
  (ontic.platform.stalled_read_shown, ontic.platform.unreadable_folder_shown,
  ontic.platform.refused_read_shown).
  """
  alias Ontic.{Bw, Mcpd}
  alias Ontic.Backfill.Records
  alias Ontic.Ops.Disk

  @slack_page 200
  @slack_cap 1_000
  # How far the clock here may be behind Slack's.
  @clock_s 300
  @file_cap 40_000
  @files_cap 200
  @artifact_exts ~w(.md .txt .vtt)

  @type item :: %{
          optional(:author) => String.t(),
          id: String.t(),
          at: DateTime.t() | nil,
          locator: map(),
          text: String.t()
        }

  @doc """
  The messages of a Slack channel, newest `#{@slack_cap}` at most, oldest
  first. Option `:since` (a Slack ts) keeps only newer ones.
  """
  @spec slack(String.t(), keyword()) :: {:ok, [item()]} | {:error, String.t()}
  def slack(channel, opts \\ []) do
    case slack_since(channel, opts[:since]) do
      {:ok, items, _parents} -> {:ok, items}
      {:error, {:rate_limited, why}} -> {:error, why}
      {:error, _why} = error -> error
    end
  end

  @doc """
  The messages of a Slack channel newer than `mark` (a Slack ts, or nil for
  the newest `#{@slack_cap}`), oldest first, and the thread parents the
  read saw, `%{ts:, replies:}` for each message with replies.

  With a mark, mcpd reads back only as many days as the mark is old (its
  `oldest`), and paging stops at the first page that reaches the mark, so a
  quiet channel costs one call. A parent at or before the mark still counts
  when its page came back, so a thread that started earlier and got replies
  since is found. Slack refusing for its rate limit answers
  `{:error, {:rate_limited, why}}`.
  """
  @spec slack_since(String.t(), String.t() | nil, DateTime.t()) ::
          {:ok, [item()], [%{ts: String.t(), replies: pos_integer()}]}
          | {:error, String.t() | {:rate_limited, String.t()}}
  def slack_since(channel, mark, now \\ DateTime.utc_now()) do
    mark = past(mark, now)

    with {:ok, messages} <- slack_pages(channel, history_args(mark, now), mark, nil, []) do
      messages = Enum.uniq_by(messages, & &1.ts)

      items =
        messages
        |> Enum.reject(&(mark && ts_number(&1.ts) <= ts_number(mark)))
        |> Enum.reject(&reply?/1)
        |> Enum.sort_by(&ts_number(&1.ts))
        |> Enum.map(&slack_item(channel, &1))

      parents =
        for %{replies: n, ts: ts} = m <- messages, n > 0, not reply?(m), do: %{ts: ts, replies: n}

      {:ok, items, parents}
    end
  end

  # No message is from later than now, so a mark that is would leave out every new one for good.
  defp past(nil, _now), do: nil

  defp past(mark, now),
    do: if(ts_number(mark) <= DateTime.to_unix(now) + @clock_s, do: mark)

  # mcpd's history takes `oldest` as a window of whole days back from now.
  defp history_args(nil, _now), do: %{"limit" => @slack_page}

  defp history_args(mark, now) do
    case ts_time(mark) do
      %DateTime{} = at ->
        days = max(div(DateTime.diff(now, at, :second), 86_400) + 1, 1)
        %{"limit" => "#{days}d"}

      nil ->
        %{"limit" => @slack_page}
    end
  end

  # Newest first, so the page that reaches the mark is the last one read.
  defp slack_pages(channel, args, mark, cursor, acc) do
    args =
      args
      |> Map.put("channel_id", channel)
      |> then(&if(cursor, do: Map.put(&1, "cursor", cursor), else: &1))

    with {:ok, page, next} <- slack_page("slack_conversations_history", args) do
      acc = acc ++ page
      reached? = mark != nil and Enum.any?(page, &(ts_number(&1.ts) <= ts_number(mark)))

      if next && not reached? && length(acc) < @slack_cap,
        do: slack_pages(channel, args, mark, next, acc),
        else: {:ok, Enum.take(acc, @slack_cap)}
    end
  end

  @doc """
  The replies of the Slack thread `thread_ts` in `channel` newer than
  `mark` (a Slack ts, or nil for all), oldest first, each located by its
  channel, ts and thread, and how many replies the thread has in all. The
  parent is not one of them.
  """
  @spec slack_replies(String.t(), String.t(), String.t() | nil) ::
          {:ok, [item()], non_neg_integer()}
          | {:error, String.t() | {:rate_limited, String.t()}}
  def slack_replies(channel, thread_ts, mark) do
    mark = past(mark, DateTime.utc_now())

    with {:ok, messages} <- reply_pages(channel, thread_ts, nil, []) do
      replies = messages |> Enum.uniq_by(& &1.ts) |> Enum.reject(&(&1.ts == thread_ts))

      items =
        replies
        |> Enum.reject(&(mark && ts_number(&1.ts) <= ts_number(mark)))
        |> Enum.sort_by(&ts_number(&1.ts))
        |> Enum.map(fn m ->
          item = slack_item(channel, m)
          %{item | locator: Map.put(item.locator, "thread_ts", thread_ts)}
        end)

      {:ok, items, length(replies)}
    end
  end

  defp reply_pages(channel, thread_ts, cursor, acc) do
    args =
      %{"channel_id" => channel, "thread_ts" => thread_ts, "limit" => @slack_page}
      |> then(&if(cursor, do: Map.put(&1, "cursor", cursor), else: &1))

    with {:ok, page, next} <- slack_page("slack_conversations_replies", args) do
      acc = acc ++ page

      if next && length(acc) < @slack_cap,
        do: reply_pages(channel, thread_ts, next, acc),
        else: {:ok, Enum.take(acc, @slack_cap)}
    end
  end

  # One page in full, and the cursor of the next. A message can hold a line that looks like the
  # header of another one. mcpd says first how many messages there are, and when more show, its
  # short rows, one line for each, say which ones are real.
  defp slack_page(tool, args) do
    with {:ok, text} <- tool |> call(Map.put(args, "full", true)) |> rate_limited(),
         messages = slack_messages(text),
         {:ok, messages} <- real(messages, count(text), text, {tool, args}) do
      {:ok, messages, next_cursor(text)}
    end
  end

  defp real(messages, count, text, {tool, args})
       when is_integer(count) and length(messages) > count do
    with {:ok, short} <- tool |> call(args) |> rate_limited() do
      rows = slack_messages(short)
      known = MapSet.new(rows, & &1.ts)
      found = text |> blocks(&(&1 in known)) |> Enum.group_by(& &1.ts)

      if length(rows) == count and Enum.all?(rows, &is_map_key(found, &1.ts)),
        do: {:ok, Enum.map(rows, &whole(&1, found[&1.ts]))},
        else: {:error, "The channel changed while Ontic read it. The next look reads it again."}
    end
  end

  defp real(messages, _count, _text, _call), do: {:ok, messages}

  # A header that is there twice leaves open which text is whose, so the short row counts.
  defp whole(_row, [message]), do: message
  defp whole(row, _several), do: row

  defp count(text) do
    case Regex.run(~r/\A[^\n]*\bcount=(\d+)/, text) do
      [_, count] -> String.to_integer(count)
      nil -> nil
    end
  end

  defp slack_item(channel, m) do
    %{
      id: m.ts,
      at: ts_time(m.ts),
      locator: %{"channel" => channel, "ts" => m.ts},
      author: m.user,
      text: "@#{m.user}: #{m.text}"
    }
  end

  defp reply?(%{thread_ts: thread_ts, ts: ts}), do: is_binary(thread_ts) and thread_ts != ts
  defp reply?(_message), do: false

  @search_page 20

  # A search row's permalink names its channel's id, and its thread's ts
  # when the message is a reply.
  @permalink ~r{^https://[^/\s]+/archives/([CDG][A-Z0-9]+)/p\d+(?:\?(?:\S*&)?thread_ts=(\d+\.\d+))?}

  # How mcpd cuts a row's text: its first 159 characters and an ellipsis.
  @search_text 160

  @type match :: %{
          ts: String.t(),
          thread_ts: String.t() | nil,
          user: String.t(),
          text: String.t(),
          cut: boolean(),
          link: String.t()
        }

  @doc """
  Slack's own search for `query` in the conversation with the id `channel`:
  the first #{@search_page} matches in Slack's order, and how many there are
  in all. Options `:before` and `:after` are ISO dates.

  The filter is written `<#ID>`. Slack answers a bare id with no results
  and no error. The filter only narrows the search: a row counts only when
  the channel id in its permalink is `channel`, whatever the query holds.
  When Slack returned messages and none of them count, the search fails
  rather than read as no match. Slack also answers no results and no error
  for an id it does not know, so a search with none reads the channel's
  newest message, and an error there fails the search. A rate limit answers
  `{:error, {:rate_limited, why}}`.
  """
  @spec slack_search(String.t(), String.t(), keyword()) ::
          {:ok, [match()], non_neg_integer()}
          | {:error, String.t() | {:rate_limited, String.t()}}
  def slack_search(channel, query, opts \\ []) do
    args =
      %{
        "search_query" => query,
        "filter_in_channel" => "<##{channel}>",
        "filter_date_before" => opts[:before],
        "filter_date_after" => opts[:after],
        "limit" => @search_page
      }
      |> Map.reject(fn {_key, value} -> is_nil(value) end)

    with {:ok, text} <- "slack_search_messages" |> call(args) |> rate_limited(),
         {:ok, total, returned} <- search_counts(text),
         :ok <- if(returned == 0, do: readable(channel), else: :ok) do
      case search_rows(text, channel) do
        [] when returned > 0 ->
          {:error, "Slack's search returned messages, but none that name this channel."}

        rows ->
          {:ok, rows, max(total - (returned - length(rows)), length(rows))}
      end
    end
  end

  defp readable(channel) do
    args = %{"channel_id" => channel, "limit" => 1}

    with {:ok, _text} <- "slack_conversations_history" |> call(args) |> rate_limited(), do: :ok
  end

  defp search_counts(text) do
    case Regex.run(~r/^search\.messages .*total=(\d+) returned=(\d+)/, text) do
      [_, total, returned] -> {:ok, String.to_integer(total), String.to_integer(returned)}
      nil -> {:error, "Ontic could not read the answer from Slack's search."}
    end
  end

  # One row per match: ts, #channel, @user, text and permalink.
  defp search_rows(text, channel) do
    for line <- String.split(text, "\n"),
        [ts, _name, user, text, link] <- [String.split(line, "\t")],
        [_, ^channel | thread] <- [Regex.run(@permalink, link)] do
      %{
        ts: ts,
        thread_ts: List.first(thread),
        user: String.trim_leading(user, "@"),
        text: text,
        cut: String.length(text) == @search_text and String.ends_with?(text, "…"),
        link: link
      }
    end
  end

  @rate_limited ~r/rate_limited|ratelimited|\b429\b/i

  # mcpd retries a 429 once after Slack's Retry-After; a second one comes
  # back as an error, and the caller waits longer before its next read.
  defp rate_limited({:error, text}) when is_binary(text) do
    if Regex.match?(@rate_limited, text),
      do:
        {:error, {:rate_limited, "Slack asked Ontic to slow down. The next look waits longer."}},
      else: {:error, text}
  end

  defp rate_limited(result), do: result

  @typedoc """
  A read of one item. `{:not_found, text}` is a definite not-found from the
  origin (Slack's channel_not_found, message_not_found or
  thread_not_found, Jira's missing issue); any other failure is a string.
  """
  @type one :: {:ok, String.t()} | {:error, String.t() | {:not_found, String.t()}}

  @doc "A Slack thread's messages, or one message when no thread is given."
  @spec slack_thread(String.t(), String.t()) :: one()
  def slack_thread(channel, thread_ts),
    do:
      "slack_conversations_replies"
      |> call(%{"channel_id" => channel, "thread_ts" => thread_ts, "full" => true})
      |> definite()

  @doc "One Slack message in full."
  @spec slack_message(String.t(), String.t(), String.t() | nil) :: one()
  def slack_message(channel, ts, thread_ts \\ nil) do
    args = %{"channel_id" => channel, "ts" => ts}

    "slack_message_get"
    |> call(if(thread_ts, do: Map.put(args, "thread_ts", thread_ts), else: args))
    |> definite()
  end

  @not_found ~r/channel_not_found|message_not_found|thread_not_found|issue does not exist|\b404\b[^\n]*not found/i

  @doc """
  A failed read as a definite not-found when the origin said the item is
  not there; any other failure as it came.
  """
  @spec definite({:ok, String.t()} | {:error, String.t()}) :: one()
  def definite({:error, text}) when is_binary(text) do
    if Regex.match?(@not_found, text), do: {:error, {:not_found, text}}, else: {:error, text}
  end

  def definite(result), do: result

  @doc """
  Messages in mcpd's Slack layout: full blocks, or compact rows. A message
  with replies carries their count (`replies:`, from the "↗N replies"
  mark) and a reply its thread's ts (`thread_ts:`, from "↳ts").
  """
  @spec slack_messages(String.t()) :: [%{ts: String.t(), user: String.t(), text: String.t()}]
  def slack_messages(text) do
    lines = String.split(text, "\n")

    if Enum.any?(lines, &String.starts_with?(&1, "─── @")) do
      blocks(text, fn _ts -> true end)
    else
      for line <- lines,
          [ts, user | rest] <- [String.split(line, "\t")],
          Regex.match?(~r/^\d+\.\d+$/, ts) do
        Map.merge(
          %{ts: ts, user: String.trim_leading(user, "@"), text: List.last(rest) || ""},
          thread_mark(Enum.at(rest, 1) || "")
        )
      end
    end
  end

  # The full blocks. A header counts when `real?` says so of its ts, else it is text.
  defp blocks(text, real?) do
    text
    |> String.split("\n")
    |> Enum.reduce([], fn line, acc ->
      with [_, user, ts] <- Regex.run(~r/^─── @(.*?)\s+ts=(\d+\.\d+)/u, line),
           true <- real?.(ts) do
        [Map.merge(%{ts: ts, user: user, body: []}, thread_mark(line)) | acc]
      else
        _text -> body_line(acc, line)
      end
    end)
    |> Enum.reverse()
    |> Enum.map(&close/1)
  end

  defp thread_mark(text) do
    cond do
      match = Regex.run(~r/↳(\d+\.\d+)/u, text) -> %{thread_ts: Enum.at(match, 1)}
      match = Regex.run(~r/↗(\d+)/u, text) -> %{replies: String.to_integer(Enum.at(match, 1))}
      true -> %{}
    end
  end

  defp body_line([open | rest], line), do: [%{open | body: [line | open.body]} | rest]
  defp body_line([], _line), do: []

  defp close(%{body: body} = message),
    do:
      message
      |> Map.delete(:body)
      |> Map.put(:text, body |> Enum.reverse() |> Enum.join("\n") |> String.trim())

  # In the second line, before the first message.
  defp next_cursor(text) do
    case Regex.run(~r/\A[^\n]*\nnext_cursor=(\S+)(?:\n|\z)/, text) do
      [_, cursor] -> cursor
      nil -> nil
    end
  end

  @doc """
  The issues a Jira filter (JQL) finds, each read in full, oldest update
  first. Option `:since` (a `DateTime`) keeps only issues updated after
  that time. The search reads the filter's first 100 issues in the
  filter's own order, so a filter that ends `ORDER BY updated DESC` keeps
  a refresh on the newest ones.
  """
  @spec jira(String.t(), keyword()) :: {:ok, [item()]} | {:error, String.t()}
  def jira(jql, opts \\ []) do
    with_jira_session(fn call -> jira_items(jql, opts[:since], call) end)
  end

  defp with_jira_session(run) do
    case Ontic.Env.get(Mcpd.Client, [])[:impl] || Mcpd.HTTP do
      Mcpd.HTTP ->
        opts = [profile: Mcpd.Client.work_profile()]
        Mcpd.HTTP.with_session("jira", "jira_search", opts, run)

      _impl ->
        run.(&Mcpd.Client.call/2)
    end
  end

  defp jira_items(jql, since, call) do
    with {:ok, text} <- read_text("jira_search", %{"jql" => jql, "limit" => 100}, call) do
      text
      |> jira_lines()
      |> Enum.reject(&(since && &1.at && DateTime.compare(&1.at, since) != :gt))
      |> Enum.reduce_while({:ok, []}, fn issue, {:ok, acc} ->
        case read_text("jira_get_issue", %{"issue_key" => issue.key}, call) do
          {:ok, body} ->
            item = %{id: issue.key, at: issue.at, locator: %{"key" => issue.key}, text: body}
            {:cont, {:ok, [put_author(item, jira_reporter(body)) | acc]}}

          error ->
            {:halt, error}
        end
      end)
      |> case do
        {:ok, items} -> {:ok, Enum.sort_by(items, &sort_at(&1.at))}
        error -> error
      end
    end
  end

  # mcpd names an issue's reporter by display name only.
  defp jira_reporter(body) do
    case Regex.run(~r/^Reporter: (.+)$/m, body) do
      [_, name] when name not in ["Unassigned", ""] -> String.trim(name)
      _ -> nil
    end
  end

  defp put_author(item, nil), do: item
  defp put_author(item, author), do: Map.put(item, :author, author)

  @doc "One Jira issue in full."
  @spec jira_issue(String.t()) :: one()
  def jira_issue(key), do: "jira_get_issue" |> call(%{"issue_key" => key}) |> definite()

  @doc "The issues of jira_search's text: key and update time."
  @spec jira_lines(String.t()) :: [%{key: String.t(), at: DateTime.t() | nil}]
  def jira_lines(text) do
    for line <- String.split(text, "\n"),
        [_, key] <- [Regex.run(~r/^([A-Z][A-Z0-9]*-\d+) /, line)],
        do: %{key: key, at: jira_time(line)}
  end

  defp jira_time(line) do
    with [_, stamp] <- Regex.run(~r/updated ([0-9T:.\-+Z]+)\)\s*$/, line),
         stamp = Regex.replace(~r/([+-]\d\d)(\d\d)$/, stamp, "\\1:\\2"),
         {:ok, at, _offset} <- DateTime.from_iso8601(stamp) do
      Records.usec(at)
    else
      _ -> nil
    end
  end

  @doc """
  The tickets of a bw board, oldest update first. Option `:since` (a
  `DateTime`) keeps only tickets updated after that time; a ticket with no
  time is read only when there is no `:since`, so a refresh never reads it
  again.
  """
  @spec bw(String.t(), keyword()) :: {:ok, [item()]} | {:error, String.t()}
  def bw(board, opts \\ []) do
    with {:ok, tickets} <-
           Bw.list({:system, :backfill}, board, %{all: true, links: false, scope: opts[:scope]}),
         {:ok, current} <- Bw.Identity.identify(board) do
      identity = Bw.Identity.ensure!(current)
      since = opts[:since]

      items =
        for %{"id" => id} = t <- tickets,
            at <- [iso(t["updated_at"] || t["created"])],
            is_nil(since) or (at != nil and DateTime.compare(at, since) == :gt) do
          text =
            Enum.join(
              Enum.reject(
                ["#{t["title"]} (#{t["status"]})", t["description"] | comments(t["comments"])],
                &(&1 in [nil, ""])
              ),
              "\n"
            )

          %{id: id, at: at, locator: Bw.Identity.locator(identity, board, id), text: text}
        end

      {:ok, Enum.sort_by(items, &sort_at(&1.at))}
    else
      {:error, {:unlisted_board, board}} ->
        name = Ontic.Identity.display_name()

        next =
          if Bw.add_board_item(board),
            do: "#{name} adds it with Add this board on home; then read it again.",
            else: "#{name} skipped adding it."

        {:error, "#{board} is not on the board list. #{next}"}

      {:error, why} when is_binary(why) ->
        {:error, why}

      {:error, why} ->
        {:error, Ontic.Reason.words(why, "Reading a source")}
    end
  end

  defp comments(list) when is_list(list), do: for(%{"text" => text} <- list, do: text)
  defp comments(_list), do: []

  @doc """
  The text files (.md, .txt, .vtt) at or under `path`, oldest change
  first, each cut to #{@file_cap} characters, at most #{@files_cap}.
  Option `:since` (a `DateTime`) keeps only files changed after that
  time, before the cap, so a refresh of a large folder still finds its
  newest files. A location that is missing or cannot be
  read, a location that is one file whose read fails, or a read that
  stalls, fails the whole location with the path and why, so a refused
  folder or file never reads as an empty one. A file or folder below a
  folder location that cannot be read is left out.
  """
  @spec artifacts(String.t(), keyword()) :: {:ok, [item()]} | {:error, String.t()}
  def artifacts(path, opts \\ []) do
    with {:ok, files} <- Disk.files(path),
         [_ | _] = found <- Enum.filter(files, fn {file, _stat} -> artifact?(file) end) do
      found
      |> Enum.filter(fn {_file, stat} -> changed_since?(stat, opts[:since]) end)
      |> Enum.sort_by(fn {file, _stat} -> file end)
      |> Enum.take(@files_cap)
      |> Enum.reduce_while({:ok, []}, &read_artifact(&1, &2, path))
      |> case do
        {:ok, items} -> {:ok, Enum.sort_by(items, &sort_at(&1.at))}
        error -> error
      end
    else
      {:error, why} -> unreadable(path, why)
      [] -> {:error, "No .md, .txt or .vtt file at #{path}."}
    end
  end

  defp changed_since?(_stat, nil), do: true

  defp changed_since?(%File.Stat{mtime: mtime}, since),
    do: DateTime.compare(Records.usec(DateTime.from_unix!(mtime)), since) == :gt

  defp read_artifact({file, %File.Stat{mtime: mtime}}, {:ok, items}, root) do
    at = Records.usec(DateTime.from_unix!(mtime))

    case Disk.read(file) do
      {:ok, text} ->
        item = %{
          id: file,
          at: at,
          locator: %{"path" => file},
          text: String.slice(text, 0, @file_cap)
        }

        {:cont, {:ok, [item | items]}}

      {:error, {:stalled, _ms} = why} ->
        {:halt, unreadable(file, why)}

      {:error, :unavailable} ->
        {:halt, unreadable(file, :unavailable)}

      {:error, why} when file == root ->
        {:halt, unreadable(file, why)}

      {:error, _posix} ->
        {:cont, {:ok, items}}
    end
  end

  defp unreadable(path, why), do: {:error, "Could not read #{path}: #{Disk.format_error(why)}."}

  @doc "Whether `path` names a file type an artifact location is read for: .md, .txt or .vtt."
  @spec artifact?(Path.t()) :: boolean()
  def artifact?(path), do: Path.extname(path) in @artifact_exts

  @doc "Calls an mcpd read tool and answers its result text."
  @spec call(String.t(), map()) :: {:ok, String.t()} | {:error, String.t()}
  def call(tool, args), do: read_text(tool, args, &Mcpd.Client.call/2)

  defp read_text(tool, args, call) do
    case call.(tool, args) do
      {:ok, %{"isError" => true} = result} -> {:error, "mcpd's #{tool} failed: " <> text(result)}
      {:ok, result} -> {:ok, text(result)}
      {:error, why} -> {:error, why}
    end
  end

  defp text(%{"content" => content}) when is_list(content) do
    Enum.map_join(content, "\n", fn
      %{"type" => "text", "text" => text} -> text
      _ -> ""
    end)
  end

  defp text(_result), do: ""

  @doc "A Slack ts as a number, for ordering."
  @spec ts_number(String.t()) :: float()
  def ts_number(ts) do
    case Float.parse(to_string(ts)) do
      {n, _} -> n
      :error -> 0.0
    end
  end

  @doc "A Slack ts as a time, or nil when it is not one."
  @spec ts_time(String.t()) :: DateTime.t() | nil
  def ts_time(ts) do
    case String.split(ts, ".") do
      [secs, frac] ->
        micro = frac |> String.pad_trailing(6, "0") |> String.slice(0, 6) |> String.to_integer()
        secs |> String.to_integer() |> DateTime.from_unix!() |> Map.put(:microsecond, {micro, 6})

      [secs] ->
        secs |> String.to_integer() |> DateTime.from_unix!()
    end
  rescue
    _ -> nil
  end

  defp iso(at), do: Records.parse_time(at)

  defp sort_at(nil), do: 0
  defp sort_at(at), do: DateTime.to_unix(at, :microsecond)
end
