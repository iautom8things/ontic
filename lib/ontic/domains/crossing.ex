defmodule Ontic.Domains.Crossing do
  @moduledoc """
  A start that crosses between work and personal (ontic.domains.req.crossing_caution).

  An agent that starts another in the other domain is not refused and opens no
  approval. The tool answers with a caution and starts nothing: ask the owner in the
  chat. After the owner wrote back, the agent calls the tool again with
  `owner_agreed`, and that yes counts for the whole thread, also after a
  restart.

  An agent cannot say the yes itself. It counts only when the owner sent the
  thread a message, or answered a question there, after the caution. A helper's
  thread is the one at the top of its line.
  """
  use Ecto.Schema
  import Ecto.Query

  alias Ontic.{Autonomy, Domains, Repo}
  alias Ontic.Holds.Hold
  alias Ontic.Runtime.Gate.Rows
  alias Ontic.Runtime.Inbox.Row
  alias Ontic.Sessions.Session

  @primary_key {:thread, :string, autogenerate: false}
  schema "domain_crossings" do
    field :asked_at, :utc_datetime_usec
    field :agreed_at, :utc_datetime_usec
  end

  @doc "The `owner_agreed` argument of each tool that starts an agent."
  @spec argument() :: %{String.t() => map()}
  def argument do
    %{
      "owner_agreed" => %{
        "type" => "boolean",
        "description" =>
          "Only after this tool answered that the start crosses between work and personal: true when #{Ontic.Identity.display_name()} said yes to that in the chat. It counts for the whole thread."
      }
    }
  end

  @doc """
  Whether `session` may start something in domain `into` now: `:ok` in its own
  domain and once the owner agreed, else `{:error, caution}`. `what` names what
  crosses, such as "Garden is a personal project", and `from` is the domain it
  leaves, by default the one the session reads.
  """
  @spec check(Session.t(), Domains.domain() | nil, String.t(), Domains.domain() | nil) ::
          :ok | {:error, String.t()}
  def check(%Session{} = session, into, what, from \\ nil) do
    if into in [nil, from || Domains.reads(session)] or allowed?(session, into),
      do: :ok,
      else: {:error, caution(session, what)}
  end

  @doc """
  Why `session` may not start an agent of `project` on login `profile` yet, or nil.
  A login that is off is refused, and a work login for a personal project is a
  caution.
  """
  @spec login(Session.t() | nil, map() | atom() | nil, Domains.profile()) :: String.t() | nil
  def login(session, project, profile) do
    own = session && {session.harness, session.profile}
    rule = Domains.agent_refusal(project, profile, own)

    cond do
      rule == nil or session == nil or Domains.refusal(profile) != nil -> rule
      allowed?(session, :work) -> nil
      true -> caution(session, Domains.work_login(project, profile))
    end
  end

  @doc "Whether the owner lets `session` start and reach agents in `into`."
  @spec allowed?(Session.t(), Domains.domain()) :: boolean()
  def allowed?(session, into) do
    Rows.cross_domain_allowed?(session.id, into) or autonomous?(session) or
      match?(%{agreed_at: %DateTime{}}, Repo.get(__MODULE__, thread(session)))
  end

  @doc "Whether the owner's settings let `session` cross on its own."
  @spec autonomous?(Session.t()) :: boolean()
  def autonomous?(session) do
    autonomy = Rows.autonomy(session.id) || Autonomy.for_session(session)
    autonomy["cross_domain"] == true
  end

  @doc "Keeps the owner's yes for `session`'s thread, when they wrote there after the caution."
  @spec agree(Session.t()) :: :ok
  def agree(session) do
    with %{asked_at: %DateTime{} = asked, agreed_at: nil} = row <-
           Repo.get(__MODULE__, thread(session)),
         true <- heard_owner?(session, asked) do
      row |> Ecto.Changeset.change(agreed_at: DateTime.utc_now()) |> Repo.update!()
    end

    :ok
  end

  @doc "Keeps the yes the owner gave on an approval that an older build asked for."
  @spec agreed!(Session.t()) :: :ok
  def agreed!(session) do
    now = DateTime.utc_now()

    Repo.insert!(%__MODULE__{thread: thread(session), asked_at: now, agreed_at: now},
      on_conflict: [set: [agreed_at: now]],
      conflict_target: :thread
    )

    :ok
  end

  defp heard_owner?(session, since) do
    ids = sessions(top(session), session)

    Repo.exists?(
      from r in Row, where: r.session_id in ^ids and r.by == :owner and r.inserted_at > ^since
    ) or
      Repo.exists?(
        from h in Hold,
          where: h.session_id in ^ids and h.kind in [:question, :decision_ask],
          where: h.status == :approved and h.updated_at > ^since
      )
  end

  defp caution(session, what) do
    now = DateTime.utc_now()

    # An answer to the first caution still counts when a second one follows it.
    Repo.insert!(%__MODULE__{thread: thread(session), asked_at: now},
      on_conflict: :nothing,
      conflict_target: :thread
    )

    owner = Ontic.Identity.display_name()

    ask =
      if session.kind == :helper,
        do: "Only #{owner} can say yes. End your turn and say in your answer that you need it.",
        else: "Ask #{owner} in this chat."

    "#{what}, so this crosses between work and personal. Nothing started. #{ask} " <>
      "After their yes, call it again with owner_agreed. That yes counts for the whole thread."
  end

  # The thread that shows a session: one key for all the sessions that carried it.
  defp thread(session) do
    case top(session) do
      %Session{thread_id: id} when is_binary(id) -> "thread:" <> id
      %Session{kind: :worker, ticket_ref: ref} when is_binary(ref) -> "worker:" <> ref
      %Session{kind: :chat, agent_id: id} -> "chat:" <> id
      %Session{id: id} -> "session:" <> id
    end
  end

  defp top(%Session{kind: :helper} = helper) do
    case Session.shown_in(helper) do
      nil -> helper
      id -> Repo.get(Session, id) || helper
    end
  end

  defp top(session), do: session

  defp sessions(top, session) do
    same =
      case top do
        %Session{thread_id: id} when is_binary(id) ->
          dynamic([s], s.thread_id == ^id)

        %Session{kind: :worker, ticket_ref: ref} when is_binary(ref) ->
          dynamic([s], s.ticket_ref == ^ref)

        %Session{kind: :chat, agent_id: id} ->
          dynamic([s], s.agent_id == ^id and s.kind == :chat and is_nil(s.thread_id))

        %Session{id: id} ->
          dynamic([s], s.id == ^id)
      end

    [session.id | Repo.all(from s in Session, where: ^same, select: s.id)]
  end
end
