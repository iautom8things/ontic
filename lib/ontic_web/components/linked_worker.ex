defmodule OnticWeb.Components.LinkedWorker do
  @moduledoc """
  The lower half of the card of a worker on a linked machine (ontic.workers.linked_card), drawn by
  `OnticWeb.WorkerComponents.remote_worker_object/1` on /workers, on a project and in the worker's
  thread, and in the thread that started one that broke: its buttons, its ticket, what its worktree setup said, "Run it again on" with the logins
  that machine offers, and More details with Watch PR or Stop watching.

  The snapshot has the short facts of the card. The rest comes from that machine
  (`Ontic.Fleet.Remote.get_worker/2`): at once in the worker's thread and for a worker that a quota
  or a login ended, else as More details opens, and again when the worker moves on. An older Ontic
  has no such answer, and More details says that it needs an update.
  """
  use OnticWeb, :live_component

  import OnticWeb.ObjectComponents, only: [profile_choice: 1, refusals: 1]

  alias Ontic.Fleet.{Reach, Remote, Tickets}
  alias OnticWeb.Live.Shell
  alias OnticWeb.{PrWatchView, WorkerCards, WorkerComponents}

  @watch_states [:active, :merged, :closed, :paused, :errored, :stopped]

  @impl Phoenix.LiveComponent
  def mount(socket),
    do:
      {:ok,
       assign(socket, read: nil, asked: nil, open?: false, failed: nil, pick: nil, busy: nil)}

  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    %{worker: worker, state: state, in_thread: in_thread, line?: line?} = assigns

    # The turn that ended in the thread has the logins there, and a line of another thread is short.
    broke? = state == :ended_early and worker[:failure][:reason] in [:quota, :login_expired]

    {:ok,
     socket
     |> assign(assigns)
     |> assign(
       row?: not in_thread and not line?,
       actionable?: assigns.live? or state in [:failed, :ended_early],
       reads?: assigns.acts?,
       choose?: assigns.acts? and broke? and not in_thread and not line?,
       ticket_path: ticket_path(worker),
       pr_action: WorkerComponents.pr_action(worker[:pr_number], worker[:stage], worker[:watch])
     )
     |> follow()}
  end

  defp ticket_path(%{board: "" <> _ = board, instance: instance, ticket_id: id}),
    do: ~p"/tickets/#{Tickets.slug(instance, board)}/#{id}"

  defp ticket_path(_worker), do: nil

  # Reads again only when the worker moved on since the last read.
  defp follow(%{assigns: %{worker: worker} = assigns} = socket) do
    now = {worker.state, worker[:stage], worker[:pr_number], worker[:watch], worker.session_id}
    wanted? = assigns.in_thread or assigns.choose? or assigns.open?

    if wanted? and assigns.reads? and worker[:card?] == true and not worker.down and
         assigns.asked != now and connected?(socket),
       do: socket |> assign(asked: now, failed: nil) |> ask(),
       else: socket
  end

  defp ask(%{assigns: %{worker: %{instance: instance, ref: ref}}} = socket),
    do: start_async(socket, :read, fn -> Remote.get_worker(instance, ref) end)

  @impl Phoenix.LiveComponent
  def handle_event("more", _params, %{assigns: %{open?: open?, failed: failed}} = socket) do
    # Opened again after a read that failed, it asks again.
    asked = if failed, do: nil, else: socket.assigns.asked
    {:noreply, socket |> assign(open?: not open?, asked: asked) |> follow()}
  end

  def handle_event("pick", %{"pair" => pair}, socket), do: {:noreply, assign(socket, pick: pair)}

  def handle_event("retry", _params, %{assigns: %{busy: nil, worker: worker}} = socket) do
    case picked(socket.assigns) do
      %{harness: harness, profile: profile} ->
        body = %{
          "ticket_ref" => worker.ref,
          "harness" => to_string(harness),
          "profile" => profile,
          "session_id" => worker.session_id
        }

        {:noreply,
         act(socket, :retry, fn -> Remote.operate_worker(worker.instance, :retry, body) end)}

      nil ->
        {:noreply, socket}
    end
  end

  def handle_event("watch_pr", _params, %{assigns: %{busy: nil, worker: worker}} = socket) do
    body = %{"target_kind" => "worker", "target_ref" => worker.ref}

    {:noreply,
     act(socket, :watch, fn -> Remote.operate_pr_watch(worker.instance, :watch, body) end)}
  end

  def handle_event(
        "unwatch_pr",
        _params,
        %{assigns: %{busy: nil, worker: %{watch: %{remote_id: id}} = worker}} = socket
      ) do
    body = %{"watch_id" => id}

    {:noreply,
     act(socket, :stop, fn -> Remote.operate_pr_watch(worker.instance, :stop, body) end)}
  end

  def handle_event(_busy, _params, socket), do: {:noreply, socket}

  defp act(socket, action, fun), do: socket |> assign(busy: action) |> start_async(action, fun)

  @impl Phoenix.LiveComponent
  def handle_async(:read, {:ok, {:ok, %{"facts" => %{} = facts} = json}}, socket) do
    retry =
      with %{"allowed" => allowed, "refused" => refused} <- json["retry"],
           do: %{
             allowed: OnticWeb.ThreadLive.Remote.retry_rows(allowed),
             refused: OnticWeb.ThreadLive.Remote.retry_rows(refused)
           }

    read = %{
      ticket: with(%{} = fields <- json["ticket"], do: WorkerComponents.ticket_line(fields)),
      setup_problem: json["setup_problem"],
      facts: facts(facts, socket.assigns.worker),
      retry: retry
    }

    {:noreply, assign(socket, read: read, failed: nil)}
  end

  def handle_async(:read, answer, socket),
    do: {:noreply, assign(socket, failed: failed(answer, socket.assigns.worker.instance))}

  def handle_async(action, answer, %{assigns: %{worker: worker}} = socket) do
    {kind, words} = said(action, answer, worker)
    Shell.flash(kind, words)
    {:noreply, assign(socket, busy: nil)}
  end

  defp failed({:ok, {:error, :offline}}, name), do: Reach.away(name)

  defp failed(_answer, name),
    do: "#{name} did not send the details. Open this again to ask again."

  defp said(:retry, answer, worker),
    do: WorkerCards.outcome({:remote, :retry, worker.instance, worker.ref}, answer)

  defp said(:watch, {:ok, {:ok, %{"pr_number" => n}}}, worker),
    do:
      {:info,
       "#{worker.instance} watches PR ##{n} and wakes #{worker.ref} if checks fail, changes are requested or it conflicts."}

  defp said(:stop, {:ok, {:ok, _stopped}}, worker),
    do: {:info, "#{worker.instance} stopped watching #{worker.ref}'s PR."}

  defp said(_action, {:ok, {:error, reason}}, worker),
    do: {:error, WorkerCards.peer_error(reason, worker.instance)}

  defp said(_action, _exit, worker), do: {:error, WorkerCards.peer_error(:exit, worker.instance)}

  # What that machine sent, as `WorkerComponents.details/2` reads it.
  defp facts(json, worker),
    do: %{
      board: text(json["board"]),
      repo: text(json["repo"]),
      worktree: text(json["worktree"]),
      branch: worker.ref,
      stage: worker[:stage],
      pr: worker[:pr_number],
      watch: watch(json["watch"]),
      position: if(is_integer(json["position"]), do: json["position"]),
      ended: text(json["ended"]),
      waiting: for("" <> _ = ref <- List.wrap(json["waiting"]), do: ref),
      worktree_removed_at: time(json["worktree_removed_at"]),
      branch_deleted_at: time(json["branch_deleted_at"]),
      sessions: if(is_integer(json["sessions"]), do: json["sessions"], else: 0)
    }

  defp watch(%{"status" => status} = json),
    do: %{
      status: Enum.find(@watch_states, :errored, &(to_string(&1) == status)),
      last_checked_at: time(json["last_checked_at"]),
      error: text(json["error"])
    }

  defp watch(_none), do: nil

  defp text(value), do: if(is_binary(value) and value != "", do: value)

  defp time(value) do
    with "" <> _ <- value,
         {:ok, at, _offset} <- DateTime.from_iso8601(value),
         do: at,
         else: (_ -> nil)
  end

  # The login Retry runs on: the one they picked, else the first that machine offers.
  defp picked(%{choose?: true, read: %{retry: %{allowed: [first | _] = allowed}}, pick: pick}),
    do: Enum.find(allowed, first, &(key(&1) == pick))

  defp picked(_assigns), do: nil

  defp key(login), do: "#{login.harness}:#{login.profile}"

  defp note(%{worker: %{down: true}, read: nil, card: _}), do: "The details show when it is back."
  defp note(%{failed: failed}) when failed != nil, do: failed

  defp note(%{worker: %{instance: name} = worker, read: nil}) do
    if worker[:card?] == true,
      do: "Asking #{name}.",
      else: "#{name} runs an older Ontic, which cannot send the details. Update it there."
  end

  defp note(_read), do: nil

  @impl Phoenix.LiveComponent
  def render(assigns) do
    assigns = assign(assigns, picked: picked(assigns))

    ~H"""
    <div id={@id} class="contents">
      <p
        :if={@read && @read.ticket}
        id={@card <> "-ticket-status"}
        class={["text-meta text-graphite", @row? && "max-desk:hidden"]}
      >
        {@read.ticket}
      </p>
      <p
        :if={@read && @read.setup_problem}
        id={@card <> "-setup-problem"}
        class="relative rounded-md bg-well px-3 py-2 text-caption text-graphite"
      >
        {@read.setup_problem}
      </p>
      <div :if={@choose? && @read && @read.retry} class="relative grid gap-2">
        <p class="text-caption font-semibold tracking-snug text-graphite">Run it again on</p>
        <p :if={@read.retry.allowed == []} class="text-meta text-graphite">
          No profile is signed in on {@worker.instance} for it.
        </p>
        <form
          :if={@read.retry.allowed != []}
          id={@card <> "-retry-form"}
          phx-change="pick"
          phx-target={@myself}
          class="grid gap-1.5"
        >
          <label
            :for={login <- @read.retry.allowed}
            id={@card <> "-retry-" <> key(login)}
            class={[
              "flex min-h-(--o-hit) cursor-pointer items-center gap-3 rounded-md border bg-raised px-3 py-2 transition-colors duration-(--o-dur-fast)",
              if(login == @picked, do: "border-ink", else: "border-line hover:bg-hover")
            ]}
          >
            <input
              type="radio"
              name="pair"
              value={key(login)}
              checked={login == @picked}
              class="size-4 accent-ink"
            />
            <.profile_choice profile={login} />
          </label>
        </form>
        <details
          :if={@read.retry.refused != []}
          id={@card <> "-refused"}
          phx-mounted={JS.ignore_attributes("open")}
          class="group/fold"
        >
          <summary class="flex min-h-(--o-control-sm) cursor-pointer list-none items-center gap-1.5 text-meta font-semibold text-ink-2 [&::-webkit-details-marker]:hidden">
            <.icon
              name="hero-chevron-right-micro"
              class="size-3.5 transition-transform group-open/fold:rotate-90"
            />
            {length(@read.retry.refused)} {if length(@read.retry.refused) == 1,
              do: "profile can't",
              else: "profiles can't"} run this worker
          </summary>
          <.refusals id={@card} refused={@read.retry.refused} />
        </details>
      </div>
      <div
        :if={@worker.session_id || @actionable? || @reads?}
        class={["relative", @row? && !@actionable? && "max-desk:hidden"]}
      >
        <%!-- The end of the first line is for More details, which opens below all the buttons. --%>
        <div
          id={@card <> "-actions"}
          class={[
            "flex flex-wrap items-center gap-2",
            @reads? && "desk:min-h-(--o-control-sm) desk:pr-32"
          ]}
        >
          <.button
            :if={@worker.session_id && !@in_thread}
            id={@card <> "-open"}
            navigate={@thread_path}
            size="sm"
            class={if @row?, do: "max-desk:hidden", else: "max-desk:flex-1"}
          >
            Open thread
          </.button>
          <.button
            :if={@line? and @worker[:peek?] == true}
            id={@card <> "-peek"}
            intent={:tertiary}
            phx-click="peek_linked_worker"
            phx-value-ticket={@worker.ref}
            size="sm"
            disabled={@worker.down}
            aria-describedby={@worker.down && @card <> "-down"}
            class="max-desk:flex-1"
          >
            Peek
          </.button>
          <.button
            :if={@worker.session_id && @row?}
            id={"peer-session-row-" <> Ontic.Fleet.Remote.key(@worker.instance, @worker.session_id)}
            intent={:tertiary}
            navigate={Ontic.Fleet.Remote.session_path(@worker.instance, @worker.session_id)}
            size="sm"
            class="max-desk:hidden"
          >
            Open session
          </.button>
          <.button
            :if={@ticket_path}
            id={@card <> "-ticket"}
            intent={:tertiary}
            navigate={@ticket_path}
            size="sm"
            class={["max-desk:flex-1", @row? && "max-desk:hidden"]}
          >
            Open ticket
          </.button>
          <.button
            :if={@acts? and @state in [:queued, :failed]}
            id={@card <> "-start-now"}
            size="sm"
            phx-click="remote_start_now"
            phx-value-instance={@worker.instance}
            phx-value-ticket={@worker.ref}
            disabled={@worker.down}
            aria-describedby={@worker.down && @card <> "-down"}
            class={!@row? && "max-desk:flex-1"}
          >
            <.icon name="hero-play-mini" class="size-4" />
            {if @state == :queued, do: "Start now anyway", else: "Retry"}
          </.button>
          <.button
            :if={@picked}
            id={@card <> "-retry"}
            size="sm"
            phx-click="retry"
            phx-target={@myself}
            disabled={@worker.down or @busy != nil}
            aria-describedby={@worker.down && @card <> "-down"}
          >
            <.icon name="hero-arrow-path-mini" class="size-4" /> Retry on {@picked.label}
          </.button>
          <.button
            :if={@acts? and @state == :ended_early and !@picked}
            id={@card <> "-retry"}
            size="sm"
            phx-click="remote_retry"
            phx-value-instance={@worker.instance}
            phx-value-ticket={@worker.ref}
            disabled={@worker.down}
            aria-describedby={@worker.down && @card <> "-down"}
            class={!@row? && "max-desk:flex-1"}
          >
            <.icon name="hero-arrow-path-mini" class="size-4" /> Retry
          </.button>
          <.diagnose
            :if={@acts? and @state in [:failed, :ended_early]}
            id={@card <> "-diagnose"}
            failure={@failure}
            intent={:tertiary}
            class={!@row? && "max-desk:flex-1"}
          />
          <.button
            :if={
              @acts? and (@state == :ended_early or (@worker[:failure] && @worker.failure.dismiss?))
            }
            id={@card <> "-dismiss"}
            intent={:tertiary}
            size="sm"
            phx-click="remote_dismiss"
            phx-value-instance={@worker.instance}
            phx-value-ticket={@worker.ref}
            disabled={@worker.down}
            aria-describedby={@worker.down && @card <> "-down"}
            class={!@row? && "max-desk:flex-1"}
          >
            <.icon name="hero-x-mark-mini" class="size-4" /> Dismiss
          </.button>
          <.button
            :if={@acts? and @live?}
            id={@card <> "-stop"}
            intent={:tertiary}
            size="sm"
            phx-click="remote_stop"
            phx-value-instance={@worker.instance}
            phx-value-ticket={@worker.ref}
            disabled={@worker.down}
            aria-describedby={@worker.down && @card <> "-down"}
            class={!@row? && "max-desk:flex-1"}
          >
            <.icon name="hero-stop-mini" class="size-4" /> Stop
          </.button>
        </div>
        <details
          :if={@reads?}
          id={@card <> "-more"}
          phx-mounted={JS.ignore_attributes("open")}
          class={["group/more max-desk:mt-2", @row? && "max-desk:hidden"]}
        >
          <summary
            phx-click="more"
            phx-target={@myself}
            class="flex min-h-(--o-control-sm) max-desk:min-h-(--o-hit) cursor-pointer list-none items-center justify-end gap-1 text-meta font-medium text-ink-2 hover:text-ink desk:absolute desk:top-0 desk:right-0 [&::-webkit-details-marker]:hidden"
          >
            More details
            <.icon
              name="hero-chevron-down-micro"
              class="size-3.5 transition-transform duration-(--o-dur-fast) group-open/more:rotate-180"
            />
          </summary>
          <p
            :if={note = note(assigns)}
            id={@card <> "-details-note"}
            class="mt-2 text-meta text-graphite"
          >
            {note}
          </p>
          <dl
            :if={@read}
            id={@card <> "-details"}
            class="mt-2 grid gap-1 rounded-md bg-well px-3 py-2.5 text-meta"
          >
            <div
              :for={{term, value} <- WorkerComponents.details(@read.facts, DateTime.utc_now())}
              class="flex gap-4"
            >
              <dt class="w-24 shrink-0 text-graphite">{term}</dt>
              <dd class="min-w-0 wrap-anywhere text-ink">
                <.link
                  :if={term == "PR" and @worker.watch != nil}
                  href={PrWatchView.pr_href(@worker.watch)}
                  class="inline-flex items-center underline max-desk:min-h-(--o-hit) max-desk:min-w-(--o-hit)"
                >
                  {value}
                </.link>
                <span :if={term != "PR" or @worker.watch == nil}>{value}</span>
              </dd>
            </div>
          </dl>
          <div
            :if={@read && (@pr_action || @worker.watch)}
            class="mt-2 flex flex-wrap items-center justify-end gap-2"
          >
            <.button
              :if={@worker.watch}
              id={@card <> "-pr-details"}
              size="sm"
              intent={:tertiary}
              navigate={"/prs?item=" <> @worker.watch.id}
            >
              <.icon name="hero-code-bracket-square-mini" class="size-4" /> PR details
            </.button>
            <.button
              :if={@pr_action == :watch}
              id={@card <> "-pr-watch"}
              size="sm"
              class="max-desk:flex-1"
              phx-click="watch_pr"
              phx-target={@myself}
              disabled={@worker.down or @busy != nil}
            >
              <.icon name="hero-eye-mini" class="size-4" /> Watch PR {"##{@worker.pr_number}"}
            </.button>
            <.button
              :if={@pr_action == :unwatch}
              id={@card <> "-pr-unwatch"}
              aria-label={"Stop watching PR ##{@worker.pr_number}"}
              size="sm"
              class="max-desk:flex-1"
              phx-click="unwatch_pr"
              phx-target={@myself}
              disabled={@worker.down or @busy != nil}
            >
              <.icon name="hero-eye-slash-mini" class="size-4" /> Stop watching
            </.button>
          </div>
        </details>
      </div>
    </div>
    """
  end
end
