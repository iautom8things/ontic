defmodule Ontic.Diagnose do
  @moduledoc """
  Ask Operator, the button on every failure state that sends the Operator
  (`Ontic.Operator`) to find the cause (ontic.web.shell.req.diagnose_thread).

  A failure is the map a page builds where it shows one:

    * `:what` - what failed, the component and where, in words ("The
      backfill start on Support triage's handover")
    * `:error` - the error text as the page shows it
    * `:at` - when it happened, or nil when the page does not know
    * `:records` - the ids of the records involved, as `[{label, id}]`
    * `:modules` - the modules to start reading from
    * `:page` - the path it showed on, which the Diagnose hook fills in
    * `:host` - the machine it happened on, when that is a peer and not
      this one (a peer Ontic cannot reach)
    * `:there` - the linked machine whose own Operator is asked, since the
      records are there. `to_json/1` and `from_json/1` carry the failure to it

  `brief/2` writes Ontic's first message to the agent from it: what failed,
  the error, when, the records, the recent activity before it (only the
  named sessions' when the records name a session or thread), the modules
  and where Ontic's repo and logs are. `message_id/1` names the failure,
  so the same failure always sends under the same message id, and
  `sent?/2` finds that id in the sessions the agent's thread carries on: a
  second tap on the same failure opens the same thread and sends
  nothing new. After End session, or any end the next session starts fresh
  after, the conversation is gone, so the next tap sends the brief again.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.Agents.Agent
  alias Ontic.Ledger.Change
  alias Ontic.Ops.LocalZone
  alias Ontic.Repo
  alias Ontic.Runtime.Inbox.Row
  alias Ontic.Sessions.Session

  @error_cap 1_500
  @activity_window 30 * 60
  @activity_cap 8

  # The ends after which the next chat session starts fresh, with no
  # conversation to resume (Ontic.Runtime's resume rule).
  @fresh_after ~w(ended_by_owner finished restarted harness_switched handed_off error)a

  # The checkout dev and test run from. A release compiles in bin/ontic-ship's
  # git archive extract, which has no history and is no bw board, so prod
  # names Ontic's main checkout in config/runtime.exs.
  @repo Path.expand("../..", __DIR__)

  @lead "Diagnose this failure in Ontic: find the cause with evidence, then give fix options with your lean."

  @type failure :: %{
          required(:what) => String.t(),
          required(:error) => String.t(),
          optional(:at) => DateTime.t() | nil,
          optional(:records) => [{String.t(), String.t()}],
          optional(:modules) => [String.t()],
          optional(:page) => String.t() | nil,
          optional(:host) => String.t() | nil,
          optional(:there) => String.t()
        }

  @doc """
  Ontic's repo, read only: `config :ontic, Ontic.Diagnose, repo:` (prod
  sets Ontic's main checkout), else the checkout this code was built from.
  """
  @spec repo() :: Path.t() | nil
  def repo,
    do: Ontic.Identity.diagnose_repo(Keyword.get(Ontic.Env.get(__MODULE__, []), :repo, @repo))

  @doc """
  A failure with its fields checked: the error cut to #{@error_cap}
  characters, records and modules as strings, `at` a DateTime or nil.
  """
  @spec failure(map()) :: failure()
  def failure(attrs) do
    attrs = Map.new(attrs)

    %{
      what: text(attrs[:what]) || "A failure",
      error: attrs[:error] |> text() |> cut(),
      at: if(match?(%DateTime{}, attrs[:at]), do: DateTime.truncate(attrs[:at], :second)),
      records: for({label, id} <- attrs[:records] || [], id != nil, do: {text(label), text(id)}),
      modules: for(m <- attrs[:modules] || [], do: text(m)),
      page: text(attrs[:page]),
      host: text(attrs[:host])
    }
    |> then(&if there = text(attrs[:there]), do: Map.put(&1, :there, there), else: &1)
  end

  @doc "The failure as the linked machine it happened on takes it."
  @spec to_json(map()) :: map()
  def to_json(failure) do
    f = failure(failure)

    %{
      "what" => f.what,
      "error" => f.error,
      "at" => f.at && DateTime.to_iso8601(f.at),
      "records" => for({label, id} <- f.records, do: [label, id]),
      "modules" => f.modules,
      "page" => f.page
    }
  end

  @doc "What `to_json/1` said, or nil for anything else."
  @spec from_json(term()) :: failure() | nil
  def from_json(%{"what" => "" <> _ = what} = json) do
    at =
      with "" <> _ = at <- json["at"], {:ok, at, _offset} <- DateTime.from_iso8601(at) do
        at
      else
        _none -> nil
      end

    failure(
      what: String.slice(what, 0, 300),
      error: json["error"],
      at: at,
      records: for([label, id] <- Enum.take(List.wrap(json["records"]), 10), do: {label, id}),
      modules: json["modules"] |> List.wrap() |> Enum.take(10),
      page: json["page"]
    )
  end

  def from_json(_other), do: nil

  @doc """
  The message id a failure sends under: the same what, error, records and
  time always give the same id.
  """
  @spec message_id(map()) :: String.t()
  def message_id(failure) do
    %{what: what, error: error, records: records, at: at, host: host} = failure(failure)

    key =
      case host do
        nil -> {what, error, records, at && DateTime.to_iso8601(at)}
        host -> {what, error, records, at && DateTime.to_iso8601(at), host}
      end
      |> :erlang.term_to_binary()

    "diagnose-" <>
      (:crypto.hash(:sha256, key) |> Base.encode16(case: :lower) |> binary_part(0, 16))
  end

  @doc """
  Whether the conversation `agent`'s own chat carries on took message
  `message_id`: its newest chat session, unless that ended so the next
  one starts fresh, and the sessions it resumed by id.
  """
  @spec sent?(Agent.t(), String.t()) :: boolean()
  def sent?(%Agent{id: agent_id}, message_id) do
    sessions =
      Repo.all(
        from s in Session,
          where: s.agent_id == ^agent_id and s.kind == :chat and is_nil(s.thread_id),
          order_by: [desc: s.inserted_at],
          select: map(s, [:id, :parent_session_id, :status, :end_reason])
      )

    case thread_ids(sessions) do
      [] ->
        false

      ids ->
        Repo.exists?(from r in Row, where: r.session_id in ^ids and r.message_id == ^message_id)
    end
  end

  defp thread_ids([]), do: []
  defp thread_ids([%{status: :ended, end_reason: reason} | _]) when reason in @fresh_after, do: []

  defp thread_ids([newest | _] = sessions) do
    by_id = Map.new(sessions, &{&1.id, &1})

    newest
    |> Stream.iterate(&(&1.parent_session_id && by_id[&1.parent_session_id]))
    |> Stream.take_while(&(&1 != nil))
    |> Enum.take(length(sessions))
    |> Enum.map(& &1.id)
  end

  @doc """
  The ledger's changes in the #{div(@activity_window, 60)} minutes up to
  `at` (now when nil), newest first, at most #{@activity_cap}: who and why.
  When `records` name a session or a thread, only the changes those
  sessions made count, so a failure in one thread never quotes what
  happened elsewhere. Records that name neither count every change.
  """
  @spec activity(DateTime.t() | nil, [{String.t(), String.t()}]) :: [
          %{at: DateTime.t(), who: String.t(), reason: String.t()}
        ]
  def activity(at, records \\ []) do
    to = at || DateTime.utc_now()
    from = DateTime.add(to, -@activity_window, :second)

    query =
      from c in Change,
        where: c.at >= ^from and c.at <= ^DateTime.add(to, 1, :second),
        order_by: [desc: c.at],
        limit: @activity_cap

    query =
      case sessions(records) do
        nil -> query
        ids -> from c in query, where: c.session_id in ^ids
      end

    query
    |> Repo.all()
    |> Enum.map(&%{at: &1.at, who: actor_label(&1), reason: &1.reason || "(no reason given)"})
  end

  defp actor_label(%Change{actor_kind: :owner}) do
    if Ontic.Instances.starter?(), do: Ontic.Identity.display_name(), else: "owner"
  end

  defp actor_label(change), do: Change.who(change)

  # The sessions a failure's records name: each session id, and every
  # session of each thread id. Only unscoped failures read the whole ledger.
  defp sessions(records) do
    ids = fn labels ->
      for {label, id} <- records, label in labels, {:ok, id} <- [Ontic.UUID.cast_text(id)], do: id
    end

    sessions = ids.(~w(session parent))
    threads = ids.(~w(thread))

    cond do
      not Enum.any?(records, &scoping?/1) ->
        nil

      threads == [] ->
        sessions

      true ->
        sessions ++ Repo.all(from s in Session, where: s.thread_id in ^threads, select: s.id)
    end
  end

  defp scoping?({label, _id}), do: label in ~w(session parent thread)

  @doc """
  Ontic's first message to the Operator for `failure`. `activity`
  defaults to `activity/1` at the failure's time.
  """
  @spec brief(map(), [map()] | nil) :: String.t()
  def brief(failure, activity \\ nil) do
    f = failure(failure)
    scoped? = Enum.any?(f.records, &scoping?/1)
    activity = activity || activity(f.at, f.records)

    lines =
      [
        @lead,
        "",
        "What failed: " <> f.what,
        f.page && "Page: " <> f.page,
        f.host && "Machine: " <> f.host <> ", a peer of this one",
        "Error: " <> (f.error || "the page showed no error text"),
        "When: " <> when_line(f.at),
        f.records != [] &&
          "Records: " <> Enum.map_join(f.records, ", ", fn {l, id} -> "#{l} #{id}" end),
        f.modules != [] && "Start from: " <> Enum.join(f.modules, ", "),
        repo() && "Repo: #{repo()}, read only#{running()}.",
        "Logs: logs.files and logs.read. Log lines carry local times."
      ] ++ ledger(activity, scoped?)

    lines |> Enum.reject(&(&1 in [nil, false])) |> Enum.join("\n")
  end

  @doc """
  What a thread shows of a brief while it is folded: what failed and the
  error, read back from the brief's text. Any other text gives nil.
  """
  @spec fold(String.t() | nil) :: %{what: String.t(), error: String.t()} | nil
  def fold(@lead <> "\n" <> rest) do
    case Regex.run(
           ~r/^What failed: ([^\n]*)\n(?:.*?\n)?Error: (.*?)\nWhen: /s,
           String.trim_leading(rest)
         ) do
      [_, what, error] -> %{what: what, error: error}
      nil -> nil
    end
  end

  def fold(_text), do: nil

  # A failure scoped to its sessions quotes no ledger section when they
  # changed nothing.
  defp ledger([], true), do: []
  defp ledger(activity, _scoped?), do: ["", "Ledger lines, quoted:" | activity_lines(activity)]

  defp activity_lines([]), do: ["> No change in the ledger in the half hour before it."]

  defp activity_lines(activity) do
    for a <- activity,
        line <- String.split("#{clock(a.at)} #{a.who}: #{a.reason}", ~r/\R/u),
        do: "> " <> line
  end

  defp when_line(nil),
    do: "the page does not say; Ask Operator was tapped at #{stamp(DateTime.utc_now())}"

  defp when_line(at), do: stamp(at)

  defp stamp(at),
    do: "#{local_time(at)} local (#{DateTime.to_iso8601(at)})"

  defp clock(at), do: at |> local() |> Calendar.strftime("%H:%M:%S")

  @doc ~s(A time as the logs carry it, on this machine's clock: "2026-12-11 14:02:05".)
  @spec local_time(DateTime.t()) :: String.t()
  def local_time(%DateTime{} = at), do: at |> local() |> Calendar.strftime("%Y-%m-%d %H:%M:%S")

  defp local(at) do
    case DateTime.shift_zone(at, LocalZone.name(), LocalZone) do
      {:ok, local} -> local
      {:error, _} -> at
    end
  end

  # The sha the release runs, from its share/release.json, when it runs one.
  defp running do
    with root when is_binary(root) <- System.get_env("RELEASE_ROOT"),
         {:ok, json} <- File.read(Path.join(root, "share/release.json")),
         {:ok, %{"sha" => sha}} when is_binary(sha) <- Jason.decode(json) do
      ", running release " <> sha
    else
      _ -> ""
    end
  end

  defp text(nil), do: nil
  defp text(value) when is_binary(value), do: value
  defp text(value) when is_atom(value), do: Atom.to_string(value)
  defp text(value), do: to_string(value)

  defp cut(nil), do: nil

  defp cut(text) do
    if String.length(text) > @error_cap, do: String.slice(text, 0, @error_cap) <> "…", else: text
  end
end
