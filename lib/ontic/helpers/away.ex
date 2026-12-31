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
    timestamps()
  end

  @type t :: %__MODULE__{}

  @doc "The id of the message that brings the answer to the call `id`."
  @spec message_id(String.t()) :: String.t()
  def message_id(id), do: "msg-helper-" <> id

  @doc "Asks a helper on the machine `instance` for the calling session."
  @spec ask(Context.t(), String.t(), map()) :: {:ok, map()} | {:error, String.t()}
  def ask(ctx, instance, args) do
    with :ok <- once_removed(ctx.session),
         :ok <- answers(instance) do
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

  defp path(instance, id), do: "/instances/#{instance}/sessions/#{id}"

  @doc "The answer to a call came with the message `id` of the machine `instance`."
  @spec heard(String.t(), String.t()) :: :ok
  def heard(instance, "msg-helper-" <> id) do
    with {:ok, id} <- Ontic.UUID.cast_text(id) do
      now = DateTime.utc_now()

      Repo.update_all(
        from(r in __MODULE__, where: r.id == ^id and r.instance == ^instance),
        set: [status: :over, ended_at: now, updated_at: now]
      )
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

    Enum.each(rows, &tell/1)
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
