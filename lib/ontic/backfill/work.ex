defmodule Ontic.Backfill.Work do
  @moduledoc """
  What every chunk job does (`Ontic.Jobs.Backfill.ArchiveChunk`,
  `SlackChannel`, `JiraFilter`, `BwBoard`, `Artifacts`): one attempt at
  one chunk through one extractor session.

    * A chunk marked done finishes at once, with no session and no
      candidate (ontic.backfill.chunk_status_idempotence).
    * While the run waits for the work profile to reset, the chunk waits too
      and the job snoozes until then; no session starts before the reset.
    * Otherwise the attempt counts up, the source job fetches its items
      (an archive chunk's extractor reads its records itself through
      `archive.read_chunk`), and an extractor session reads them and
      proposes candidates. A source chunk that refreshes a source the run
      already read (`Ontic.Backfill.continue/2`) fetches only what came
      after the newest item of that source's earlier done chunks
      (`since/1`), and one that fetches nothing finishes with no session. A chunk's live candidates are those of its last
      attempt, so a retried chunk replaces its own candidates.
    * A turn that ends on a quota puts the chunk back to waiting, snoozes
      the job until the reset and opens the run's one quota item
      (ontic.backfill.quota_retries_one_item). After the reset the job runs
      again on its own.
    * Any other end fails the chunk with its reason, for Retry on the
      Handover tab. A job for a failed chunk leaves it there.
    * The attempt that reads holds a global name for the chunk. Oban's
      Lifeline rescues a job by its age alone, and a chunk of many pages can
      outlast its rescue_after while it still reads; the attempt that rescue
      starts finds the name held and snoozes, so the chunk stays with its
      first session and its job stays open behind it.

  When the last chunk of a run has finished, done or failed, `Merge` is
  enqueued. A node that stops mid-chunk leaves the job executing: at the
  next boot Recovery ends the extractor session as host_restarted, and
  `Ontic.Backfill.Reconcile` makes the job available again at once with
  its attempt given back, so the chunk runs once more in one new session
  (ontic.backfill.interrupted_chunk_runs_once). A chunk left open with no
  job at all fails through the same module, for Retry.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Agents, Backfill, Harness, Ledger, People, Repo, Sources}
  alias Ontic.Backfill.{Candidates, Chunk, Extractor, Prompt, Records, Run}
  alias Ontic.Jobs.Backfill.Merge
  alias Ontic.Projects.Project
  alias Ontic.Sources.Fetch

  require Logger

  @held_snooze_seconds 60

  @doc """
  Runs one attempt at chunk `chunk_id`. Answers `:ok` or `{:snooze,
  seconds}` for the job. Option `:now` sets the time the attempt runs at.
  """
  @spec perform(String.t(), keyword()) :: :ok | {:snooze, pos_integer()}
  def perform(chunk_id, opts \\ []) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    reader = {__MODULE__, chunk_id}

    # Claimed before the chunk is read, so an attempt never acts on a row
    # another attempt is about to finish.
    case :global.register_name(reader, self()) do
      :yes ->
        try do
          read(chunk_id, now)
        after
          :global.unregister_name(reader)
        end

      :no ->
        {:snooze, @held_snooze_seconds}
    end
  end

  defp read(chunk_id, now) do
    case Repo.get(Chunk, chunk_id) do
      nil ->
        :ok

      %Chunk{status: status} when status in [:done, :failed] ->
        :ok

      chunk ->
        run = Repo.get!(Run, chunk.run_id)

        if Run.waiting?(run, now) do
          hold!(run, chunk, run.wait_until)
          {:snooze, seconds(now, run.wait_until)}
        else
          attempt(run, chunk, now)
        end
    end
  end

  defp attempt(run, chunk, now) do
    case feed(chunk) do
      {:ok, items, prompts} ->
        chunk = begin!(run, chunk, items, now)
        extract(run, chunk, prompts, now)

      {:error, why} ->
        fail!(run, chunk, why, 0)
        finish(run.id)
    end
  end

  # The items a source chunk's job fetched, and the prompts that carry them.
  defp feed(%Chunk{source: :archive} = chunk), do: {:ok, nil, [Prompt.archive(chunk)]}

  defp feed(%Chunk{} = chunk) do
    with {:ok, items} <- fetch(chunk) do
      budget = Backfill.limits().page_tokens
      pages = pages(items, budget)

      prompts =
        pages
        |> Enum.with_index(1)
        |> Enum.map(fn {page, i} -> Prompt.source(chunk, page, i, length(pages)) end)

      {:ok, items, prompts}
    end
  end

  # A Slack chunk reads its channel and the threads worth a read
  # (`Sources.slack_entries/4`). Slack's rate limit part way through the
  # threads keeps what was read. A thread left unread, past the thread cap
  # or kept back by the rate limit, that the project has no mark for gets
  # its starting mark now, so the next refresh follows it once the done
  # chunk moves the channel mark past its parent.
  defp fetch(%Chunk{source: :slack, target: channel} = chunk) do
    earlier = earlier_items(chunk)

    case Sources.slack_entries(channel, newest(:slack, earlier), thread_marks(earlier)) do
      {:ok, %{items: items, rate_limited?: limited?, thread_marks: marks}} ->
        if limited?,
          do: Logger.info("backfill slack chunk #{chunk.n}: Slack slowed the thread reads")

        start_threads!(chunk, marks)
        {:ok, items}

      {:error, {:rate_limited, why}} ->
        {:error, why}

      {:error, _why} = error ->
        error
    end
  end

  defp fetch(%Chunk{source: :jira} = chunk), do: Fetch.jira(chunk.target, since: since(chunk))
  defp fetch(%Chunk{source: :bw} = chunk), do: Fetch.bw(chunk.target, since: since(chunk))

  defp fetch(%Chunk{source: :artifacts} = chunk),
    do: Fetch.artifacts(chunk.target, since: since(chunk))

  # A mark the project already holds for the thread, even one a scheduled
  # refresh wrote a moment ago, stays (`Sources.start_marks!/2`).
  defp start_threads!(%Chunk{target: channel} = chunk, marks) do
    starts =
      for {ts, {mark, 0}} <- marks,
          mark == ts,
          into: %{},
          do: {Sources.thread_key(channel, ts), {ts, 0}}

    if starts != %{}, do: Sources.start_marks!(Repo.get!(Project, chunk.project_id), starts)
  end

  @doc """
  Where a source chunk's fetch starts: the newest item of the done chunks
  of the same run, source and target numbered before it. A Slack ts for
  a Slack chunk, counting top-level messages only so a thread reply never
  moves it past messages not read yet, a `DateTime` for the others, and
  nil when no earlier done chunk holds an item with a time, so the first
  read takes everything. An archive chunk has none.
  """
  @spec since(Chunk.t()) :: String.t() | DateTime.t() | nil
  def since(%Chunk{source: :archive}), do: nil
  def since(%Chunk{} = chunk), do: newest(chunk.source, earlier_items(chunk))

  @doc """
  What the done Slack chunks of the same run and channel numbered before
  `chunk` read of each thread: parent ts to `{newest reply ts, replies
  read}`, for `Ontic.Sources.slack_entries/4`.
  """
  @spec thread_marks(Chunk.t() | [map()]) :: %{String.t() => {String.t(), pos_integer()}}
  def thread_marks(%Chunk{} = chunk), do: chunk |> earlier_items() |> thread_marks()

  def thread_marks(items) when is_list(items) do
    items
    |> Enum.filter(&(is_binary(&1["id"]) and is_binary(thread_ts(&1))))
    |> Enum.group_by(&thread_ts/1, & &1["id"])
    |> Map.new(fn {ts, ids} ->
      {ts, {Enum.max_by(ids, &Fetch.ts_number/1), length(Enum.uniq(ids))}}
    end)
  end

  defp earlier_items(chunk) do
    Repo.all(
      from c in Chunk,
        where:
          c.run_id == ^chunk.run_id and c.source == ^chunk.source and
            c.target == ^chunk.target and c.n < ^chunk.n and c.status == :done,
        select: c.items
    )
    |> List.flatten()
  end

  defp thread_ts(item), do: get_in(item, ["locator", "thread_ts"])

  defp newest(:slack, items) do
    items
    |> Enum.reject(&thread_ts/1)
    |> Enum.map(& &1["id"])
    |> Enum.filter(&(is_binary(&1) and Fetch.ts_number(&1) > 0))
    |> Enum.max_by(&Fetch.ts_number/1, fn -> nil end)
  end

  defp newest(_source, items) do
    items
    |> Enum.map(&time(&1["at"]))
    |> Enum.reject(&is_nil/1)
    |> Enum.max(DateTime, fn -> nil end)
  end

  defp pages(items, budget) do
    items
    |> Enum.map(&Map.put(&1, :text, Records.cut(&1.text, budget)))
    |> Enum.chunk_while(
      {[], 0},
      fn item, {page, used} ->
        size = Records.tokens(item.text)

        if page != [] and used + size > budget,
          do: {:cont, Enum.reverse(page), {[item], size}},
          else: {:cont, {[item | page], used + size}}
      end,
      fn
        {[], _} -> {:cont, {[], 0}}
        {page, _} -> {:cont, Enum.reverse(page), {[], 0}}
      end
    )
  end

  defp extract(run, chunk, [], now), do: conclude(run, chunk, :ok, 0, now)

  defp extract(run, chunk, prompts, now) do
    impl = Extractor.impl()
    agent = Agents.get(Backfill.extractor_slug())
    topic = Candidates.topic(chunk.id)

    case impl.start(agent, chunk) do
      {:ok, session_id} ->
        chunk = link!(run, chunk, session_id)
        :ok = Phoenix.PubSub.subscribe(Ontic.PubSub, topic)

        result =
          Enum.reduce_while(prompts, :ok, fn prompt, :ok ->
            case impl.run(session_id, prompt, []) do
              :ok -> {:cont, :ok}
              other -> {:halt, other}
            end
          end)

        impl.close(session_id)
        refused = drain(chunk.id, 0)
        Phoenix.PubSub.unsubscribe(Ontic.PubSub, topic)
        conclude(run, chunk, result, refused, now)

      {:error, reason} ->
        fail!(run, chunk, reason, 0)
        finish(run.id)
    end
  end

  defp drain(chunk_id, n) do
    receive do
      {:candidate_refused, ^chunk_id} -> drain(chunk_id, n + 1)
    after
      0 -> n
    end
  end

  defp conclude(run, chunk, :ok, refused, _now) do
    done!(run, chunk, refused)
    finish(run.id)
  end

  defp conclude(run, chunk, {:quota, reset_at}, _refused, now) do
    reset_at = Records.usec(reset_at || DateTime.add(now, 3600, :second))
    wait!(run, chunk, reset_at)
    {:snooze, seconds(now, reset_at)}
  end

  defp conclude(run, chunk, {:error, reason}, refused, _now) do
    fail!(run, chunk, reason, refused)
    finish(run.id)
  end

  ## Chunk states, each one change by the run

  defp begin!(run, chunk, items, now) do
    change!(run, "Started #{chunk.source} chunk #{chunk.n}", fn ->
      source_attrs =
        if items do
          [
            items: Enum.map(items, &chunk_item(chunk.source, &1)),
            record_count: length(items),
            token_count: items |> Enum.map(&Records.tokens(&1.text)) |> Enum.sum()
          ]
        else
          []
        end

      if run_waited?(run, now) do
        Repo.get!(Run, run.id) |> Ecto.Changeset.change(status: :running) |> Repo.update!()
      end

      chunk
      |> Ecto.Changeset.change(
        [
          status: :running,
          attempts: chunk.attempts + 1,
          session_id: nil,
          refused: 0,
          reason: nil,
          retry_at: nil
        ] ++ source_attrs
      )
      |> Repo.update!()
    end)
  end

  defp chunk_item(source, item) do
    account = People.observe_author!(source, item[:author], item.at)

    %{
      "id" => item.id,
      "at" => iso(item.at),
      "locator" => item.locator,
      "author_account_id" => account && account.id
    }
  end

  defp run_waited?(run, now) do
    run = Repo.get!(Run, run.id)

    run.status == :waiting and not Run.waiting?(run, now)
  end

  defp link!(run, chunk, session_id) do
    change!(run, "Linked #{chunk.source} chunk #{chunk.n} to its extractor session", fn ->
      chunk |> Ecto.Changeset.change(session_id: session_id) |> Repo.update!()
    end)
  end

  defp done!(run, chunk, refused) do
    change!(run, "Finished #{chunk.source} chunk #{chunk.n}", fn ->
      if chunk.source != :archive and chunk.items != [] do
        project = Repo.get!(Project, run.project_id)
        Sources.put_marks!(project, marks(project, chunk))
      end

      chunk |> Ecto.Changeset.change(status: :done, refused: refused) |> Repo.update!()
    end)
  end

  # The project's refresh marks a done chunk moves. A refresh that ran
  # while the chunk read may have moved a mark past it; the newer one
  # stays. A Slack chunk moves its channel's mark by its top-level messages
  # only, and each thread it read by that thread's replies and how many of
  # them the run has read.
  defp marks(project, %Chunk{source: :slack} = chunk) do
    source = %{"kind" => "slack", "id" => chunk.target}
    key = Sources.mark_key(source)
    {replies, top} = Enum.split_with(chunk.items, &thread_ts/1)

    channel =
      case newest(:slack, top) do
        nil -> %{}
        ts -> %{key => Sources.newer_mark(source, Sources.marks(project)[key], ts)}
      end

    known = Sources.slack_threads(project, chunk.target)
    read = (earlier_items(chunk) ++ chunk.items) |> thread_marks()

    threads =
      for ts <- replies |> Enum.map(&thread_ts/1) |> Enum.uniq(),
          {mark, count} = read[ts],
          not newer?(known[ts], mark),
          into: %{},
          do: {Sources.thread_key(chunk.target, ts), {mark, count}}

    Map.merge(channel, threads)
  end

  defp marks(project, chunk) do
    source = %{"kind" => to_string(chunk.source), "id" => chunk.target}
    items = Enum.map(chunk.items, &%{id: &1["id"], at: time(&1["at"])})
    key = Sources.mark_key(source)
    %{key => Sources.newer_mark(source, Sources.marks(project)[key], Sources.mark(source, items))}
  end

  defp newer?({known, _count}, mark) when is_binary(known),
    do: Fetch.ts_number(known) > Fetch.ts_number(mark)

  defp newer?(_known, _mark), do: false

  defp fail!(run, chunk, reason, refused) do
    # The row shows the reason in words; the raw term goes to the log, which
    # Diagnose reads.
    Logger.warning("backfill #{chunk.source} chunk #{chunk.n} failed: #{inspect(reason)}")

    change!(run, "#{chunk.source} chunk #{chunk.n} failed", fn ->
      chunk
      |> Ecto.Changeset.change(status: :failed, reason: reason_text(reason), refused: refused)
      |> Repo.update!()
    end)
  end

  defp hold!(run, chunk, until) do
    change!(run, "#{chunk.source} chunk #{chunk.n} waits for the quota", fn ->
      chunk |> Ecto.Changeset.change(status: :waiting, retry_at: until) |> Repo.update!()
    end)
  end

  defp wait!(run, chunk, reset_at) do
    project = Repo.get!(Project, run.project_id)

    change!(run, "#{chunk.source} chunk #{chunk.n} met the quota", fn ->
      run = Repo.get!(Run, run.id)
      until = Enum.max([reset_at, run.wait_until || reset_at], DateTime)

      run |> Ecto.Changeset.change(status: :waiting, wait_until: until) |> Repo.update!()
      Backfill.open_quota_item!(run, project, until)
      chunk |> Ecto.Changeset.change(status: :waiting, retry_at: reset_at) |> Repo.update!()
    end)
  end

  defp change!(run, reason, fun) do
    {:ok, {_change, result}} =
      Ledger.transact({:backfill, run.id}, reason, fn _ -> {:ok, fun.()} end)

    result
  end

  @doc false
  # Enqueues run `run_id`'s Merge once every chunk has finished, done or failed.
  @spec finish(String.t()) :: :ok
  def finish(run_id) do
    open =
      Repo.exists?(
        from c in Chunk, where: c.run_id == ^run_id and c.status not in [:done, :failed]
      )

    unless open, do: Oban.insert!(Merge.new(%{"run_id" => run_id}))
    :ok
  end

  @doc "How a chunk's failure reads on the Handover tab."
  @spec reason_text(term()) :: String.t()
  def reason_text(reason) when is_binary(reason), do: reason
  def reason_text(:timeout), do: "The extractor's turn ran past its time limit."
  def reason_text(:hung), do: "The extractor stopped answering."
  def reason_text(:crashed), do: "The extractor session crashed."
  def reason_text(:host_restarted), do: "Ontic restarted during the extractor's turn."

  def reason_text(:login_expired) do
    if Ontic.Instances.starter?() or Ontic.Runtime.Profiles.profileless?() do
      "The Claude login for this backfill expired. Sign in again, then retry."
    else
      "The Claude login on the #{Ontic.Compat.HostDefaults.profile()} profile expired. Sign in again, then retry."
    end
  end

  def reason_text({:refused, why}), do: why

  def reason_text({:builtin_tools_on, harness}),
    do:
      "The extractor runs with no shell or file tools, and #{Harness.label(harness)} " <>
        "cannot switch its own off, so it did not start there."

  def reason_text(reason) when is_atom(reason), do: "The extractor stopped before it finished."
  def reason_text(_reason), do: "The extractor could not run."

  defp seconds(now, until), do: max(DateTime.diff(until, now, :second), 1)

  defp iso(nil), do: nil
  defp iso(at), do: DateTime.to_iso8601(at)

  defp time(at), do: Records.parse_time(at)
end
