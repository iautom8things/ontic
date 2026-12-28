defmodule OnticWeb.ThreadLive.TurnEnd do
  @moduledoc """
  The object a turn that ended early leaves in its thread
  (ontic.web.threads.req.turn_end_lines, req.retry_allowed_profiles): what happened,
  what the next message does, and whether Retry can run the turn again. The thread's own
  page builds it here, and a linked machine's page draws the same one from `json/1`.
  """
  import OnticWeb.Components.Marks, only: [harness_text: 1]

  alias Ontic.{Domains, Harness, HostCatalog, Stamp}
  alias Ontic.Sessions.Session
  alias OnticWeb.ThreadLive.Thread

  @here "on this machine"

  @doc """
  The object for `session`, which ended early on `thread`. `where` names the machine for a
  reader on another one, and `only` the one domain its link serves: a login of the other
  domain goes unnamed there.
  """
  @spec entry(Thread.t() | nil, Session.t(), map() | nil, String.t(), atom()) :: map()
  def entry(thread, session, failure, where \\ @here, only \\ nil) do
    harness = harness_text(session.harness)
    reason = session.end_reason
    at = Stamp.at(session.ended_at)

    # The words of the end: a profile that never had a login did not lose it.
    why =
      if reason == :login_expired and
           HostCatalog.signed_out?(HostCatalog.snapshot(), session.harness, session.profile),
         do: :signed_out,
         else: reason

    next =
      cond do
        Thread.resumable?(session) ->
          "Your next message resumes it on #{on(session, only)}."

        thread && thread.kind == :helper ->
          next_words(thread, session, nil)

        true ->
          "Your next message starts a new session and passes it what the turn was doing."
      end

    %{
      id: "ended-" <> session.id,
      type: :ended,
      session_id: session.id,
      reason: reason,
      at: session.ended_at,
      title: title(why, harness, at, where),
      detail: detail(why, unnamed(session, only), failure, where),
      next: next,
      retryable?:
        reason in [:crashed, :quota, :login_expired, :host_restarted] and thread != nil and
          thread.kind == :chat,
      retry: nil,
      pick: nil,
      # A worker's card above its thread offers Retry and Diagnose.
      diagnose: if(not match?(%{kind: :worker}, thread), do: failure(thread, session, failure))
    }
  end

  @doc "The object once `session` took the turn over: where it started again, with no Retry."
  @spec settled(map(), Session.t()) :: map()
  def settled(entry, session),
    do: %{entry | next: started(session), retryable?: false, retry: nil, pick: nil}

  @doc "What `json/1` said, once `session` took the turn over. `only` as in `entry/5`."
  @spec settled_json(map(), Session.t(), atom()) :: map()
  def settled_json(json, session, only \\ nil),
    do: Map.merge(json, %{"next" => started(session, only), "retryable" => false})

  defp started(session, only \\ nil) do
    where =
      if unnamed(session, only).profile,
        do: Thread.pair_label(session.harness, session.profile),
        else: harness_text(session.harness)

    "Started again on #{where} #{Stamp.at(DateTime.utc_now())}."
  end

  defp unnamed(session, only) do
    if Domains.shown?(only, {session.harness, session.profile}),
      do: session,
      else: %{session | profile: nil}
  end

  defp on(session, only) do
    [harness_text(session.harness), unnamed(session, only).profile]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(", ")
  end

  @doc "What another machine's page draws of the object, without what Diagnose sends."
  @spec json(map()) :: map()
  def json(entry),
    do: %{
      "id" => entry.id,
      "at" => entry.at,
      "session_id" => entry.session_id,
      "reason" => to_string(entry.reason),
      "title" => entry.title,
      "detail" => entry.detail,
      "next" => entry.next,
      "retryable" => entry.retryable?
    }

  @doc "What the next message does after an end: `chat`, or a helper's own words."
  @spec next_words(Thread.t() | nil, Session.t() | nil, String.t() | nil) :: String.t() | nil
  def next_words(%{kind: :helper} = thread, session, _chat) do
    cond do
      session && Thread.resumable?(session) -> "Your next message resumes it."
      thread.parent -> "Ask #{thread.parent.name} for anything more."
      true -> "It can't take another message."
    end
  end

  def next_words(_thread, _session, chat), do: chat

  # What the turn-end object's Diagnose sends.
  defp failure(thread, session, failure) do
    harness = harness_text(session.harness)
    at = Stamp.at(session.ended_at)
    whose = if thread, do: thread.name <> "'s", else: "A"

    %{
      what: "#{whose} turn on #{harness} that ended early",
      error:
        [title(session.end_reason, harness, at, @here), failure && failure[:detail]]
        |> Enum.reject(&is_nil/1)
        |> Enum.join(". "),
      at: session.ended_at,
      records: [
        {"session", session.id},
        {"thread", thread && thread.slug},
        {"harness session", session.harness_session_id},
        {"end reason", to_string(session.end_reason)}
      ],
      modules: [
        "Ontic.Runtime.Session",
        inspect(Harness.module(session.harness)),
        "Ontic.Runtime.Recovery"
      ]
    }
  end

  defp title(:crashed, harness, at, _where), do: "#{harness} exited mid-turn #{at}"

  defp title(:hung, harness, at, _where),
    do: "#{harness} stopped answering, so Ontic ended the session #{at}"

  defp title(:host_restarted, _harness, at, _where), do: "Ontic restarted mid-turn #{at}"
  defp title(:quota, harness, at, _where), do: "#{harness} hit its quota #{at}"
  defp title(:login_expired, harness, at, _where), do: "#{harness}'s login expired #{at}"

  defp title(:signed_out, harness, _at, where), do: "#{harness} is not signed in #{where}"

  defp detail(:signed_out, session, _failure, where),
    do:
      "#{if session.profile, do: "The #{session.profile}", else: "Its"} profile has no login #{if where == @here, do: "here", else: "there"}. Sign in to #{harness_text(session.harness)} #{where}, or run the turn on another profile below."

  defp detail(:quota, %{reset_at: %DateTime{} = reset}, _failure, _where),
    do: "The quota resets #{Stamp.at(reset)}."

  defp detail(:quota, _session, _failure, _where), do: "Ontic can't tell when the quota resets."

  defp detail(:crashed, session, %{detail: "Exit " <> code}, _where),
    do:
      "#{harness_text(session.harness)} exited with code #{code}#{session.profile && " on the #{session.profile} profile"}."

  defp detail(:login_expired, session, _failure, where),
    do:
      "Sign in to #{harness_text(session.harness)} again #{where}, or run the turn on another profile below."

  defp detail(:host_restarted, session, _failure, _where) do
    if why = Ontic.Runtime.Recovery.Report.why(session.id),
      do: "The agent could not go on by itself. #{why}",
      else: "The agent did not go on by itself."
  end

  defp detail(_reason, _session, _failure, _where), do: nil
end
