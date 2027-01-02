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

  import Ecto.Query, only: [from: 2, order_by: 3]

  alias Ontic.{Helpers, Instances, Messages, Repo, Runtime}
  alias Ontic.Agents.Agent
  alias Ontic.Fleet.AgentRpc
  alias Ontic.Helpers.Guest
  alias Ontic.Holds.Notify
  alias Ontic.Sessions.Session
  alias Ontic.Threads.Starter
  alias Ontic.Tools.Context
  alias Ontic.Tools.Status.Elsewhere

  # How long a machine may say nothing of a helper before nobody waits for it.
  @silent_hours 2
  # A call and its second try can take this long, so until then a row may have no helper there.
  @starts_minutes 10
  # A helper that was stopped here is ended there for as long as this machine tries.
  @stop_hours 24
  @per_question 50

  schema "away_helpers" do
    field :instance, :string
    field :session_id, Ecto.UUID
    field :parent_session_id, Ecto.UUID
    field :domain, Ecto.Enum, values: [:work, :personal]
    # `unsure` is a call or a helper without an answer. Nobody waits for it. `stopped` is one that
    # the owner stopped here, without `ended_at` until it is known to have ended there.
    field :status, Ecto.Enum, values: [:running, :unsure, :stopped, :over]
    field :label, :string
    field :title, :string
    field :harness, :string
    field :profile, :string
    field :ended_at, :utc_datetime_usec
    # `updated_at` of a running one is when its machine last said that it is there.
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
         :ok <- answers(instance),
         {:ok, row} <- Helpers.reserve(ctx.session, fn -> waits!(ctx, instance) end) do
      ctx |> send_ask(row, args) |> kept(row)
    end
  end

  defp waits!(ctx, instance) do
    row =
      Repo.insert!(%__MODULE__{
        id: Ecto.UUID.generate(version: 7),
        instance: instance,
        parent_session_id: ctx.session.id,
        domain: if(Context.work?(ctx), do: :work, else: :personal),
        status: :running
      })

    open_work(row)
    row
  end

  # The session that asked holds a work item meanwhile, as for a helper here, so it is not
  # closed for being idle.
  defp open_work(row),
    do:
      Runtime.work(
        row.parent_session_id,
        {:work_started, %{work_id: work_id(row), kind: :helper}}
      )

  defp close_work(row, status \\ :completed),
    do:
      Runtime.work(row.parent_session_id, {:work_done, %{work_id: work_id(row), status: status}})

  defp work_id(row), do: "away:" <> row.id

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
      |> Map.take(~w(topic brief harness model effort profile daybreak))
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
    named(row, answer)

    # An older Ontic there knows no Daybreak and says nothing of it.
    {:ok,
     %{"daybreak" => false}
     |> Map.merge(answer)
     |> Map.merge(%{"instance" => row.instance, "thread" => path(row.instance, id)})}
  end

  defp kept({:unsure, why}, row) do
    Repo.update_all(from(r in __MODULE__, where: r.id == ^row.id and r.status == :running),
      set: [status: :unsure, updated_at: DateTime.utc_now()]
    )

    close_work(row, :failed)

    {:error, "#{why} If it was, its answer still comes to you."}
  end

  defp kept({:error, why}, row) do
    Repo.delete!(row)
    close_work(row, :failed)
    {:error, why}
  end

  # Which helper it is, as its machine names it.
  defp named(row, answer) do
    Repo.update_all(from(r in __MODULE__, where: r.id == ^row.id),
      set: [
        session_id: answer["session_id"],
        label: answer["helper"],
        title: answer["title"],
        harness: answer["harness"],
        profile: answer["profile"],
        updated_at: DateTime.utc_now()
      ]
    )
  end

  defp path(instance, id), do: "/instances/#{instance}/sessions/#{id}"

  @doc "The answer to a call came with the message `id` of the machine `instance`."
  @spec heard(String.t(), String.t()) :: :ok
  def heard(instance, "msg-helper-" <> id) do
    with {:ok, id} <- Ontic.UUID.cast_text(id) do
      over(
        from r in __MODULE__,
          where: r.id == ^id and r.instance == ^instance and r.status != :stopped
      )
    end

    :ok
  end

  def heard(_instance, _message_id), do: :ok

  defp over(rows) do
    now = DateTime.utc_now()
    set = [status: :over, ended_at: now, updated_at: now]
    {count, rows} = Repo.update_all(from(r in rows, select: r), set: set)
    Enum.each(rows, &close_work/1)
    count
  end

  @doc """
  What becomes of the message `message_id` when it is the answer of a helper that needs more than
  the usual way: one of a helper that the owner stopped goes nowhere, and one whose conversation
  `refused` it goes on as the answer of a helper here does, to the next session of it. Nil for
  any other message.
  """
  @spec take(String.t(), String.t(), :new | :refused, String.t(), map()) :: {:ok, map()} | nil
  def take(instance, "msg-helper-" <> id, how, text, from) do
    with {:ok, id} <- Ontic.UUID.cast_text(id),
         %__MODULE__{} = row <- Repo.get_by(__MODULE__, id: id, instance: instance),
         :ok <- taken(row, how, text, from) do
      {:ok, %{session_id: row.parent_session_id, target_name: nil, delivery: "queued"}}
    else
      _none -> nil
    end
  end

  def take(_instance, _message_id, _how, _text, _from), do: nil

  defp taken(%{status: :stopped} = row, _how, _text, _from) do
    ended_there(row)
    :ok
  end

  defp taken(_row, :new, _text, _from), do: nil
  defp taken(%{status: :over}, :refused, _text, _from), do: :ok

  defp taken(row, :refused, text, from) do
    case Helpers.deliver_with_retry(row.parent_session_id, text, from) do
      # Shown to the owner, since nobody else could take it.
      {:error, :undeliverable} -> :ok
      {:error, _why} -> nil
      _delivered_or_queued -> :ok
    end
  end

  ## Looking after them

  @doc "Whether something here waits for a helper on another machine, or has one to end there."
  @spec any?(DateTime.t()) :: boolean()
  def any?(now \\ DateTime.utc_now()), do: Repo.exists?(watched(now))

  defp watched(now) do
    from r in __MODULE__,
      where:
        r.status == :running or
          (r.status == :stopped and is_nil(r.ended_at) and
             r.updated_at > ^DateTime.add(now, -@stop_hours, :hour))
  end

  @doc """
  Asks each machine how the helpers are that sessions here wait for (`Ontic.Helpers.Guest.how/2`).
  One that runs is waited for as long as it does. How one ended is taken from the answer when its
  message did not come. One that is not there any more, or whose machine said nothing for
  #{@silent_hours} hours, holds nobody up: who asked reads that once. One that the owner stopped
  here is ended there.
  """
  @spec look_after(DateTime.t()) :: :ok
  def look_after(now \\ DateTime.utc_now()) do
    watched(now)
    |> order_by([r], asc: r.inserted_at)
    |> Repo.all()
    |> Enum.group_by(&{&1.instance, &1.domain})
    |> Enum.each(fn {{instance, domain}, rows} ->
      rows
      |> Enum.chunk_every(@per_question)
      |> Enum.reduce_while(:ok, fn rows, :ok ->
        case how(instance, domain, rows) do
          {:ok, there} ->
            Enum.each(rows, &looked(&1, there[&1.id], now))
            {:cont, :ok}

          # The rest would only wait for the same machine.
          {:error, _why} ->
            {:halt, :ok}
        end
      end)
    end)

    give_up(now)
  end

  defp how(instance, domain, [row | _] = rows) do
    ids = Enum.map_join(rows, ",", & &1.id)

    with {:ok, %{"helpers" => there}} when is_list(there) <-
           call(instance, domain, row, :get, "/tools/helpers.asked", %{"requests" => ids}) do
      {:ok, for(%{"request" => id} = helper <- there, into: %{}, do: {id, helper})}
    else
      {:error, why} -> {:error, why}
      _not_that -> {:error, "#{instance} did not say how its helpers are."}
    end
  end

  # With the key of the domain it was asked in, and no other.
  defp call(instance, domain, row, method, path, params) do
    with {:ok, peer} <- AgentRpc.peer(instance),
         true <- domain in peer.allowed_domains || {:error, "The link does not serve #{domain}."} do
      AgentRpc.request(peer, domain, method, path, params, asker(row.parent_session_id))
    end
  end

  defp asker(session_id) do
    slug =
      Repo.one(
        from s in Session,
          join: a in Agent,
          on: a.id == s.agent_id,
          where: s.id == ^session_id,
          select: a.slug
      )

    %{agent: slug || "agent", session_id: session_id}
  end

  defp looked(%{status: :stopped} = row, %{"state" => "runs", "session_id" => id}, _now) do
    params = %{
      "args" => %{"session_id" => id, "request" => row.id},
      "request" => Ecto.UUID.generate()
    }

    with {:ok, _ended} <-
           call(row.instance, row.domain, row, :post, "/tools/helpers.settle", params),
         do: ended_there(row)
  end

  defp looked(%{status: :stopped} = row, _over_or_gone, _now), do: ended_there(row)

  defp looked(row, %{"state" => "runs"} = there, _now) do
    named(row, there)

    # After a restart the session that asked holds nothing for it. A turn that runs needs nothing.
    if match?(%{turn: nil}, Runtime.info(row.parent_session_id)), do: open_work(row)
  end

  defp looked(row, %{"state" => "over", "text" => text} = there, _now) when is_binary(text) do
    message = %{
      instance: row.instance,
      domain: row.domain,
      message_id: message_id(row.id),
      sender_session_id: there["session_id"],
      sender_name: there["helper"],
      to: row.parent_session_id,
      text: text
    }

    # The same message as the one that did not come, so none is read twice.
    with {:ok, _taken} <- Messages.receive_remote(message),
         do: heard(row.instance, message.message_id)
  end

  defp looked(row, _gone, now) do
    if row.session_id != nil or before?(row.inserted_at, now, @starts_minutes, :minute),
      do: let_go(row.id, &gone/1)
  end

  defp ended_there(row) do
    Repo.update_all(from(r in __MODULE__, where: r.id == ^row.id and is_nil(r.ended_at)),
      set: [ended_at: DateTime.utc_now()]
    )
  end

  defp give_up(now) do
    ids =
      Repo.all(
        from r in __MODULE__,
          where:
            r.status == :running and r.updated_at <= ^DateTime.add(now, -@silent_hours, :hour),
          select: r.id
      )

    Enum.each(ids, &let_go(&1, fn row -> silent(row) end))
  end

  defp before?(at, now, n, unit),
    do: DateTime.compare(at, DateTime.add(now, -n, unit)) != :gt

  # Once, whoever looks.
  defp let_go(id, words) do
    {_count, rows} =
      Repo.update_all(
        from(r in __MODULE__, where: r.id == ^id and r.status == :running, select: r),
        set: [status: :unsure]
      )

    for row <- rows do
      close_work(row, :failed)
      tell(row, words.(row))
    end
  end

  defp tell(row, text) do
    # A helper that only waits has no program, and a notice alone does not start it.
    with %Session{kind: :helper, status: status} = asker when status != :ended <-
           Repo.get(Session, row.parent_session_id),
         do: Runtime.wake_for_message(asker)

    Notify.deliver_or_enqueue(
      row.parent_session_id,
      text,
      "helpers.open",
      "helper-away-#{row.id}"
    )
  end

  # copy: agent
  defp silent(row) do
    thread =
      if row.session_id, do: " Its thread is #{path(row.instance, row.session_id)}.", else: ""

    "#{row.instance} said nothing of #{row.label || "the helper you asked there"} for #{@silent_hours} hours, so nothing waits for it any more." <>
      thread <> " If its answer still comes, you get it as a message."
  end

  defp gone(%{session_id: nil} = row),
    do:
      "The helper you asked on #{row.instance} was not started there, so no answer comes. Ask again if you still need it."

  defp gone(row),
    do:
      "#{row.label || "The helper you asked"} is not on #{row.instance} any more, so no answer comes."

  @doc """
  Stops the helper of the row `id` for the owner (`Ontic.Family.stop/2`): nothing here waits for
  it from now on, its answer goes nowhere, and it is ended on its machine.
  """
  @spec stop(String.t()) :: :ok
  def stop(id) do
    {_count, rows} =
      Repo.update_all(
        from(r in __MODULE__, where: r.id == ^id and r.status == :running, select: r),
        set: [status: :stopped, updated_at: DateTime.utc_now()]
      )

    for row <- rows do
      close_work(row, :cancelled)
      Ontic.Jobs.AwayHelpers.enqueue()
    end

    :ok
  end

  @doc "The helpers of session `id` on other machines that the owner stopped after `since`."
  @spec stopped(String.t(), DateTime.t()) :: [t()]
  def stopped(id, since) do
    Repo.all(
      from r in __MODULE__,
        where: r.parent_session_id == ^id and r.status == :stopped and r.updated_at > ^since,
        order_by: [asc: r.inserted_at]
    )
  end

  @doc "Its label with the machine it runs on."
  @spec name(t()) :: String.t()
  def name(row), do: "#{row.label || "a helper"} on #{row.instance}"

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
      args = %{"instance" => row.instance, "session_id" => id, "request" => row.id}
      none = fn -> {:error, "No helper of this session has that id."} end

      with {:ok, answer} <- Elsewhere.act("helpers.settle", args, ctx, "helpers", none) do
        # Its last word can still come, and nobody waits for it.
        over(from r in __MODULE__, where: r.id == ^row.id and r.status in [:running, :unsure])
        {:ok, answer}
      end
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
