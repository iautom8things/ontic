defmodule Ontic.Helpers.Away do
  @moduledoc """
  A helper that an agent here asked on a linked machine (ontic.helpers.elsewhere), the side that
  asks. `Ontic.Helpers.Guest` is the side that runs it.

  The row is written before the call leaves. Its id goes with the call, and the answer comes back
  as a message with an id made of it (`message_id/1`), so the two find each other also when the
  answer is here first. While the row is open, a helper that asked does not answer its own
  parent (`Ontic.Helpers.Open`).
  """
  use Ontic, :schema

  import Ecto.Query, only: [from: 2]

  alias Ontic.{Helpers, Instances, Repo, Runtime}
  alias Ontic.Agents.Agent
  alias Ontic.Fleet.AgentRpc
  alias Ontic.Helpers.Guest
  alias Ontic.Holds.Notify
  alias Ontic.Sessions.Session
  alias Ontic.Threads.Starter
  alias Ontic.Tools.Context
  alias Ontic.Tools.Status.Elsewhere

  @wait_hours 24

  schema "away_helpers" do
    field :instance, :string
    field :session_id, Ecto.UUID
    field :parent_session_id, Ecto.UUID
    field :domain, Ecto.Enum, values: [:work, :personal]
    # `unsure` is a call or a helper without an answer. Nobody waits for it.
    field :status, Ecto.Enum, values: [:running, :unsure, :over]
    field :label, :string
    field :title, :string
    field :harness, :string
    field :profile, :string
    field :ended_at, :utc_datetime_usec
    # A seat on a council of this machine, named as on `Ontic.Sessions.Session`. The answer
    # stays here until the council's one message.
    field :council_id, Ecto.UUID
    field :council_topic, :string
    field :council_role, :string
    field :council_position, :integer
    field :council_outcome, Ecto.Enum, values: [:running, :answered, :ended]
    field :council_answer_text, :string
    # Why a seat ended without an answer, in words.
    field :why, :string
    timestamps()
  end

  @type t :: %__MODULE__{}

  @doc "The id of the message that brings the answer to the call `id`."
  @spec message_id(String.t()) :: String.t()
  def message_id(id), do: "msg-helper-" <> id

  @doc "Asks a helper on the machine `instance` for the calling session."
  @spec ask(Context.t(), String.t(), map()) :: {:ok, map()} | {:error, String.t()}
  def ask(ctx, instance, args) do
    with :ok <- may(ctx.session, instance) do
      row =
        Repo.insert!(%__MODULE__{
          id: Ecto.UUID.generate(version: 7),
          instance: instance,
          parent_session_id: ctx.session.id,
          domain: if(Context.work?(ctx), do: :work, else: :personal),
          status: :running
        })

      ctx |> send_ask(row, args) |> kept(row)
    end
  end

  @doc "Whether `session` may ask a helper on `instance`, or why not. Nothing is sent."
  @spec may(Session.t(), String.t()) :: :ok | {:error, String.t()}
  def may(session, instance) do
    with :ok <- once_removed(session),
         :ok <- answers(instance),
         {:ok, _peer} <- AgentRpc.peer(instance),
         do: :ok
  end

  ## Seats of a council

  @doc "Writes the seat of `run` on `council` before its call leaves, so that the council waits for it."
  @spec sit!(Context.t(), map(), map()) :: t()
  def sit!(ctx, run, council) do
    Repo.insert!(%__MODULE__{
      id: Ecto.UUID.generate(version: 7),
      instance: run.instance,
      parent_session_id: ctx.session.id,
      domain: if(Context.work?(ctx), do: :work, else: :personal),
      status: :running,
      label: run.label,
      harness: Atom.to_string(run.harness),
      council_id: council.id,
      council_topic: council.topic,
      council_role: run.role,
      council_position: run.position,
      council_outcome: :running
    })
  end

  @doc "Asks the member of the seat `row`. A call without an answer ends the seat, since nobody can tell."
  @spec ask_member(Context.t(), t(), map(), String.t()) :: {:ok, map()} | {:error, String.t()}
  def ask_member(ctx, row, run, brief) do
    args = %{
      "topic" => row.council_topic,
      "brief" => brief,
      "harness" => Atom.to_string(run.harness),
      "model" => run.model,
      "effort" => run.effort,
      "profile" => run.profile
    }

    case send_ask(ctx, row, args) do
      {:ok, %{"session_id" => _} = answer} -> kept({:ok, answer}, row)
      {_unsure_or_refused, why} -> {:error, why}
    end
  end

  @doc "Drops the seats of council `id`, which never began."
  @spec forget(String.t()) :: :ok
  def forget(id) do
    Repo.delete_all(from r in __MODULE__, where: r.council_id == ^id)
    :ok
  end

  @doc "Keeps why the seat `id` ended without an answer."
  @spec ended!(String.t(), String.t()) :: :ok
  def ended!(id, why) do
    Repo.update_all(from(r in __MODULE__, where: r.id == ^id and is_nil(r.why)), set: [why: why])
    :ok
  end

  @doc "Its label with the machine it runs on."
  @spec name(t()) :: String.t()
  def name(row), do: "#{row.label || "Helper"} on #{row.instance}"

  # The page of the thread that asked draws its waits again.
  defp changed(row),
    do: Helpers.announce(Repo.get(Session, row.parent_session_id), {:away, row.id})

  @doc "The seats of council `id` on other machines."
  @spec seats(String.t()) :: [t()]
  def seats(id), do: Repo.all(from r in __MODULE__, where: r.council_id == ^id)

  @doc """
  Takes the message `message_id` as the answer of a seat that still waits: `text` is made only
  then. Nil for any other message, a late answer included, which goes the usual way.
  """
  @spec seated(String.t(), String.t(), (-> {:ok, String.t()} | {:error, term()})) ::
          {:ok, t()} | {:error, term()} | nil
  def seated(instance, "msg-helper-" <> id, text) do
    with {:ok, id} <- Ontic.UUID.cast_text(id),
         %__MODULE__{council_outcome: :running} = row <-
           Repo.get_by(__MODULE__, id: id, instance: instance) do
      with {:ok, text} <- text.() do
        :ok = Helpers.finish_council_member(row.council_id, row.id, outcome(text))
        {:ok, row}
      end
    else
      _none -> nil
    end
  end

  def seated(_instance, _message_id, _text), do: nil

  # The first line is Ontic's own there (Ontic.Helpers.finish/2).
  defp outcome(text) do
    case Regex.run(~r/\A[^\n]+ (?:answered:\n\n(.*)|ended without an answer: (.*?)\.?)\z/s, text) do
      [_all, answer] -> {:answered, answer}
      [_all, "", why] -> {:ended, why}
      nil -> {:answered, text}
    end
  end

  # An agent that was asked over a link asks no third machine, and none comes back here.
  defp once_removed(session) do
    if Guest.below?(session),
      do:
        {:error,
         "You were asked from another machine, so you cannot ask an agent on a further one. Ask one here, without instance."},
      else: :ok
  end

  # Its answer is a message from an agent there.
  defp answers(instance) do
    if Instances.may_write_here?(instance),
      do: :ok,
      else:
        {:error,
         "Agents on #{instance} may not write to agents here, so the answer could not come back, and nothing was started. #{Ontic.Identity.display_name()} can switch on \"Write to agents\" for #{instance} in Settings, Instances on #{Instances.name()}."}
  end

  defp send_ask(ctx, row, args) do
    args =
      args
      |> Map.take(~w(topic brief harness model effort profile))
      |> Map.merge(%{
        "project" => project(ctx.session),
        "run_free" => Helpers.permission(ctx.session) == :run_free
      })

    Elsewhere.post(row.instance, "/tools/helpers.ask", args, ctx, "helpers", row.id)
  end

  defp project(%{project_id: nil}), do: nil
  defp project(%{project_id: id}), do: Repo.get!(Ontic.Projects.Project, id).slug

  defp kept({:ok, %{"session_id" => id} = answer}, row) do
    # The answer of a quick helper can be here before this one.
    Repo.update_all(from(r in __MODULE__, where: r.id == ^row.id),
      set: [
        session_id: id,
        label: answer["helper"],
        title: answer["title"],
        harness: answer["harness"],
        profile: answer["profile"],
        updated_at: DateTime.utc_now()
      ]
    )

    changed(row)

    {:ok, Map.merge(answer, %{"instance" => row.instance, "thread" => path(row.instance, id)})}
  end

  defp kept({:unsure, why}, row) do
    Repo.update_all(from(r in __MODULE__, where: r.id == ^row.id and r.status == :running),
      set: [status: :unsure, updated_at: DateTime.utc_now()]
    )

    {:error, "#{why} If it was, its answer still comes to you."}
  end

  defp kept({:error, why}, row) do
    Repo.delete!(row)
    {:error, why}
  end

  @doc "Where the thread of the helper of `row` opens here, or nil before its machine named it."
  @spec thread(t()) :: String.t() | nil
  def thread(%__MODULE__{session_id: nil}), do: nil
  def thread(row), do: path(row.instance, row.session_id)

  @doc """
  Who here asked for each of the helper sessions `ids` on linked machines, by the machine and
  the session there: the name, "Ada on shed", and the session that asked.
  """
  @spec askers([String.t()]) :: %{{String.t(), String.t()} => {String.t(), String.t()}}
  def askers([]), do: %{}

  def askers(ids) do
    from(a in __MODULE__,
      join: s in Session,
      on: s.id == a.parent_session_id,
      left_join: g in Agent,
      on: g.id == s.agent_id,
      where: a.session_id in ^ids,
      select: {{a.instance, a.session_id}, {g.name, s.id}}
    )
    |> Repo.all()
    |> Map.new(fn {key, {name, id}} ->
      {key, {"#{name || "An agent"} on #{Instances.name()}", id}}
    end)
  end

  # Its live thread, as the pages of a linked machine have it (Ontic.Fleet.Remote.thread_path/2).
  defp path(instance, id), do: "/instances/#{instance}/chat/#{id}"

  @doc "The answer to a call came with the message `id` of the machine `instance`."
  @spec heard(String.t(), String.t()) :: :ok
  def heard(instance, "msg-helper-" <> id) do
    with {:ok, id} <- Ontic.UUID.cast_text(id) do
      now = DateTime.utc_now()

      {_count, rows} =
        Repo.update_all(
          from(r in __MODULE__, where: r.id == ^id and r.instance == ^instance, select: r),
          set: [status: :over, ended_at: now, updated_at: now]
        )

      Enum.each(rows, &changed/1)
    end

    :ok
  end

  def heard(_instance, _message_id), do: :ok

  @doc """
  Stops waiting for each helper that was asked over a day ago and tells who asked, once. A
  machine that is gone, or an answer that waited too long there, would hold up a helper here for
  good. An answer that still comes is delivered as any message.
  """
  @spec give_up(DateTime.t()) :: :ok
  def give_up(now \\ DateTime.utc_now()) do
    {_count, rows} =
      Repo.update_all(
        from(r in __MODULE__,
          where:
            r.status == :running and r.inserted_at <= ^DateTime.add(now, -@wait_hours, :hour),
          select: r
        ),
        set: [status: :unsure, updated_at: now]
      )

    Enum.each(rows, fn row ->
      tell(row)
      changed(row)
    end)
  end

  defp tell(%{council_outcome: :running} = row) do
    why = "no answer came from #{row.instance} within #{@wait_hours} hours"
    Helpers.finish_council_member(row.council_id, row.id, {:ended, why})
  end

  defp tell(row) do
    # A helper that only waits has no program, and a notice alone does not start it.
    with %Session{kind: :helper, status: status} = asker when status != :ended <-
           Repo.get(Session, row.parent_session_id),
         do: Runtime.wake_for_message(asker)

    Notify.deliver_or_enqueue(
      row.parent_session_id,
      given_up(row),
      "helpers.open",
      "helper-away-#{row.id}"
    )
  end

  # copy: agent
  defp given_up(row) do
    thread =
      if row.session_id, do: " Its thread is #{path(row.instance, row.session_id)}.", else: ""

    "No answer came from #{row.label || "the helper"} on #{row.instance} within #{@wait_hours} hours, so nothing waits for it any more." <>
      thread <> " If its answer still comes, you get it as a message."
  end

  @doc "The helpers on other machines that owe one of the sessions `ids` their answer."
  @spec open([String.t()]) :: [t()]
  def open(ids) do
    Repo.all(
      from r in __MODULE__,
        where: r.parent_session_id in ^ids and r.status == :running,
        order_by: [asc: r.inserted_at]
    )
  end

  @doc """
  Ends the helper `session_id` on another machine when the conversation of the calling session
  asked it, or nil when none like it is known.
  """
  @spec settle(Context.t(), String.t()) :: {:ok, map()} | {:error, String.t()} | nil
  def settle(ctx, session_id) do
    with {:ok, id} <- Ontic.UUID.cast_text(session_id),
         %__MODULE__{} = row <- Repo.get_by(__MODULE__, session_id: id),
         true <- theirs?(row, ctx.session) do
      Elsewhere.act(
        "helpers.settle",
        %{"instance" => row.instance, "session_id" => id, "request" => row.id},
        ctx,
        "helpers",
        fn -> {:error, "No helper of this session has that id."} end
      )
    else
      _none -> nil
    end
  end

  defp theirs?(%{parent_session_id: id}, %Session{id: id}), do: true

  # A helper has the key of the conversation that asked it, and ends only what it asked itself.
  defp theirs?(_row, %Session{kind: :helper}), do: false

  # A later session of the same conversation still names it.
  defp theirs?(row, session) do
    key = Starter.key(session.id)
    key != nil and key == Starter.key(row.parent_session_id)
  end
end
