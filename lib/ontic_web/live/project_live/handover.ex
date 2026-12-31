defmodule OnticWeb.ProjectLive.Handover do
  @moduledoc """
  The Handover tab (ontic.handover), shown only for a project whose
  handover_from is set. Its seven steps render in order, each with a number,
  a title, its own anchor and a text lamp (ontic.handover.rows_in_order):
  Questions (#hs-questions), Archive, Proposed sources, Backfill, Digest,
  Acceptance and "I went back to triage-chief" (#hs-missed).

  B3a built Questions and the Archive import; OnticWeb.ProjectLive handles
  their events. This module owns the rest, and OnticWeb.ProjectLive hands it
  every event named "hs-...", every {:handover, _} message and async:

    * Proposed sources: the PM's list from sources.propose_list with Approve
      list, which records the owner's approval through
      `Ontic.Sources.approve_list/2` (ontic.handover.sources_approved_once).
      Before a list exists and once the archive is imported, Ask Triage PM
      queues it a turn to propose one.
    * The start rule: Save questions and Approve list each call
      `Ontic.Backfill.start/1` after their own write
      (`start_backfill/1`), so whichever comes second starts the one run;
      until then the Backfill row names each missing step
      (ontic.handover.second_step_starts_run).
    * Backfill: "Reading <mm:ss>" and "Reading the archive (<size>)" while
      the start job reads the archive, the reason and Retry when the start
      failed, then "Running <mm:ss>" ticking from the run's start, a count
      per source that rises as jobs land (the listener's broadcasts, no
      polling), Retry on a failed job, and "Done <hh:mm>"
      (ontic.handover.backfill_row_states). A bw job that failed on a board
      off the list offers Add board and retry there and on its Sources
      line, which adds the board and runs the job again
      (ontic.handover.unlisted_board_add_and_retry). One that failed on a
      path that is not a bw board reads "No bw board at <path>." there and
      keeps Retry. The database and Oban hold the
      start's state, so a reload or a closed tab loses nothing.
    * Digest: counts by review state and by source linking to the review
      filters, and Thumbs up, which settles the digest item alone and keeps
      Undo (ontic.handover.digest_links_and_settles).
    * Acceptance: `OnticWeb.ProjectLive.Acceptance`, a live component with
      its own runs, answers and marks (stage V). `load/2` hands it each
      reload, so a run's progress shows without a reload.
    * Missed question: one eval question marked missed, and one system
      message in the PM chat session's inbox (ontic.handover.missed_question).
    * ?item=<id>: the row that item stands for carries data-target, which
      scrolls into view and flashes (ontic.handover.item_opens_row).

  No step reaches triage-chief, its pane or the remote host (ontic.handover.old_fleet_untouched),
  and nothing written here carries the text of a question that is not
  marked missed (ontic.handover.questions_hidden_until_acceptance).
  """
  use OnticWeb, :html

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveView, only: [cancel_async: 2, connected?: 1, put_flash: 3, start_async: 3]
  import OnticWeb.HandoverComponents
  import OnticWeb.ProjectComponents, only: [day: 1, days: 2, size: 1, number: 1]

  require Logger

  alias Ontic.{Backfill, Bw, Handover, Ledger, Pending, Repo, Runtime, Sources, Stamp}
  alias Ontic.Backfill.Chunk
  alias Ontic.Bw.Boards
  alias Ontic.Ontology
  alias Ontic.Ontology.{Fact, Merging, MergeRejection, Node}
  alias Ontic.Evals.Question
  alias Ontic.Pending.Item
  alias Ontic.Projects.{Lead, LeadPin}
  alias OnticWeb.ProjectLive.{AskThere, Facts}

  @toast_ms 30_000
  @thumbs_receipt "Thumbs up on the digest."

  @doc "The step anchors, in the order the tab renders them."
  @spec steps() :: [String.t()]
  def steps,
    do: ~w(hs-questions hs-archive hs-sources hs-backfill hs-digest hs-acceptance hs-missed)

  @tables ~w(backfill_runs backfill_chunks fact_candidates source_lists archives archive_files eval_questions eval_runs eval_answers eval_rehearsal_questions eval_slides)

  @doc "The tables that the tab and the Backfill tab read again after a change."
  @spec tables() :: [String.t()]
  def tables, do: @tables

  ## The page's state

  @doc "The tab's assigns before the first load, all prefixed hs_."
  @spec mount(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def mount(socket) do
    assign(socket,
      hs_item: nil,
      hs_acceptance_revision: nil,
      hs_target: nil,
      hs_list: nil,
      hs_run: nil,
      hs_failed_at: %{},
      hs_unlisted: %{},
      hs_no_board: MapSet.new(),
      hs_digest: nil,
      hs_missed: 0,
      hs_missed_text: "",
      hs_now: DateTime.utc_now(),
      hs_tick: false,
      hs_toast: nil
    )
  end

  @doc """
  Reads the rows E2 renders for the project: the source list, the run, the
  digest and the missed questions, and the row ?item= names. While the run
  runs it ticks the lamp each second.
  """
  @spec load(Phoenix.LiveView.Socket.t(), String.t() | nil) :: Phoenix.LiveView.Socket.t()
  def load(%{assigns: %{project: project}} = socket, item_id) do
    {run, item_target, list, missed} =
      Repo.read_many([
        fn -> Backfill.status(project) end,
        fn -> target(item_id, project) end,
        # A waiting list first: a project with no handover proposes a newer
        # list over its approved one once a pass is done, and a handover
        # project never has both.
        fn -> Sources.proposed_list(project) || Sources.approved_list(project) end,
        fn -> missed_count(project) end
      ])

    socket
    |> assign(
      hs_item: item_id,
      hs_acceptance_revision: make_ref(),
      hs_target: item_target,
      hs_list: list,
      hs_run: run,
      hs_failed_at: failed_at(run),
      hs_digest: digest(socket.assigns[:hs_digest], run, project),
      hs_missed: missed,
      hs_now: DateTime.utc_now()
    )
    |> check_boards(run)
    |> tick()
  end

  defp failed_at(run), do: Map.new(Map.get(run, :failed, []), &{&1.chunk_id, &1.updated_at})

  defp check_boards(socket, run) do
    boards =
      for %{source: :bw, target: path, chunk_id: id} <- Map.get(run, :failed, []),
          is_binary(path),
          into: %{},
          do: {path, id}

    if map_size(boards) == 0 do
      socket
      |> cancel_async(:bw_check)
      |> assign(hs_unlisted: %{}, hs_no_board: MapSet.new())
    else
      start_async(socket, :bw_check, fn -> boards(boards) end)
    end
  end

  @doc "Of failed jobs by their board: those off the board list, and the paths that are no board."
  @spec boards(%{String.t() => String.t()}) :: {%{String.t() => String.t()}, MapSet.t()}
  def boards(failed) do
    listed = MapSet.new(Boards.entries(), & &1.path)

    Enum.reduce(failed, {%{}, MapSet.new()}, fn {path, id}, {unlisted, missing} ->
      cond do
        not Bw.board?(path) -> {unlisted, MapSet.put(missing, path)}
        MapSet.member?(listed, Path.expand(path)) -> {unlisted, missing}
        true -> {Map.put(unlisted, path, id), missing}
      end
    end)
  end

  @doc "How many questions Ontic missed on the project."
  @spec missed_count(Ontic.Projects.Project.t()) :: non_neg_integer()
  def missed_count(project),
    do:
      Repo.aggregate(from(q in Question, where: q.project_id == ^project.id and q.missed), :count)

  defp digest(previous, %{status: :done, digest_item_id: item_id}, project)
       when is_binary(item_id) do
    with %Item{refs: refs} = item <- Pending.get(item_id) do
      snapshot =
        case previous do
          %{item: %{id: ^item_id}} ->
            previous

          _ ->
            coverage = refs["coverage"] || %{}

            %{
              facts: refs["facts"] || 0,
              secrets: refs["secrets"] || 0,
              coverage: %{done: coverage["done"] || 0, total: coverage["total"] || 0}
            }
        end

      Map.merge(snapshot, %{item: item, by_source: by_source(project), merges: merges(refs)})
    end
  end

  defp digest(_previous, _run, _project), do: nil

  @doc "The digest of the project's finished backfill as its step draws it, or nil before there is one."
  @spec digest(Ontic.Projects.Project.t()) :: map() | nil
  def digest(project), do: digest(nil, Backfill.status(project), project)

  # How many sources the tab on a linked machine names, as the digest here does.
  @report_sources 8

  @doc """
  The digest of the project's finished backfill as the Handover tab on a linked machine draws
  it (ontic.web.project.req.linked_handover): plain data, or nil before there is one.
  """
  @spec report(Ontic.Projects.Project.t(), map() | nil) :: map() | nil
  def report(project, digest \\ nil) do
    with %{item: item} = digest <- digest || digest(project) do
      %{
        "facts" => digest.facts,
        "secrets" => digest.secrets,
        "coverage" => digest.coverage,
        "states" => Map.take(Facts.stats(project), ~w(unreviewed conflict changed gone)),
        "source_count" => length(digest.by_source),
        "sources" => Enum.take(digest.by_source, @report_sources),
        "merges" => Enum.map(digest.merges, &Map.take(&1, [:kind, :a_id, :b_id, :a, :b, :why])),
        "settled_at" => if(item.status == :settled, do: item.settled_at)
      }
    end
  end

  # The sources the project's facts cite, most facts first. Archive turns
  # read "Archive" with their time, and labels that repeat carry the time too.
  defp by_source(project) do
    rows =
      for %{source: source, count: n} <-
            Facts.sources_page(project, nil, 9_223_372_036_854_775_807),
          n > 0 do
        label = if source.kind == :archive_turn, do: "Archive", else: Facts.source_label(source)
        %{id: source.id, label: label, at: Facts.source_at(source), count: n}
      end

    repeated = rows |> Enum.frequencies_by(& &1.label) |> Map.filter(fn {_l, n} -> n > 1 end)

    rows
    |> Enum.map(fn row ->
      label =
        if Map.has_key?(repeated, row.label) or row.label == "Archive",
          do: "#{row.label}, #{OnticWeb.ProjectComponents.stamp(row.at)}",
          else: row.label

      %{id: row.id, label: label, count: row.count}
    end)
    |> Enum.sort_by(& &1.count, :desc)
  end

  # The digest's proposed merges that are still open: both sides stand,
  # and the owner has not said the two nodes differ. Merge keeps the side
  # listed first (`a`) and folds the other into it. A project's own thing comes first.
  defp merges(refs) do
    node_pairs = refs["node_merges"] || []
    fact_pairs = refs["near_duplicates"] || []
    nodes = live_nodes(pair_ids(node_pairs))
    facts = live_facts(pair_ids(fact_pairs))
    rejected = rejected(node_pairs)
    own = Merging.own(Map.keys(nodes))

    node_merges =
      for [one, two, similarity] <- node_pairs,
          {a, b} = if(two in own, do: {two, one}, else: {one, two}),
          name = nodes[a],
          other = nodes[b],
          not MapSet.member?(rejected, MergeRejection.ordered(a, b)),
          do: %{
            kind: "node",
            a_id: a,
            b_id: b,
            a: name,
            b: other,
            why: "Same kind, #{round(similarity * 100)}% alike"
          }

    fact_merges =
      for [a, b, similarity] <- fact_pairs,
          {value, predicate} <- [facts[a]],
          {other, _predicate} <- [facts[b]],
          do: %{
            kind: "fact",
            a_id: a,
            b_id: b,
            a: value,
            b: other,
            why: "#{predicate}, #{round(similarity * 100)}% alike"
          }

    node_merges ++ fact_merges
  end

  defp rejected([]), do: MapSet.new()

  defp rejected(pairs) do
    ids = pair_ids(pairs)

    from(r in MergeRejection,
      where: r.node_a_id in ^ids and r.node_b_id in ^ids,
      select: {r.node_a_id, r.node_b_id}
    )
    |> Repo.all()
    |> MapSet.new()
  end

  defp pair_ids(pairs) do
    for [a, b, _similarity] <- pairs, id <- [a, b], is_binary(id), uniq: true, do: id
  end

  defp live_nodes([]), do: %{}

  defp live_nodes(ids) do
    from(n in Node, where: n.id in ^ids and is_nil(n.retired_at), select: {n.id, n.name})
    |> Repo.all()
    |> Map.new()
  end

  defp live_facts([]), do: %{}

  defp live_facts(ids) do
    from(f in Fact,
      where: f.id in ^ids and is_nil(f.retired_at) and f.status != :replaced,
      select: {f.id, {f.value_text, f.predicate}}
    )
    |> Repo.all()
    |> Map.new()
  end

  # The tick only re-reads the clock; the counts come from the listener. It
  # runs only while the Handover tab shows, so a patch to another tab stops it.
  defp tick(socket) do
    running? =
      match?(
        %{status: status} when status in [:starting, :running, :merging],
        socket.assigns.hs_run
      )

    showing? = socket.assigns[:tab] == "handover"

    if running? and showing? and connected?(socket) and not socket.assigns.hs_tick do
      Process.send_after(self(), {:handover, :tick}, 1_000)
      assign(socket, hs_tick: true)
    else
      socket
    end
  end

  ## The row ?item= names

  @doc """
  The anchor of the row an item stands for, when the item belongs to
  `project`: questions, archive and source list for handover_step items,
  the digest review for the digest, acceptance for grade_run. Nil for an
  unknown id or another project's item.
  """
  @spec target(String.t() | nil, Ontic.Projects.Project.t()) :: String.t() | nil
  def target(nil, _project), do: nil

  def target(id, project) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %Item{project_id: project_id} = item when project_id == project.id <- Pending.get(uuid) do
      row(item)
    else
      _ -> nil
    end
  end

  defp row(%Item{kind: :handover_step, refs: %{"step" => "questions"}}), do: "hs-questions"
  defp row(%Item{kind: :handover_step, refs: %{"step" => "archive"}}), do: "hs-archive"
  defp row(%Item{kind: :handover_step, refs: %{"step" => "sources"}}), do: "hs-sources"
  defp row(%Item{kind: :digest}), do: "hs-digest"
  defp row(%Item{kind: :grade_run}), do: "hs-acceptance"
  defp row(_item), do: nil

  ## The start rule

  @doc """
  Calls `Ontic.Backfill.start/1` for the page's project once its own write
  is done, as Save questions, Approve list, Start backfill and Retry do. It
  returns at once: the start job reads the archive off the page, and the
  Backfill row shows the run's state from the database. Backfill.start/1
  refuses while a step is missing and starts no second run, so whichever
  of the two comes second starts the one run. Start backfill and Retry pass
  `now: true`, which no missing step holds.
  """
  @spec start_backfill(Phoenix.LiveView.Socket.t(), keyword()) :: Phoenix.LiveView.Socket.t()
  def start_backfill(%{assigns: %{project: project}} = socket, opts \\ []) do
    case start(project, opts) do
      :ok -> socket
      {:error, why} -> put_flash(socket, :error, why)
    end
  end

  @doc "Starts the project's backfill as `start_backfill/2` does, or says why it did not start."
  @spec start(Ontic.Projects.Project.t(), keyword()) :: :ok | {:error, String.t()}
  def start(project, opts) do
    case Backfill.start(project, opts) do
      {:ok, %{status: :done}} ->
        # A list approved after a pass is read by the next one.
        _run_or_nothing_new = Backfill.continue(project)
        :ok

      {:ok, _run} ->
        :ok

      {:error, {:missing, _steps}} ->
        :ok

      {:error, :no_claude} ->
        {:error, no_claude()}

      {:error, reason} ->
        {:error, failed("The backfill did not start", reason)}
    end
  end

  @doc "Why Start could not start: the one thing Ontic cannot do without."
  @spec no_claude() :: String.t()
  def no_claude,
    do:
      "The backfill reads with Claude, and this project has no Claude profile. Add one under Profiles and models."

  ## Events

  @doc "The tab's events, all named hs-..."
  @spec handle_event(String.t(), map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_event("hs-approve", %{"list" => list_id}, socket) do
    already? = match?(%{id: ^list_id}, Sources.approved_list(socket.assigns.project))

    case Sources.approve_list(:owner, list_id) do
      {:ok, _list} when already? ->
        {:noreply, socket |> put_flash(:info, "Already approved. Nothing changed.") |> reload()}

      {:ok, list} ->
        n = length(list.sources)

        {:noreply,
         socket
         |> put_flash(:info, "Approved #{n} #{plural(n, "source")}.")
         |> start_backfill()
         |> reload()}

      {:error, :replaced} ->
        {:noreply,
         socket
         |> put_flash(
           :error,
           "The #{Ontic.Identity.pm_label()} proposed a newer list, shown now. Approve that one if it looks right."
         )
         |> reload()}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, failed("Could not approve the list", reason))}
    end
  end

  def handle_event("hs-start", _params, socket),
    do: {:noreply, socket |> start_backfill(now: true) |> reload()}

  # A retry replaces the digest when the run finishes again, so the thumbs
  # up's Undo goes with it.
  def handle_event("hs-" <> act, params, socket)
      when act in ~w(retry retry-merge add-board thumbs-up undo merge not-same undo-merge) do
    socket = assign(socket, hs_toast: nil)

    socket =
      case act(act, socket.assigns.project, params) do
        {:ok, text} -> put_flash(socket, :info, text)
        {:toast, text, change_id, undo} -> toast(socket, text, change_id, undo)
        {:error, text} -> put_flash(socket, :error, text)
      end

    {:noreply, reload(socket)}
  end

  def handle_event("hs-dismiss-toast", _params, socket),
    do: {:noreply, assign(socket, hs_toast: nil)}

  def handle_event("hs-missed-change", %{"missed" => %{"text" => text}}, socket),
    do: {:noreply, assign(socket, hs_missed_text: text)}

  def handle_event("hs-missed", %{"missed" => %{"text" => text}}, socket) do
    project = socket.assigns.project

    case String.trim(text) do
      "" ->
        {:noreply, assign(socket, hs_missed_text: text)}

      text ->
        case add_missed(project, text) do
          {:ok, _question} when socket.assigns.led_there != nil ->
            {:noreply, socket |> assign(hs_missed_text: "") |> reload() |> ask_there(text)}

          {:ok, _question} ->
            socket = socket |> assign(hs_missed_text: "") |> reload()

            case tell_missed(project, text) do
              :ok ->
                {:noreply,
                 put_flash(
                   socket,
                   :info,
                   "Added. #{lead_name(socket)} is looking for the answer."
                 )}

              {:error, reason} ->
                {:noreply, put_flash(socket, :error, not_told(told(socket), reason))}
            end

          {:error, reason} ->
            {:noreply, put_flash(socket, :error, failed("Could not add it", reason))}
        end
    end
  end

  def handle_event("hs-ask-pm", _params, socket) do
    project = socket.assigns.project

    case ask_pm(project) do
      :ok ->
        {:noreply,
         put_flash(
           socket,
           :info,
           "Asked the #{Ontic.Identity.pm_label()}. Its list shows here when it proposes one."
         )}

      {:error, reason} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "The #{Ontic.Identity.pm_label()} did not get your request: #{reason}"
         )}
    end
  end

  @doc """
  One act of the owner on the run or its digest, as their button names it: `{:ok, text}`, with a
  toast `{:toast, text, change_id, undo}`, where `undo` is the event that takes it back, or
  `{:error, text}`.

  Add board and retry adds the board a bw job failed on, then every failed job of the run on that
  board runs again. A merge the digest proposes (ontic.web.project.req.digest_merges) folds the
  second side into the first, and its Undo unmerges a node merge or undoes a fact merge. Keep
  separate keeps two nodes apart for good.
  """
  @spec act(String.t(), Ontic.Projects.Project.t(), map()) ::
          {:ok, String.t()}
          | {:toast, String.t(), String.t() | nil, String.t() | nil}
          | {:error, String.t()}
  def act("retry", _project, %{"chunk" => chunk_id}) do
    case Backfill.retry(chunk_id) do
      {:ok, _chunk} -> {:ok, "Reading it again."}
      {:error, :not_failed} -> {:error, "It is already running again."}
      {:error, reason} -> {:error, failed("Could not retry", reason)}
    end
  end

  def act("retry-merge", project, _params) do
    case Backfill.retry_merge(project) do
      {:ok, _run} -> {:ok, "Adding the rest of the facts."}
      {:error, :not_stopped} -> {:ok, "It is already running again."}
    end
  end

  def act("add-board", _project, %{"chunk" => chunk_id}) do
    with {:ok, %Chunk{source: :bw, target: board} = chunk} <- failed_chunk(chunk_id),
         {:ok, board} <- Bw.add_board_path(:owner, board) do
      retry_board!(chunk)
      {:ok, "Added #{board} to the board list and reading it again."}
    else
      {:error, reason} -> {:error, failed("Could not add the board", reason)}
    end
  end

  def act("thumbs-up", _project, %{"item" => item_id}) do
    case Pending.settle(:owner, item_id, @thumbs_receipt) do
      {:ok, item} -> {:toast, "Thumbs up on the digest.", item.settled_change_id, "hs-undo"}
      {:error, :settled} -> {:error, "Already settled."}
      {:error, reason} -> {:error, failed("Could not settle the digest", reason)}
    end
  end

  def act("undo", project, %{"change" => change_id}) do
    case reopen(change_id, project) do
      :ok -> {:ok, "Undone. The digest needs your thumbs up again."}
      {:error, _why} -> {:error, "The digest changed after your thumbs up, so Undo did nothing."}
    end
  end

  def act("merge", _project, %{"kind" => kind, "a" => a, "b" => b}) do
    case merge(kind, a, b) do
      {:ok, text, change_id} -> {:toast, text, change_id, "hs-undo-merge"}
      {:error, reason} -> {:error, merge_refusal(reason)}
    end
  end

  def act("not-same", _project, %{"a" => a, "b" => b}) do
    case Ontology.reject_merge(:owner, a, b) do
      {:ok, _rejection} ->
        names = Enum.map_join([a, b], " and ", &node_name/1)
        {:toast, "#{names} stay apart. Ontic won't offer this merge again.", nil, nil}

      {:error, reason} ->
        {:error, merge_refusal(reason)}
    end
  end

  def act("undo-merge", _project, %{"change" => change_id}) do
    result =
      case Ontology.undo(:owner, change_id) do
        {:error, :merge_change} -> Ontology.unmerge(:owner, change_id)
        other -> other
      end

    case result do
      {:ok, _} ->
        {:ok, "Undone. Both are back as they were."}

      {:error, _reason} ->
        {:error, "Something changed them since the merge, so Undo did nothing."}
    end
  end

  @doc "The tab's messages: the lamp's tick and the toast's end."
  @spec handle_info(term(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_info(:tick, socket) do
    {:noreply, socket |> assign(hs_tick: false, hs_now: DateTime.utc_now()) |> tick()}
  end

  def handle_info({:toast_expired, id}, socket) do
    case socket.assigns.hs_toast do
      %{id: ^id} -> {:noreply, assign(socket, hs_toast: nil)}
      _other -> {:noreply, socket}
    end
  end

  defp reload(socket), do: load(socket, socket.assigns.hs_item)

  defp failed_chunk(chunk_id) do
    with {:ok, id} <- Ecto.UUID.cast(chunk_id),
         %Chunk{status: :failed, source: :bw} = chunk <- Repo.get(Chunk, id) do
      {:ok, chunk}
    else
      %Chunk{} -> {:error, "that job is not a failed bw job"}
      _ -> {:error, "no such job"}
    end
  end

  defp retry_board!(%Chunk{run_id: run_id, target: board}) do
    ids =
      Repo.all(
        from c in Chunk,
          where:
            c.run_id == ^run_id and c.source == :bw and c.target == ^board and
              c.status == :failed,
          select: c.id
      )

    Enum.each(ids, &Backfill.retry/1)
  end

  defp toast(socket, text, change_id, undo) do
    id = System.unique_integer([:positive])
    Process.send_after(self(), {:handover, {:toast_expired, id}}, @toast_ms)

    assign(socket,
      hs_toast: %{id: id, text: text, change_id: change_id, undo: change_id && undo}
    )
  end

  defp merge("node", a, b) do
    with {:ok, %{survivor: survivor, loser: loser, change_id: change_id}} <-
           Ontology.merge_nodes(:owner, a, b) do
      {:ok, "Merged #{loser.name} into #{survivor.name}.", change_id}
    end
  end

  defp merge("fact", a, b) do
    case Ledger.collect(fn -> Ontology.merge_facts(:owner, a, b) end) do
      {{:ok, fact}, [change | _]} ->
        {:ok, "Merged into #{Facts.value(Repo.preload(fact, :object_node))}.", change.id}

      {{:error, reason}, _changes} ->
        {:error, reason}
    end
  end

  defp merge(_kind, _a, _b), do: {:error, :unknown}

  defp node_name(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> Repo.one(from n in Node, where: n.id == ^id, select: n.name) || "That node"
      :error -> "That node"
    end
  end

  defp merge_refusal(:cross_domain),
    do:
      "One is work and one is personal, so they stay apart. Move one first if they are the same."

  defp merge_refusal(:cross_kind), do: "They are different kinds of thing, so they stay apart."

  defp merge_refusal(:both_projects),
    do: "Each one names a project, so they stay apart. Archive one project first."

  defp merge_refusal(_reason), do: "One of them changed since the digest. Nothing was merged."

  # Undo on the thumbs up: opens the project's current digest item again,
  # in one change that names the undone one, while the run is done and
  # nothing settled the item since. A digest a Retry replaced stays settled.
  defp reopen(change_id, project) do
    with {:ok, id} <- Ecto.UUID.cast(change_id),
         %{status: :done, digest_item_id: item_id} when is_binary(item_id) <-
           Backfill.run_for(project),
         %Item{} = item <-
           Repo.one(
             from i in Item,
               where:
                 i.id == ^item_id and i.kind == :digest and i.project_id == ^project.id and
                   i.status == :settled and i.settled_change_id == ^id
           ) do
      :owner
      |> Ledger.transact(
        "Undid the thumbs up on the digest",
        fn _change ->
          item
          |> Ecto.Changeset.change(
            status: :open,
            settled_change_id: nil,
            settled_at: nil,
            receipt: nil
          )
          |> Repo.update!()

          {:ok, :reopened}
        end,
        undoes_change_id: id
      )
      |> case do
        {:ok, _} -> :ok
        error -> error
      end
    else
      _ -> {:error, :changed_since}
    end
  end

  ## The missed question and the PM's turns

  @doc "Asks the project's PM to propose sources, or says why it did not get that."
  @spec ask_pm(Ontic.Projects.Project.t()) :: :ok | {:error, String.t()}
  def ask_pm(project), do: tell_pm(project, propose_task(project))

  @doc "Tells the project's PM of the missed question `text`, or says why it did not get that."
  @spec tell_missed(Ontic.Projects.Project.t(), String.t()) :: :ok | {:error, String.t()}
  def tell_missed(project, text), do: tell_pm(project, missed_task(project, text))

  @doc "Adds a question that the owner took to somebody because Ontic could not answer it."
  @spec add_missed(Ontic.Projects.Project.t(), String.t()) :: {:ok, struct()} | {:error, term()}
  def add_missed(project, text) do
    :owner
    |> Ledger.transact("Added a missed question for #{project.name}", fn _change ->
      {:ok, Repo.insert!(%Question{project_id: project.id, text: text, missed: true})}
    end)
    |> case do
      {:ok, {_change, question}} ->
        {:ok, question}

      {:error, reason} ->
        Logger.warning("handover: adding a missed question failed: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp ask_there(%{assigns: %{project: project} = assigns} = socket, text) do
    pm = AskThere.pm(assigns)
    said = pm && "Added. #{pm.name} on #{pm.machine} is looking for the answer."
    AskThere.ask(socket, missed_there(project, text), said || "", "Added, but ")
  end

  @doc "The same for a PM on another machine, which has neither the question nor the archive."
  @spec missed_there(Ontic.Projects.Project.t(), String.t()) :: String.t()
  def missed_there(project, text) do
    # copy: agent. The lead agent reads this, so it names its tools.
    """
    I went back to #{project.handover_from} for something Ontic could not answer about #{project.name}:

    #{text}

    The question is saved on #{Ontic.Instances.name()}, and so is the conversation of #{project.handover_from}. Search what you have for the answer (ontology_search, archive_search and sources_read), assert what was missing with ontology_assert citing where you found it, and tell me here what you added.\
    """
  end

  @doc "The task the missed question queues for the Triage PM."
  @spec missed_task(Ontic.Projects.Project.t(), String.t()) :: String.t()
  def missed_task(project, text) do
    # copy: agent. The lead agent reads this, so it names its tools.
    """
    #{Ontic.Identity.display_name()} went back to #{project.handover_from} for something Ontic could not answer about #{project.name}. They asked:

    #{text}

    It is now a missed question in the eval set. Search the sources for the answer (ontology_search, archive_search and sources_read), assert what was missing with ontology_assert citing where you found it, and report what you added with ontology_report.\
    """
  end

  @doc "The ask the Proposed sources row queues for the Triage PM."
  @spec propose_task(Ontic.Projects.Project.t()) :: String.t()
  def propose_task(project) do
    # copy: agent. The lead agent reads this, so it names its tools.
    """
    #{Ontic.Identity.display_name()} imported #{project.handover_from}'s conversation for #{project.name}. Search it with archive_search for the Slack channels, Jira filters, bw boards and artifact locations the work happened in, then call sources_propose_list for #{project.slug} with each source and why you picked it. #{Ontic.Identity.display_name()} approves the list once on the Handover tab, and the backfill reads what they approve.\
    """
  end

  # A system message in the inbox of the project's lead agent's chat
  # session: the live one takes it at its next turn boundary; with none
  # live, a chat session starts through the one launch path and takes it.
  # If that fails, nothing is queued and the owner reads why.
  defp tell_pm(%{lead_agent_id: nil}, _text), do: {:error, "this project has no PM."}

  defp tell_pm(project, text) do
    with :here <- LeadPin.elsewhere(project) || :here,
         %{} = chat <- Lead.chat(project),
         {:ok, id} <- Lead.session(chat),
         :ok <- Runtime.send_system(id, text, "handover") do
      :ok
    else
      %{machine: machine} -> {:error, "its PM runs on #{machine}."}
      nil -> {:error, "this project has no PM yet."}
      {:error, {:refused, why}} when is_binary(why) -> {:error, why}
      {:error, _reason} -> {:error, "its chat session did not start. Try again."}
    end
  end

  # The lead by name, as a flash names who took the task.
  defp lead_name(socket) do
    lead = told(socket)
    (lead && lead.name) || "The PM"
  end

  defp told(%{assigns: assigns}), do: assigns[:lead_chat] || assigns[:lead]

  # Why the missed question reached no agent, naming the lead when there is one.
  defp not_told(nil, _reason),
    do: "Added, but this project has no PM to look for the answer."

  defp not_told(lead, reason), do: "Added, but #{lead.name} did not get it: #{reason}"

  # A failed action in words: a reason that is already a sentence reads as
  # it is, and any other term never reaches the screen.
  defp failed(_what, reason) when is_binary(reason), do: reason
  defp failed(what, _reason), do: what <> ". Try again."

  ## Render

  attr :project, :map, required: true
  attr :lead, :map, default: nil

  attr :elsewhere?, :boolean,
    default: false,
    doc: "whether another machine leads the project, whose PM cannot read what is here"

  attr :pm, :map, default: nil, doc: "`OnticWeb.ProjectLive.AskThere.pm/1`"

  attr :stats, :map, required: true
  attr :questions, :map, required: true, doc: "saved questions by number"
  attr :drafts, :map, default: %{}, doc: "typed, unsaved question texts by number"
  attr :typed, :integer, required: true, doc: "fields that hold text in the open form"
  attr :downloads, :list, required: true
  attr :downloads_pending, :boolean, default: false
  attr :downloads_error, :string, default: nil, doc: "why Downloads could not be read"
  attr :picked, :list, default: []
  attr :archive, :any, default: nil
  attr :archive_error, :string, default: nil
  attr :importing, :boolean, default: false
  attr :list, :any, default: nil, doc: "the proposed or approved source list"
  attr :run, :map, required: true, doc: "Ontic.Backfill.status/1"
  attr :failed_at, :map, default: %{}
  attr :unlisted, :map, default: %{}, doc: "a failed bw job's chunk id by its board off the list"

  attr :no_board, :any,
    default: MapSet.new(),
    doc: "the failed bw jobs' paths that are no bw board"

  attr :digest, :map, default: nil
  attr :missed, :integer, default: 0, doc: "missed questions added so far"
  attr :missed_text, :string, default: ""
  attr :acceptance_revision, :any, required: true
  attr :now, DateTime, required: true, doc: "the clock the Running lamp reads"
  attr :target, :string, default: nil, doc: "the anchor of the row ?item= names"

  def tab(assigns) do
    assigns =
      assign(assigns,
        count: Handover.count(),
        saved_at: Handover.saved_at(assigns.questions),
        from: assigns.project.handover_from,
        base: "/projects/" <> assigns.project.slug,
        approved?: match?(%{status: :approved}, assigns.list)
      )

    ~H"""
    <div class="mx-auto max-w-(--o-layout-object)">
      <p class="mb-3 max-w-prose text-body-sm text-ink-2">
        Steps that need you also show on Home.
      </p>
      <nav
        id="handover-steps"
        aria-label="Handover steps"
        class="-mx-1 mb-4 flex gap-1 overflow-x-auto text-meta font-semibold"
      >
        <a
          :for={{id, label} <- jumps()}
          href={"#" <> id}
          class="shrink-0 rounded-md px-2 py-1 text-ink-2 hover:bg-hover hover:text-ink"
        >
          {label}
        </a>
      </nav>
      <ol id="handover" class="flex flex-col gap-3">
        <.hs_step
          id="hs-questions"
          n={1}
          title={"Your #{@count} questions"}
          state={if(@saved_at, do: :done, else: :call)}
          target={@target == "hs-questions"}
        >
          <:lamp>
            <.hs_lamp
              id="hs-questions-lamp"
              lamp={if(@saved_at, do: {:done, day(@saved_at)}, else: :your_call)}
            />
          </:lamp>
          <:receipt :if={@saved_at}>
            <p id="questions-saved">
              Hidden from agents until the acceptance run.
            </p>
          </:receipt>
          <p :if={!@saved_at} class="mb-3 text-body-sm text-graphite">
            Write the questions the {Ontic.Identity.pm_label()} must answer from the ontology at acceptance.
            Agents never see them before the acceptance run, and the backfill never reads them.
          </p>
          <.form
            for={%{}}
            as={:questions}
            id="questions-form"
            phx-change="questions-change"
            phx-submit="save-questions"
          >
            <ol class="flex flex-col gap-2">
              <li :for={n <- 1..@count} class="flex items-start gap-2.5">
                <label
                  for={"question-#{n}"}
                  class="mt-2 w-5 shrink-0 text-right text-meta font-semibold text-graphite tabular-nums"
                >
                  {n}
                </label>
                <.input
                  bare
                  type="textarea"
                  id={"question-#{n}"}
                  name={"questions[#{n}]"}
                  value={Map.get(@drafts, n, @questions[n] && @questions[n].text)}
                  rows="1"
                  phx-debounce="300"
                  placeholder={if(n == 1, do: "Who owns the Salesforce poller?")}
                />
              </li>
            </ol>
            <div class="mt-3 flex flex-wrap items-center justify-between gap-2">
              <span id="questions-count" class="text-meta text-graphite tabular-nums">
                {@typed} of {@count} written
              </span>
              <.button id="save-questions" type="submit">
                Save questions
              </.button>
            </div>
          </.form>
        </.hs_step>

        <.hs_step
          id="hs-archive"
          n={2}
          title={"#{@from}'s conversation"}
          state={if(@archive, do: :done, else: :call)}
          target={@target == "hs-archive"}
        >
          <:lamp>
            <.hs_lamp
              id="hs-archive-lamp"
              lamp={if(@archive, do: {:done, day(@archive.inserted_at)}, else: :your_call)}
            />
          </:lamp>
          <:receipt :if={@archive}>
            <span class="flex flex-wrap items-baseline gap-x-3 gap-y-1">
              <span>
                {length(@archive.files)} {plural(length(@archive.files), "file")}<span :if={
                  @archive.first_at
                }> from {days(
                  @archive.first_at,
                  @archive.last_at
                )}</span>.
              </span>
              <.link
                navigate={@base <> "/archive"}
                id="open-archive"
                class="relative max-desk:after:absolute max-desk:after:inset-x-0 max-desk:after:top-1/2 max-desk:after:h-(--o-hit) max-desk:after:-translate-y-1/2 inline-flex items-center gap-1 font-semibold text-ink hover:underline"
              >
                <.icon name="hero-document-text-mini" class="size-4" /> Open archive
              </.link>
            </span>
          </:receipt>
          <p class="mb-3 text-body-sm text-graphite">
            {Ontic.Identity.archive_guidance(@from)}
          </p>
          <div
            :if={@archive}
            id="archive-summary"
            class="mb-3 rounded-lg bg-well px-3 py-2.5 text-body-sm text-ink-2"
          >
            <ul class="text-meta text-graphite">
              <li :for={f <- @archive.files} id={"archive-file-" <> f.id}>
                {f.name}, {size(f.size)}
              </li>
            </ul>
          </div>
          <.form
            for={%{}}
            as={:import}
            id="import-form"
            phx-change="pick-downloads"
            phx-submit="import"
          >
            <.failure
              :if={@downloads_error}
              id="downloads-error"
              failure={
                %{
                  what: "Checking Downloads for archive files",
                  error: @downloads_error,
                  at: @now,
                  records: [{"project", @project.slug}],
                  modules: ["Ontic.Archive", "Ontic.Ops.Disk"]
                }
              }
            >
              {@downloads_error}
            </.failure>
            <p
              :if={@downloads_pending}
              id="downloads-pending"
              role="status"
              class="flex items-center gap-2 text-body-sm text-graphite"
            >
              <.spinner size="sm" /> Checking Downloads
            </p>
            <p
              :if={not @downloads_pending and @downloads == [] and is_nil(@downloads_error)}
              id="downloads-empty"
              class="text-body-sm text-graphite"
            >
              No .jsonl files in Downloads yet.
            </p>
            <ul :if={@downloads != []} id="downloads" class="flex flex-col gap-0.5">
              <li :for={{file, i} <- Enum.with_index(@downloads)}>
                <label
                  for={"download-#{i}"}
                  class="flex min-h-(--o-hit) cursor-pointer items-center gap-3 rounded-md px-2 hover:bg-hover"
                >
                  <input
                    type="checkbox"
                    id={"download-#{i}"}
                    name="import[files][]"
                    value={file.name}
                    checked={file.name in @picked}
                    class="size-4 accent-ink"
                  />
                  <span class="min-w-0 flex-1 truncate text-body-sm text-ink">{file.name}</span>
                  <span class="shrink-0 text-meta text-graphite tabular-nums">
                    {size(file.size)}, {day(file.mtime)}
                  </span>
                </label>
              </li>
            </ul>
            <div class="mt-3 flex flex-wrap items-center gap-2">
              <.button id="import-archive" type="submit" disabled={@picked == [] or @importing}>
                <%= cond do %>
                  <% @importing -> %>
                    Importing…
                  <% @picked == [] -> %>
                    Import
                  <% true -> %>
                    Import {length(@picked)} {plural(length(@picked), "file")}
                <% end %>
              </.button>
              <.button
                id="downloads-refresh"
                type="button"
                intent={:tertiary}
                phx-click="refresh-downloads"
              >
                Check Downloads again
              </.button>
              <.link
                :if={is_nil(@archive)}
                navigate={@base <> "/archive"}
                id="open-archive"
                class="relative max-desk:after:absolute max-desk:after:inset-x-0 max-desk:after:top-1/2 max-desk:after:h-(--o-hit) max-desk:after:-translate-y-1/2 ml-auto text-meta font-semibold text-graphite hover:text-ink"
              >
                Open archive
              </.link>
            </div>
            <p :if={@importing} id="archive-importing" class="mt-2 text-meta text-graphite">
              Copying the files and making them read-only.
            </p>
          </.form>
          <.failure
            :if={@archive_error}
            id="archive-error"
            failure={
              %{
                what: "The archive import on the Handover tab",
                error: @archive_error,
                modules: ["OnticWeb.ProjectLive", "Ontic.Archive"]
              }
            }
            class="mt-3"
          >
            {@archive_error}
          </.failure>
        </.hs_step>

        <.sources_step
          list={@list}
          approved?={@approved?}
          archive={@archive}
          saved_at={@saved_at}
          pm={@pm}
          elsewhere?={@elsewhere?}
          unlisted={@unlisted}
          no_board={@no_board}
          target={@target == "hs-sources"}
        />

        <.backfill_step
          project={@project}
          run={@run}
          list={@list}
          failed_at={@failed_at}
          unlisted={@unlisted}
          no_board={@no_board}
          now={@now}
          from={@from}
          target={@target == "hs-backfill"}
        />

        <.digest_step
          digest={@digest}
          stats={@stats}
          base={@base}
          pm={@pm}
          target={@target == "hs-digest"}
        />

        <.live_component
          module={OnticWeb.ProjectLive.Acceptance}
          id="acceptance-step"
          revision={@acceptance_revision}
          project={@project}
          lead_name={@lead && @lead.name}
          saved?={@saved_at != nil}
          reviewed?={reviewed?(@run, @digest)}
          target={@target == "hs-acceptance"}
        />

        <.missed_step from={@from} missed={@missed} text={@missed_text} />
      </ol>
    </div>
    """
  end

  attr :from, :string, required: true
  attr :missed, :integer, required: true
  attr :text, :string, required: true

  @doc "The step for questions Ontic missed, also of a project on a linked machine."
  def missed_step(assigns) do
    ~H"""
    <.hs_step id="hs-missed" n={7} title="Questions Ontic missed" state={:active}>
      <:lamp>
        <.hs_lamp
          id="hs-missed-lamp"
          lamp={{:quiet, if(@missed == 0, do: "Any time", else: "#{@missed} added")}}
        />
      </:lamp>
      <p class="mb-3 text-body-sm text-graphite">
        Add any question you took to {@from} because Ontic could not answer it. It joins the
        acceptance questions, and the {Ontic.Identity.pm_label()} finds the answer in the sources, adds it to
        Ontic and reports back.
      </p>
      <.form
        for={%{}}
        as={:missed}
        id="missed-form"
        phx-change="hs-missed-change"
        phx-submit="hs-missed"
      >
        <label for="missed-text" class="sr-only">What did you ask {@from}?</label>
        <.input
          bare
          type="textarea"
          id="missed-text"
          name="missed[text]"
          value={@text}
          rows="2"
          placeholder={"What did you ask #{@from}?"}
        />
        <div class="mt-2 flex justify-end">
          <.button
            id="add-missed"
            type="submit"
            disabled={String.trim(@text) == ""}
          >
            Add missed question
          </.button>
        </div>
      </.form>
    </.hs_step>
    """
  end

  # The backfill is done and the owner gave its digest a thumbs up.
  defp reviewed?(run, digest),
    do: match?(%{status: :done}, run) and match?(%{item: %Item{status: :settled}}, digest)

  defp jumps,
    do: [
      {"hs-questions", "Questions"},
      {"hs-archive", "Archive"},
      {"hs-sources", "Sources"},
      {"hs-backfill", "Backfill"},
      {"hs-digest", "Review"},
      {"hs-acceptance", "Acceptance"},
      {"hs-missed", "Missed"}
    ]

  attr :list, :any, required: true
  attr :approved?, :boolean, required: true
  attr :archive, :any, required: true
  attr :saved_at, :any, required: true
  attr :pm, :any, required: true
  attr :elsewhere?, :boolean, required: true
  attr :unlisted, :map, required: true
  attr :no_board, :any, required: true
  attr :target, :boolean, required: true

  defp sources_step(assigns) do
    ~H"""
    <.hs_step
      id="hs-sources"
      n={3}
      title="Sources to read"
      state={
        cond do
          @approved? and @unlisted != %{} -> :call
          @approved? -> :done
          @list -> :call
          @archive -> :call
          true -> :waiting
        end
      }
      target={@target}
    >
      <:lamp>
        <.hs_lamp
          id="hs-sources-lamp"
          lamp={
            cond do
              @approved? and @unlisted != %{} -> :your_call
              @approved? -> {:done, day(@list.approved_at)}
              @list || @archive -> :your_call
              true -> {:quiet, "Not yet"}
            end
          }
        />
      </:lamp>
      <:receipt :if={@approved?}>
        <p id="sources-approved">
          You approved {length(@list.sources)} {plural(length(@list.sources), "source")}.
        </p>
      </:receipt>
      <%= cond do %>
        <% @list -> %>
          <p :if={not @approved?} class="mb-3 text-body-sm text-ink-2">
            The {Ontic.Identity.pm_label()} proposes these {length(@list.sources)} {plural(
              length(@list.sources),
              "source"
            )}. Once you approve the list, it is fixed.
          </p>
          <.source_lines sources={@list.sources} unlisted={@unlisted} no_board={@no_board} />
          <p :if={not @approved?} id="sources-next" class="mt-3 text-meta text-graphite">
            {if(@saved_at,
              do: "Approving starts the backfill.",
              else:
                "The backfill starts once you approve this list and save your #{Handover.count()} questions."
            )}
          </p>
        <% true -> %>
          <p id="sources-waiting" class="text-body-sm text-graphite">
            {cond do
              @archive && @elsewhere? ->
                "The archive is in. The PM runs on another machine and cannot search it. Make this machine the host above, and the PM here proposes sources."

              @archive ->
                "The archive is in. Ask the #{Ontic.Identity.pm_label()} to search it and propose sources."

              true ->
                "The #{Ontic.Identity.pm_label()} proposes sources once you import the archive."
            end}
          </p>
      <% end %>
      <:foot :if={not @approved? and (@list != nil or (@archive != nil and not @elsewhere?))}>
        <%= if @list do %>
          <.button
            :if={@pm}
            id="ask-pm-change"
            aria-label={"Ask #{@pm.name} to change it"}
            intent={:tertiary}
            navigate={@pm.path}
          >
            Ask {@pm.name}
          </.button>
          <.button
            id="approve-sources"
            phx-click="hs-approve"
            phx-value-list={@list.id}
            class="ml-auto"
          >
            <.icon name="hero-check-mini" class="size-4" /> Approve list
          </.button>
        <% else %>
          <.button
            id="ask-pm-propose"
            aria-label={"Ask PM for sources" <> if(@pm, do: ", " <> @pm.name, else: "")}
            intent={:tertiary}
            phx-click="hs-ask-pm"
            class="ml-auto max-w-full text-left"
          >
            <.icon name="hero-chat-bubble-left-ellipsis-mini" class="size-4 shrink-0" />
            <span class="whitespace-normal">
              Ask PM for sources
            </span>
          </.button>
        <% end %>
      </:foot>
    </.hs_step>
    """
  end

  attr :project, :map, required: true
  attr :run, :map, required: true
  attr :list, :any, required: true
  attr :failed_at, :map, required: true
  attr :unlisted, :map, required: true
  attr :no_board, :any, required: true
  attr :now, DateTime, required: true
  attr :from, :string, required: true
  attr :target, :boolean, required: true
  attr :there, :string, default: nil, doc: "the linked machine that has the project"
  attr :login, :string, default: nil, doc: "the login the run reads with there"

  @doc "The Backfill step, also of a project on a linked machine."
  def backfill_step(assigns) do
    assigns =
      assign(assigns,
        status: assigns.run[:status],
        stalled:
          match?(%{reading: %{stalled_at: _}}, assigns.run) and
            DateTime.after?(assigns.now, assigns.run.reading.stalled_at)
      )

    ~H"""
    <.hs_step
      id="hs-backfill"
      n={4}
      title="Backfill"
      state={
        case @status do
          :done -> if(@run.failed == [], do: :done, else: :call)
          :start_failed -> :call
          :starting -> if(@stalled, do: :call, else: :active)
          :merging -> if(@run.merge_stopped, do: :call, else: :active)
          nil -> if(@run.missing == [], do: :call, else: :waiting)
          _running -> :active
        end
      }
      target={@target}
    >
      <:lamp>
        <%= case @status do %>
          <% :merging when @run.merge_stopped -> %>
            <.hs_lamp id="hs-backfill-lamp" lamp={:your_call} />
          <% status when status in [:running, :merging] -> %>
            <.run_lamp run={@run} now={@now} />
          <% :starting when not @stalled -> %>
            <.running_lamp label="Reading" started_at={@run.started_at} now={@now} />
          <% status when status in [:starting, :start_failed] -> %>
            <.hs_lamp id="hs-backfill-lamp" lamp={:your_call} />
          <% :waiting -> %>
            <.hs_lamp id="hs-backfill-lamp" lamp={{:quiet, "Waiting"}} />
          <% :done -> %>
            <.hs_lamp id="hs-backfill-lamp" lamp={{:done, Stamp.stamp(@run.finished_at, @now)}} />
          <% nil -> %>
            <.hs_lamp
              id="hs-backfill-lamp"
              lamp={if(@run.missing == [], do: :your_call, else: {:quiet, "Not yet"})}
            />
        <% end %>
      </:lamp>
      <:receipt :if={@status == :done}>
        <p id="backfill-done">
          Added {number(@run.facts)} {plural(@run.facts, "fact")}<span :if={@run.secrets > 0}> and left out {@run.secrets} {plural(
              @run.secrets,
              "secret"
            )}</span>.<span :if={
            @run.failed != []
          }> {length(@run.failed)} {plural(
              length(@run.failed),
              "part"
            )} failed. Retry each one below.</span>
        </p>
      </:receipt>
      <%= cond do %>
        <% @status == :starting and not @stalled -> %>
          <p id="backfill-reading" class="text-body-sm text-ink-2">
            Reading the archive ({size(@run.reading.bytes)}).
          </p>
          <p class="mt-1.5 flex items-start gap-1.5 text-meta text-graphite">
            <.icon name="hero-server-stack-micro" class="mt-0.5 size-3.5 shrink-0" />
            <span>
              You can close this page, and the backfill keeps going. Progress for each source shows here once the archive is read.
            </span>
          </p>
        <% @status in [:starting, :start_failed] -> %>
          <.failure id="backfill-error" there={@there} failure={start_failure(@project, @run)}>
            The backfill did not start. {start_reason(@run)}
            <:retry>
              <.button
                id="start-backfill"
                size="sm"
                phx-click="hs-start"
              >
                <.icon name="hero-arrow-path-mini" class="size-4" /> Retry
              </.button>
            </:retry>
          </.failure>
        <% @status == nil and @run.missing == [] -> %>
          <p id="backfill-ready" class="text-body-sm text-ink-2">
            Your questions are saved and the source list is approved, but no run has started.
          </p>
          <.button id="start-backfill" size="sm" phx-click="hs-start" class="mt-2">
            <.icon name="hero-play-mini" class="size-4" /> Start backfill
          </.button>
        <% @status == nil -> %>
          <p class="mb-1.5 text-body-sm text-graphite">
            {if(:extractor in @run.missing,
              do: "The facts are better with these done first. You can start now too.",
              else: "Starts on its own once both of these are done. You can start now too."
            )}
          </p>
          <ul id="backfill-missing" class="flex flex-col gap-1">
            <li
              :for={line <- missing_lines(@run.missing)}
              class={[
                "flex items-start gap-2 text-body-sm",
                if(line.done, do: "text-ink-2", else: "text-ink")
              ]}
            >
              <.icon
                name={if(line.done, do: "hero-check-mini", else: "hero-minus-mini")}
                class="mt-0.5 size-4 shrink-0 text-icon"
              />
              <span>{line.text}</span>
            </li>
          </ul>
          <.button
            id="start-backfill"
            intent={:secondary}
            size="sm"
            phx-click="hs-start"
            class="mt-3"
          >
            <.icon name="hero-play-mini" class="size-4" /> Start backfill
          </.button>
        <% @status == :waiting -> %>
          <p id="backfill-waiting" class="mb-3 text-body-sm text-ink-2">
            The {@login || Ontic.Identity.backfill_profile()} profile has hit its usage limit. The backfill resumes on its own {Stamp.at(
              @run.wait_until,
              @now
            )}.
          </p>
          <.backfill_lines
            project={@project}
            status={@run}
            failed_at={@failed_at}
            unlisted={@unlisted}
            no_board={@no_board}
            sources={(@list && @list.sources) || []}
            from={@from}
            there={@there}
          />
        <% true -> %>
          <.merge_failure
            :if={@run.merge_stopped}
            project={@project}
            run={@run}
            there={@there}
          />
          <.queued_line run={@run} />
          <.backfill_lines
            project={@project}
            status={@run}
            failed_at={@failed_at}
            unlisted={@unlisted}
            no_board={@no_board}
            sources={(@list && @list.sources) || []}
            from={@from}
            there={@there}
          />
          <p
            :if={@status in [:running, :merging] and not @run.merge_stopped}
            class="mt-3 flex items-start gap-1.5 text-meta text-graphite"
          >
            <.icon name="hero-shield-check-micro" class="mt-0.5 size-3.5 shrink-0" />
            <span>
              Ontic adds no facts until every source is read. Then it adds them in the order things happened.
            </span>
          </p>
      <% end %>
    </.hs_step>
    """
  end

  # Why the start failed, as the row says it and Diagnose sends it.
  defp start_reason(%{status: :starting}),
    do: "Reading the archive stopped, probably because Ontic restarted. Retry starts it again."

  defp start_reason(run), do: run.reason

  defp start_failure(project, %{run: run} = status) do
    %{
      what: "The backfill start on #{project.name}'s handover",
      error: "The backfill did not start. " <> (start_reason(status) || ""),
      at:
        if(status.status == :starting,
          do: status.reading && status.reading[:stalled_at],
          else: run.updated_at
        ),
      records: [{"project", project.slug}, {"backfill run", run.id}],
      modules: ["Ontic.Backfill", "Ontic.Jobs.Backfill.Start", "Ontic.Backfill.Reader"]
    }
  end

  defp missing_lines(missing) do
    questions =
      case Enum.find(missing, &match?({:questions, _}, &1)) do
        nil -> %{done: true, text: "Your #{Handover.count()} questions are saved."}
        step -> %{done: false, text: Backfill.message(step)}
      end

    sources =
      if :sources in missing,
        do: %{done: false, text: Backfill.message(:sources)},
        else: %{done: true, text: "The source list is approved."}

    extractor =
      if :extractor in missing,
        do: [%{done: false, text: Backfill.message(:extractor)}],
        else: []

    [questions, sources | extractor]
  end

  attr :n, :integer, default: 5
  attr :digest, :any, required: true
  attr :stats, :map, required: true
  attr :base, :string, default: nil, doc: "nil for a project on a linked machine"
  attr :pm, :any, required: true
  attr :target, :boolean, required: true

  @doc "The Digest step, also of the Backfill tab and of a project on a linked machine."
  def digest_step(assigns) do
    assigns =
      assign(assigns,
        open?: match?(%{item: %Item{status: :open}}, assigns.digest),
        settled: match?(%{item: %Item{status: :settled}}, assigns.digest) && assigns.digest.item
      )

    ~H"""
    <.hs_step
      id="hs-digest"
      n={@n}
      title="Review what it added"
      state={
        cond do
          @open? -> :call
          @settled -> :done
          true -> :waiting
        end
      }
      target={@target}
    >
      <:lamp>
        <.hs_lamp
          id="hs-digest-lamp"
          lamp={
            cond do
              @open? -> :your_call
              @settled -> {:done, Stamp.stamp(@settled.settled_at)}
              true -> {:quiet, "Not yet"}
            end
          }
        />
      </:lamp>
      <:receipt :if={@settled}>
        <p id="digest-settled">
          You gave it a thumbs up.
        </p>
      </:receipt>
      <%= if @digest do %>
        <.digest_body base={@base} acts stats={@stats} digest={@digest} />
      <% else %>
        <p class="text-body-sm text-graphite">The digest shows here when the backfill is done.</p>
      <% end %>
      <:foot :if={@open?}>
        <.button
          :if={@pm}
          id="ask-pm-digest"
          aria-label={"Ask #{@pm.name} about the digest"}
          intent={:tertiary}
          navigate={@pm.path}
        >
          Ask {@pm.name}
        </.button>
        <.button
          id="digest-thumbs-up"
          aria-label="Thumbs up on the digest"
          intent={:irreversible}
          phx-click="hs-thumbs-up"
          phx-value-item={@digest.item.id}
          class="ml-auto"
        >
          <.icon name="hero-hand-thumb-up-mini" class="size-4" /> Thumbs up
        </.button>
      </:foot>
    </.hs_step>
    """
  end
end
