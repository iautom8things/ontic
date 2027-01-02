defmodule Ontic.Domains.Crossing do
  @moduledoc """
  A start that crosses between work and personal (ontic.domains.req.crossing_caution).

  An agent that starts another in the other domain is not refused and opens no
  approval. The tool answers with a caution and starts nothing: ask the owner in the
  chat. After the owner wrote back, the agent calls the tool again with
  `owner_agreed`, and that yes counts for the whole thread, also after a
  restart.

  An agent cannot say the yes itself. It counts only when the owner sent the
  thread a message, or answered a question there, after the caution. A no does
  not count, nor does what came before it, and nor does a message that a program
  wrote with the owner's key. A helper's thread is the one at the top of its line.
  """
  use Ecto.Schema
  import Ecto.Query
  import Ontic.Repo.Dialect, only: [json_text: 2]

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
  A login that is off is refused. For a personal project a work login is a
  caution, and so is one that nobody marked (`Ontic.Domains.unsure?/3`).
  """
  @spec login(Session.t() | nil, map() | atom() | nil, Domains.profile()) :: String.t() | nil
  def login(session, project, profile) do
    own = session && {session.harness, session.profile}
    rule = Domains.agent_refusal(project, profile, own)

    cond do
      session == nil or Domains.refusal(profile) != nil ->
        rule

      rule == nil and not Domains.unsure?(project, profile, own) ->
        nil

      allowed?(session, :work) ->
        nil

      true ->
        caution(session, Domains.work_login(project, profile), crosses(project, profile, own))
    end
  end

  defp crosses(project, profile, own),
    do: if(Domains.unsure?(project, profile, own), do: "may cross", else: "crosses")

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

  @doc "Whether the owner's yes to cross counts in any thread."
  @spec any_agreed?() :: boolean()
  def any_agreed?, do: Repo.exists?(from c in __MODULE__, where: not is_nil(c.agreed_at))

  @doc """
  Takes the owner's yes back in every thread. The cautions go too: with one left, what the owner
  wrote before this would count as a new yes.
  """
  @spec take_back() :: :ok
  def take_back do
    _ = Repo.delete_all(__MODULE__)
    :ok
  end

  defp heard_owner?(session, since) do
    ids = [session.id | Ontic.Family.line(top(session))]

    messages =
      Repo.all(
        from r in Row,
          where: r.session_id in ^ids and r.by == :owner and r.inserted_at > ^since,
          where: is_nil(json_text(r.attachments, "starter"))
      )

    answers =
      Repo.all(
        from h in Hold,
          where: h.session_id in ^ids and h.kind in [:question, :decision_ask],
          where: h.status == :approved and h.updated_at > ^since
      )

    said =
      Enum.map(messages, &{&1.inserted_at, said(&1)}) ++
        Enum.map(answers, &{&1.updated_at, answered(&1)})

    said
    |> Enum.sort_by(&elem(&1, 0), {:desc, DateTime})
    |> Enum.take_while(fn {_at, words} -> words != :no and not Enum.any?(words, &no?/1) end)
    |> Enum.any?()
  end

  # A delivered message has no text left. The inbox keeps whether it said no.
  defp said(%Row{attachments: %{"said_no" => true}}), do: :no
  defp said(row), do: [Row.owner_text(row)]

  defp answered(%Hold{kind: :decision_ask, answer: answer}), do: [answer["choice"]]

  defp answered(%Hold{kind: :question, payload: payload}),
    do: payload |> Map.get("answers", %{}) |> Map.values() |> List.flatten()

  # "No problem" and "Don't ask, just do it" are none.
  @no ~r/^\W*(no(?!\s+(problem|worries|objection))|nope|nah|never|(don['’]?t|do not)(?!\s+(ask|worry|mind))|not (now|yet))\b/iu

  @doc "Whether the owner's `words` say no."
  @spec no?(term()) :: boolean()
  def no?(words) when is_binary(words), do: words =~ @no
  def no?(_none), do: false

  defp caution(session, what, crosses \\ "crosses") do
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

    "#{what}, so this #{crosses} between work and personal. Nothing started. #{ask} " <>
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
end
