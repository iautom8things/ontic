defmodule OnticWeb.ThreadLive.Act do
  @moduledoc """
  What the owner's taps do to a thread, on the machine that runs it
  (ontic.web.threads.req.thread_acts).

  Both thread pages ask for an act by name. `OnticWeb.ThreadLive` runs it here.
  `OnticWeb.ThreadLive.Remote` sends it over the link, where
  `OnticWeb.Peer.OperatorController` runs it with the same words. An act this machine
  does not know answers `:unknown`, which a newer machine reads as an older Ontic.
  """

  alias Ontic.{Domains, Runtime, Threads}
  alias Ontic.Runtime.Inbox
  alias Ontic.Threads.Thread, as: Record
  alias OnticWeb.AgentLive.Grid
  alias OnticWeb.Live.Shell
  alias OnticWeb.ThreadLive.Thread

  @record_acts ~w(rename suggest_name restore_name settle unsettle snooze wake archive unarchive)
  @not_queued "That message is no longer queued."

  @typedoc "The thread's record for an act that changes it, else what the act answers."
  @type answer :: {:ok, Record.t() | map()} | {:error, String.t()} | :unknown

  @doc """
  Runs act `name` on `thread`. `domains` holds what the asking machine may see, and
  `:all` is the owner on this one.
  """
  @spec run(Thread.t() | nil, String.t(), map(), [atom()] | :all) :: answer()
  def run(thread, name, params, domains \\ :all)

  def run(nil, _name, _params, _domains), do: {:error, "This thread is gone."}

  # Stop and send, on one waiting message or on the oldest.
  def run(thread, "send_now", params, _domains) do
    with id when is_binary(id) <- live(thread),
         mid when is_binary(mid) <- params["message_id"] || queued(id, &List.first/1) do
      broadcast(thread, :send_now)
      _ = Runtime.send_now(id, mid)
      {:ok, %{"outcome" => "sent"}}
    else
      _none -> {:error, @not_queued}
    end
  end

  # Takes the newest waiting message back into the field it came from.
  def run(thread, "take_back", _params, _domains) do
    with id when is_binary(id) <- live(thread),
         mid when is_binary(mid) <- queued(id, &List.last/1),
         {:ok, text} <- Thread.cancel_queued(thread, id, mid) do
      {:ok, %{"message_id" => mid, "text" => text}}
    else
      _none -> {:error, @not_queued}
    end
  end

  # Where a turn that ended early can run again, inside what the linked machine may see.
  def run(thread, "retry_list", _params, domains) do
    case ended_early(thread) do
      %{} = session ->
        %{allowed: allowed, refused: refused} = Thread.retry(thread, session)
        rows = &for row <- &1, offered?(thread, row.domain, domains), do: retry_json(row)

        {:ok, %{"allowed" => rows.(allowed), "refused" => rows.(refused)}}

      nil ->
        {:ok, %{"allowed" => [], "refused" => []}}
    end
  end

  def run(%Thread{kind: :chat} = thread, "retry", %{"pair" => pair}, domains)
      when is_binary(pair) do
    with [h, profile] <- String.split(pair, ":", parts: 2),
         harness when harness != nil <- Grid.harness(h),
         true <- offered?(thread, Domains.domain_of({harness, profile}), domains) do
      case Thread.retry_on(thread.agent, Thread.thread_id(thread), {harness, profile}) do
        {:ok, id} -> {:ok, %{"session_id" => id, "on" => Thread.pair_label(harness, profile)}}
        {:error, reason} -> {:error, Thread.start_refusal(thread, reason, Ontic.Instances.name())}
      end
    else
      _other -> {:error, "Pick a profile this machine offers."}
    end
  end

  def run(%Thread{record: %Record{id: id}}, name, params, _domains) do
    # The page may hold an older copy than the one another page saved.
    case Threads.get(id) do
      %Record{} = record -> record |> act(name, params) |> told()
      nil -> {:error, "This thread is gone."}
    end
  end

  def run(%Thread{record: nil}, name, _params, _domains) do
    if name in @record_acts, do: {:error, "This thread cannot do that."}, else: :unknown
  end

  @doc "The newest session of `thread` when it ended early, as its page draws it, or nil."
  @spec ended_early(Thread.t()) :: Ontic.Sessions.Session.t() | nil
  def ended_early(%Thread{kind: :helper} = thread), do: early(Thread.session(thread.slug))

  def ended_early(thread) do
    {session, failed_start, _receipts?} = Thread.history_sessions(thread)
    early(failed_start) || early(session)
  end

  defp early(%{status: :ended, end_reason: reason, id: id} = session) do
    if reason in Thread.turn_ends() and not (reason == :host_restarted and shipped?(id)),
      do: session
  end

  defp early(_session), do: nil

  # A release the agent shipped itself ends the turn with its own line.
  defp shipped?(id),
    do:
      Enum.any?(
        Thread.ship_receipts(id),
        &(&1[:caller_session] == id and &1[:restarted?] != false)
      )

  defp retry_json(row),
    do: %{
      "harness" => to_string(row.harness),
      "profile" => row.profile,
      "label" => row.label,
      "domain" => to_string(row.domain),
      "headroom" => row[:headroom],
      # Read on a linked machine, where "this machine" would be another one.
      "reason" => row.reason && String.replace(row.reason, "this machine", Ontic.Instances.name())
    }

  defp offered?(_thread, _domain, :all), do: true
  defp offered?(thread, domain, domains), do: domain in [Thread.domain(thread) | domains]

  defp live(%Thread{key: {:session, id}}), do: if(Runtime.live?({:session, id}), do: id)
  defp live(%Thread{key: key}), do: Runtime.lookup(key)

  defp queued(id, pick) do
    rows = for row <- Inbox.waiting(id), row.by == :owner, is_binary(row.text), do: row.message_id
    pick.(rows)
  end

  defp broadcast(thread, message) do
    topic = Thread.topic(thread)
    Phoenix.PubSub.broadcast(Ontic.PubSub, topic, {:thread, topic, message})
  end

  defp act(record, "rename", %{"title" => title} = params) do
    attrs = params |> Map.take(["description"]) |> Map.put("title", title)

    with {:error, _reason} <- Threads.update(record, attrs, by: :owner) do
      {:error,
       "Ontic could not rename this thread. Keep the description to #{Record.description_max()}."}
    end
  end

  defp act(record, "suggest_name", _params) do
    case Ontic.House.name_thread(record, force: true) do
      {:ok, named} -> {:ok, named}
      {:error, why} when is_binary(why) -> {:error, "No name suggested. " <> why}
      _none -> {:error, "No name suggested. Try again later."}
    end
  end

  defp act(record, "restore_name", params),
    do: Threads.restore_title(record, params["title"], params["source"])

  defp act(record, "settle", _params), do: Threads.settle(record)
  defp act(record, "unsettle", _params), do: Threads.unsettle(record)
  defp act(record, "wake", _params), do: Threads.wake(record)

  defp act(record, "snooze", params) do
    with {:ok, until} <- until(params),
         {:ok, record} <- Threads.snooze(record, until) do
      {:ok, record}
    else
      :error -> {:error, "Pick a day and time to snooze this thread."}
      {:error, :past} -> {:error, "Pick a time still ahead to snooze this thread."}
    end
  end

  defp act(record, "archive", _params), do: Threads.archive(record)
  defp act(record, "unarchive", _params), do: Threads.unarchive(record)
  defp act(_record, _name, _params), do: :unknown

  # Another machine names the moment, since "tomorrow at 9" is by the clock the owner reads.
  defp until(%{"at" => at}) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, until, _offset} -> {:ok, until}
      _other -> :error
    end
  end

  defp until(params), do: Threads.snooze_until(params["pick"] || params["until"] || "")

  defp told({:ok, record} = done) do
    Shell.moved(record)
    done
  end

  defp told({:error, why} = refused) when is_binary(why), do: refused
  defp told({:error, _reason}), do: {:error, "Ontic could not save that. Try again."}
  defp told(:unknown), do: :unknown

  @doc "What a linked machine's page draws of the record."
  @spec json(Record.t() | nil) :: map() | nil
  def json(nil), do: nil

  def json(record),
    do:
      Map.new(
        ~w(id title title_source description settled_at snoozed_until archived_at)a,
        &{to_string(&1), Map.get(record, &1)}
      )
end
