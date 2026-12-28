defmodule OnticWeb.ProjectLive.Acceptance do
  @moduledoc """
  The Acceptance row of the Handover tab (ontic.evals.acceptance_rows), a
  live component inside step 6, `#hs-acceptance`. No new route.

  `#acceptance` wraps the step's body in every state, so a link to
  `#acceptance` lands on step 6 even while it waits. With no question
  saved it reads "Save your questions first." With some, it says what
  makes the result better, such as "Best once the backfill finishes and
  you review its digest." (ontic.handover.acceptance_waits), and
  `#acceptance-runs` holds one row per harness, `#run-claude`, `#run-codex`,
  `#run-antigravity` and `#run-grok`, each in one state for that harness's
  latest acceptance run: not run (with Run on <harness>, or the reason it
  cannot run yet), running ("Question k of N"), failed with its reason and
  Retry, or done with its count of Right or passing answers. Run and Retry
  call `Ontic.Evals.run/3`. A running run whose eval session has ended, as
  after a restart, is marked failed as the row loads (`Ontic.Evals.reconcile!/1`).

  A run's answers render under its row in question order
  (ontic.evals.answers_inline): the text read from harness storage through
  the session reader's history (read again a few times while storage has
  not written the latest answer yet), a chip per cited ref, a "not served" chip
  per unserved ref and an "Unknown fact f-..." chip per unknown ref. They
  are table rows on a desk and cards on the phone, with Wrong and Right at
  44 px on the right edge, where Approve sits on sign-off objects. Marks go
  through `Ontic.Evals.mark/3`.

  The rehearsal (`#rehearsal`) shows the same rows for the 3 rehearsal
  questions once they are saved, apart from the acceptance rows.

  The tab changes the revision after a committed change reaches the project,
  so each answer and state change shows without a page reload.
  """
  use OnticWeb, :live_component

  import OnticWeb.HandoverComponents, only: [hs_step: 1, hs_lamp: 1]
  import OnticWeb.ShellComponents, only: [lamp: 1]

  alias Ontic.{Evals, Harness, Repo, Stamp}
  alias Ontic.Evals.{Answer, Run}
  alias Ontic.Sessions.Session
  alias OnticWeb.{FactComponents, SessionComponents, ThreadComponents}
  alias OnticWeb.ProjectLive.Facts
  alias OnticWeb.ThreadLive.Thread

  import Ecto.Query, only: [from: 2]

  require Logger

  # Harness storage can trail a turn's end: a session whose latest answer
  # is not in it yet is read again this long after, at most this many times
  # for that turn.
  @reread_ms 2_000
  @rereads 5

  @impl Phoenix.LiveComponent
  def mount(socket) do
    {:ok,
     assign(socket,
       texts: %{},
       read: %{},
       reading: %{},
       rereads: %{},
       waits: %{},
       open: MapSet.new(),
       shut: MapSet.new()
     )}
  end

  @impl Phoenix.LiveComponent
  def update(%{revision: revision} = assigns, %{assigns: %{revision: revision}} = socket),
    do: {:ok, assign(socket, assigns)}

  def update(%{reread: id}, socket) do
    socket = assign(socket, waits: Map.delete(socket.assigns.waits, id))
    {:ok, read_open_texts(socket)}
  end

  def update(assigns, socket), do: {:ok, socket |> assign(assigns) |> load()}

  ## Loading

  defp load(%{assigns: %{project: project}} = socket) do
    ready? = socket.assigns.saved? and socket.assigns.reviewed?
    acceptance = reconciled(Evals.latest(project, :acceptance))
    rehearsal_questions = Evals.questions(project, :rehearsal)

    rehearsal =
      if rehearsal_questions == [],
        do: %{},
        else: reconciled(Evals.latest(project, :rehearsal))

    runs = Map.values(acceptance) ++ Map.values(rehearsal)
    answers = Evals.answers(Enum.map(runs, & &1.id))
    all = List.flatten(Map.values(answers))

    acceptance_questions = Evals.questions(project, :acceptance)
    questions = Map.new(acceptance_questions ++ rehearsal_questions, &{&1.id, &1})

    refs =
      Enum.flat_map(all, &(&1.cited_refs ++ &1.unserved_refs ++ &1.unknown_refs)) ++
        text_refs(socket.assigns.texts)

    socket
    |> assign(
      ready?: ready?,
      acceptance: acceptance,
      rehearsal: rehearsal,
      rehearsal_questions: rehearsal_questions,
      answers: answers,
      questions: questions,
      facts: Thread.project_facts(Enum.uniq(refs), project),
      sources: sources(Enum.flat_map(all, & &1.missing_source_ids), project),
      readiness: readiness(project, acceptance_questions, rehearsal_questions),
      verdict: if(ready?, do: Evals.verdict(project)),
      slide?: ready? and Evals.slide?(project),
      acceptance_total: length(acceptance_questions),
      waiting: waiting(acceptance, answers)
    )
    |> read_open_texts()
  end

  # A run still running whose eval session ended, as Recovery leaves one
  # after a restart, reads failed with its Retry now, not when Oban's
  # Lifeline gives its job a second attempt (ontic.evals.failed_run_retry).
  defp reconciled(runs),
    do: Map.new(runs, fn {harness, run} -> {harness, Evals.reconcile!(run)} end)

  defp readiness(project, acceptance, rehearsal) do
    sets =
      [
        acceptance != [] && {:acceptance, acceptance},
        rehearsal != [] && {:rehearsal, rehearsal}
      ]
      |> Enum.filter(& &1)
      |> Map.new()

    if sets == %{}, do: %{}, else: Evals.ready_matrix(project, sets)
  end

  defp read_open_texts(socket) do
    %{acceptance: acceptance, rehearsal: rehearsal, open: open, shut: shut, answers: answers} =
      socket.assigns

    visible =
      for {harness, run} <- Enum.concat(acceptance, rehearsal),
          open?(run, harness, open, shut),
          answer <- Map.get(answers, run.id, []),
          do: answer

    read_texts(socket, visible)
  end

  # The Claude acceptance run's answers that wait for the owner's mark.
  defp waiting(acceptance, answers) do
    case acceptance[:claude] do
      %Run{status: :done, id: id} ->
        Enum.count(Map.get(answers, id, []), &(not Answer.marked?(&1)))

      _ ->
        0
    end
  end

  defp sources([], _project), do: %{}

  defp sources(ids, project) do
    from(s in Facts.visible_sources(project), where: s.id in ^Enum.uniq(ids))
    |> Repo.all()
    |> Map.new(&{&1.id, Facts.source_label(&1)})
  end

  # Each session's answer texts come from harness storage, read beside the
  # page. `read` holds each session's latest turn whose text came back,
  # `reading` the turn a read in flight wants and `waits` the turn a
  # reread timer will ask for, so a reload asks again only for an answer the
  # page has not shown yet and never ahead of a reread's delay.
  defp read_texts(socket, answers) do
    needed =
      answers
      |> Enum.group_by(& &1.session_id, & &1.turn)
      |> Map.new(fn {id, turns} -> {id, Enum.max(turns)} end)

    Enum.reduce(needed, socket, fn {id, turn}, socket ->
      %{read: read, reading: reading, waits: waits} = socket.assigns

      if Enum.any?([read, reading, waits], &(Map.get(&1, id, 0) >= turn)) do
        socket
      else
        socket
        |> assign(reading: Map.put(reading, id, turn))
        |> start_async({:texts, id}, fn -> {turn, texts(id)} end)
      end
    end)
  end

  defp texts(session_id) do
    with %Session{harness: harness, pointer: pointer} <- Repo.get(Session, session_id),
         {:ok, messages} <- history(Harness.module(harness), pointer) do
      {:ok,
       Map.new(SessionComponents.turns(messages), fn turn ->
         {turn.seq,
          turn.replies |> Enum.map(& &1.text) |> Enum.reject(&(&1 == "")) |> Enum.join("\n\n")}
       end)}
    else
      nil -> {:error, :gone}
      {:error, reason} -> {:error, reason}
    end
  end

  # A harness module with no history reader answers :no_reader rather than
  # crashing the read.
  defp history(module, pointer) do
    if Code.ensure_loaded?(module) and function_exported?(module, :history, 1),
      do: module.history(pointer),
      else: {:error, :no_reader}
  end

  @impl Phoenix.LiveComponent
  def handle_async({:texts, id}, {:ok, {turn, result}}, socket),
    do: {:noreply, socket |> read_done(id) |> got(id, turn, result)}

  def handle_async({:texts, id}, {:exit, reason}, socket) do
    turn = Map.get(socket.assigns.reading, id, 0)
    {:noreply, socket |> read_done(id) |> got(id, turn, {:error, reason})}
  end

  defp read_done(socket, id), do: assign(socket, reading: Map.delete(socket.assigns.reading, id))

  # A read that holds the turn it wanted moves `read` on. One that lacks it,
  # or failed, keeps what the page shows and reads again shortly, so storage
  # that trails the turn's end never leaves an answer blank. Nothing to read
  # (a session gone, a harness with no reader) is final at once.
  defp got(socket, id, turn, {:ok, turns}) do
    if Map.get(turns, turn, "") != "",
      do: socket |> settle(id, turn, turns) |> refacts(),
      else: socket |> again(id, turn, {:ok, turns}) |> refacts()
  end

  defp got(socket, id, turn, {:error, reason}) when reason in [:gone, :no_reader],
    do: settle(socket, id, turn, {:error, reason})

  defp got(socket, id, turn, {:error, reason}), do: again(socket, id, turn, {:error, reason})

  defp settle(socket, id, turn, value) do
    assign(socket,
      texts: Map.put(socket.assigns.texts, id, value),
      read: Map.put(socket.assigns.read, id, turn),
      rereads: Map.delete(socket.assigns.rereads, id)
    )
  end

  # The tries count per turn, so a newer turn starts again from none.
  defp again(socket, id, turn, result) do
    tries =
      case socket.assigns.rereads do
        %{^id => {^turn, tries}} -> tries
        _other -> 0
      end

    if tries < @rereads do
      turns =
        case result do
          {:ok, turns} -> turns
          {:error, _reason} -> turns_of(Map.get(socket.assigns.texts, id))
        end

      socket
      |> wait(id, turn)
      |> assign(
        texts: Map.put(socket.assigns.texts, id, {:reading, turns}),
        rereads: Map.put(socket.assigns.rereads, id, {turn, tries + 1})
      )
    else
      value = with {:ok, turns} <- result, do: turns
      settle(socket, id, turn, value)
    end
  end

  # One reread timer per session: a session that already waits on one moves
  # it to the newer turn rather than starting a second.
  defp wait(socket, id, turn) do
    waits = socket.assigns.waits

    unless Map.has_key?(waits, id),
      do: send_update_after(socket.assigns.myself, %{reread: id}, @reread_ms)

    assign(socket, waits: Map.put(waits, id, turn))
  end

  defp turns_of(%{} = turns), do: turns
  defp turns_of({:reading, turns}), do: turns
  defp turns_of(_none_or_error), do: %{}

  defp text_refs(texts) do
    Enum.flat_map(texts, fn {_id, value} ->
      value |> turns_of() |> Map.values() |> Enum.flat_map(&Ontic.Turns.cited/1)
    end)
  end

  # The texts' own markers get chips too.
  defp refacts(socket) do
    refs = text_refs(socket.assigns.texts)

    missing = Enum.reject(Enum.uniq(refs), &Map.has_key?(socket.assigns.facts, &1))

    if missing == [],
      do: socket,
      else:
        assign(socket,
          facts:
            Map.merge(socket.assigns.facts, Thread.project_facts(missing, socket.assigns.project))
        )
  end

  ## Events

  @impl Phoenix.LiveComponent
  def handle_event("acc-run", %{"harness" => h, "set" => s}, socket) do
    with harness when not is_nil(harness) <- harness(h),
         set when not is_nil(set) <- set(s) do
      case Evals.run(socket.assigns.project, harness, set: set) do
        {:ok, run} ->
          {:noreply,
           socket
           |> put_flash(:info, "Asking #{Run.total(run)} questions on #{harness_text(harness)}.")
           |> assign(open: MapSet.put(socket.assigns.open, run.id))
           |> load()}

        {:error, {:refused, why}} ->
          {:noreply, socket |> put_flash(:error, sentence(why)) |> load()}

        {:error, reason} ->
          Logger.warning("acceptance: the #{harness} run did not start: #{inspect(reason)}")

          {:noreply,
           put_flash(socket, :error, "The #{harness_text(harness)} run did not start. Try again.")}
      end
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("acc-mark", %{"answer" => id, "mark" => mark}, socket)
      when mark in ["right", "wrong"] do
    case Evals.mark(:owner, id, if(mark == "right", do: :right, else: :wrong)) do
      {:ok, _answer} ->
        {:noreply, load(socket)}

      {:error, reason} ->
        Logger.warning("acceptance: marking answer #{id} failed: #{inspect(reason)}")
        {:noreply, put_flash(socket, :error, "Your Right or Wrong mark did not save. Try again.")}
    end
  end

  def handle_event("acc-toggle", %{"run" => id, "open" => open}, socket) do
    {open_set, shut_set} =
      if open == "true",
        do: {MapSet.put(socket.assigns.open, id), MapSet.delete(socket.assigns.shut, id)},
        else: {MapSet.delete(socket.assigns.open, id), MapSet.put(socket.assigns.shut, id)}

    {:noreply, socket |> assign(open: open_set, shut: shut_set) |> read_open_texts()}
  end

  defp harness(name), do: Enum.find(Run.harnesses(), &(Atom.to_string(&1) == name))
  defp set(name), do: Enum.find([:acceptance, :rehearsal], &(Atom.to_string(&1) == name))

  ## Render

  @impl Phoenix.LiveComponent
  def render(assigns) do
    assigns = assign(assigns, step: step(assigns))

    ~H"""
    <div id={@id} class="contents">
      <.hs_step id="hs-acceptance" n={6} title="Acceptance" state={@step.state} target={@target}>
        <:lamp>
          <%= case @step.lamp do %>
            <% {:live, word} -> %>
              <.lamp id="hs-acceptance-lamp" kind="live">{word}</.lamp>
            <% {:turn, word} -> %>
              <.lamp id="hs-acceptance-lamp" kind="turn">{word}</.lamp>
            <% {:passed, word} -> %>
              <.lamp id="hs-acceptance-lamp" kind="done">{word}</.lamp>
            <% lamp -> %>
              <.hs_lamp id="hs-acceptance-lamp" lamp={lamp} />
          <% end %>
        </:lamp>
        <div id="acceptance" class="scroll-mt-24">
          <%= cond do %>
            <% @acceptance_total == 0 -> %>
              <p id="acceptance-waits" class="text-body-sm text-graphite">
                Save your questions first.
              </p>
            <% true -> %>
              <p :if={not @ready?} id="acceptance-waits" class="mb-2 text-body-sm text-graphite">
                {if(@saved?,
                  do:
                    "Best once the backfill finishes and you review its digest. You can run it now too.",
                  else: "Best with all your questions saved. You can run the ones you have now too."
                )}
              </p>
              <p class="mb-3 max-w-prose text-body-sm text-ink-2">
                <%= if @lead_name do %>
                  Each run asks {@lead_name} your questions in a new read-only session, so your chat with {@lead_name} stays as it is.
                <% else %>
                  Each run asks the lead agent your questions in a new read-only session.
                <% end %>
                You grade the Claude answers. Codex, Antigravity and Grok pass a question when they cite every source you accepted for it.
              </p>
              <div id="acceptance-runs" class="grid gap-3">
                <.run_row
                  :for={harness <- Run.harnesses()}
                  id={"run-#{harness}"}
                  set={:acceptance}
                  total={@acceptance_total}
                  harness={harness}
                  run={@acceptance[harness]}
                  readiness={@readiness[{:acceptance, harness}]}
                  answers={answers_of(@answers, @acceptance[harness])}
                  open={open?(@acceptance[harness], harness, @open, @shut)}
                  questions={@questions}
                  facts={@facts}
                  sources={@sources}
                  texts={@texts}
                  myself={@myself}
                />
              </div>
              <.verdict verdict={@verdict} slide?={@slide?} />
          <% end %>
        </div>
        <section
          :if={@rehearsal_questions != []}
          id="rehearsal"
          class="mt-5 scroll-mt-24 border-t border-line pt-4"
        >
          <h3 class="text-body-sm font-semibold text-ink">Rehearsal</h3>
          <p class="mt-0.5 mb-3 max-w-prose text-meta text-graphite">
            {length(@rehearsal_questions)} practice questions an agent wrote from bw tickets. Rehearse them first to check
            that a run works end to end before you run your own questions. They don't count toward acceptance.
          </p>
          <div class="grid gap-3">
            <.run_row
              :for={harness <- Run.harnesses()}
              id={"rehearse-#{harness}"}
              set={:rehearsal}
              total={length(@rehearsal_questions)}
              harness={harness}
              run={@rehearsal[harness]}
              readiness={@readiness[{:rehearsal, harness}]}
              answers={answers_of(@answers, @rehearsal[harness])}
              open={open?(@rehearsal[harness], harness, @open, @shut)}
              questions={@questions}
              facts={@facts}
              sources={@sources}
              texts={@texts}
              myself={@myself}
            />
          </div>
        </section>
      </.hs_step>
    </div>
    """
  end

  defp answers_of(_answers, nil), do: []
  defp answers_of(answers, %Run{id: id}), do: Map.get(answers, id, [])

  # A run's answers open by default while it runs, and on Claude while any
  # answer waits for the owner's mark; their toggle wins either way.
  defp open?(nil, _harness, _open, _shut), do: false

  defp open?(%Run{id: id} = run, harness, open, shut) do
    cond do
      MapSet.member?(open, id) -> true
      MapSet.member?(shut, id) -> false
      run.status == :running -> true
      true -> harness == :claude and run.status == :done
    end
  end

  defp step(%{ready?: false, acceptance: runs}) when runs == %{},
    do: %{state: :waiting, lamp: {:quiet, "Not yet"}}

  defp step(assigns) do
    runs = Map.values(assigns.acceptance)

    cond do
      Enum.any?(runs, &(&1.status == :running)) ->
        %{state: :active, lamp: {:live, "Running"}}

      assigns.waiting > 0 ->
        %{state: :call, lamp: {:turn, "#{assigns.waiting} to grade"}}

      match?({:pass, _}, assigns.verdict) ->
        %{state: :active, lamp: {:passed, "Passes"}}

      runs == [] ->
        %{state: :call, lamp: {:quiet, "Not run"}}

      true ->
        %{state: :active, lamp: {:quiet, "Not passing"}}
    end
  end

  attr :verdict, :any, required: true
  attr :slide?, :boolean, default: false

  defp verdict(assigns) do
    ~H"""
    <p
      :if={@verdict}
      id="acceptance-verdict"
      class="mt-3 flex items-start gap-2 rounded-lg bg-well px-3 py-2.5 text-body-sm text-ink-2"
    >
      <.icon
        name={
          if(match?({:pass, _}, @verdict),
            do: "hero-check-circle-mini",
            else: "hero-minus-circle-mini"
          )
        }
        class={[
          "mt-0.5 size-4 shrink-0",
          if(match?({:pass, _}, @verdict), do: "text-live", else: "text-icon")
        ]}
      />
      <span>{verdict_words(@verdict, @slide?)}</span>
    </p>
    """
  end

  defp verdict_words({:pass, _}, false),
    do:
      "Acceptance passes. Every Claude answer is marked Right with a citation, and the other harnesses pass every question."

  defp verdict_words({:pass, _}, true),
    do:
      "Acceptance passes. Every Claude answer is marked Right with a citation, and Codex and Antigravity pass every question. Grok has a recorded slide."

  defp verdict_words({:fail, failures}, _slide?),
    do: "Not passing yet. #{verdict_line(failures)}"

  @doc """
  How the verdict's failures read, one sentence per harness: "Claude has no
  passing answer to questions 3 and 8. Codex has no finished run."
  """
  @spec verdict_line([{atom(), :no_run | pos_integer()}]) :: String.t()
  def verdict_line(failures) do
    failures
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.sort_by(fn {h, _} -> Enum.find_index(Run.harnesses(), &(&1 == h)) end)
    |> Enum.map_join(" ", fn
      {h, [:no_run]} ->
        "#{harness_text(h)} has no finished run."

      {h, positions} ->
        "#{harness_text(h)} has no passing answer to #{if length(positions) == 1, do: "question", else: "questions"} #{and_list(positions)}."
    end)
  end

  defp and_list([one]), do: "#{one}"
  defp and_list(many), do: Enum.join(Enum.drop(many, -1), ", ") <> " and #{List.last(many)}"

  # A refusal as a sentence, with one period at its end.
  defp sentence(why), do: String.trim_trailing(why, ".") <> "."

  ## A harness's row

  attr :id, :string, required: true
  attr :set, :atom, required: true
  attr :total, :integer, required: true, doc: "how many questions the set asks"
  attr :harness, :atom, required: true
  attr :run, :any, required: true
  attr :readiness, :any, required: true
  attr :answers, :list, required: true
  attr :open, :boolean, required: true
  attr :questions, :map, required: true
  attr :facts, :map, required: true
  attr :sources, :map, required: true
  attr :texts, :map, required: true
  attr :myself, :any, required: true

  defp run_row(assigns) do
    assigns =
      assign(assigns,
        name: harness_text(assigns.harness),
        state: state(assigns.run),
        count: count(assigns.harness, assigns.answers)
      )

    ~H"""
    <article
      id={@id}
      data-state={@state}
      class="rounded-lg border border-line bg-canvas"
    >
      <div class="flex flex-wrap items-center gap-x-3 gap-y-2 px-3 py-2.5">
        <span class="grid min-w-0 flex-1 gap-0.5">
          <.harness_name harness={@harness} class="text-body-sm" />
          <span id={@id <> "-line"} class="text-meta text-graphite">
            <%= case @state do %>
              <% :not_run -> %>
                {not_run_line(@readiness, @total)}
              <% :running -> %>
                Question {@run.asking || 1} of {Run.total(@run)}<span :if={@run.model}>. {@run.model} on <.profile_tag
                    profile={@run.profile}
                    domain={Ontic.Domains.domain_of({@harness, @run.profile})}
                  /></span>
              <% :failed -> %>
                {failed_line(@run)}{blocked_line(@readiness)}
              <% :done -> %>
                {done_line(@harness, @run, @answers, @count)}{blocked_line(@readiness)}
            <% end %>
          </span>
        </span>
        <span class="flex items-center gap-3 max-desk:basis-full max-desk:justify-between">
          <%= case @state do %>
            <% :not_run -> %>
              <.lamp id={@id <> "-lamp"} kind="quiet">Not run</.lamp>
            <% :running -> %>
              <.lamp id={@id <> "-lamp"} kind="live">Running</.lamp>
            <% :failed -> %>
              <.lamp id={@id <> "-lamp"} kind="stuck">Failed</.lamp>
            <% :done -> %>
              <.lamp id={@id <> "-lamp"} kind={done_kind(@harness, @answers)}>
                {done_word(@harness, @answers, @count)}
              </.lamp>
          <% end %>
          <.button
            :if={@state == :not_run}
            id={@id <> "-start"}
            size="sm"
            phx-click="acc-run"
            phx-value-harness={@harness}
            phx-value-set={@set}
            phx-target={@myself}
            disabled={match?({:refused, _}, @readiness)}
          >
            <.icon name="hero-play-mini" class="size-4" /> {run_word(@set)} on {@name}
          </.button>
          <.button
            :if={@state == :failed}
            id={@id <> "-retry"}
            size="sm"
            phx-click="acc-run"
            phx-value-harness={@harness}
            phx-value-set={@set}
            phx-target={@myself}
            disabled={match?({:refused, _}, @readiness)}
          >
            <.icon name="hero-arrow-path-mini" class="size-4" /> Retry
          </.button>
          <.diagnose
            :if={@state == :failed}
            id={@id <> "-diagnose"}
            failure={eval_failure(@run, @name, @set)}
          />
          <.button
            :if={@state == :done}
            id={@id <> "-again"}
            intent={:tertiary}
            size="sm"
            phx-click="acc-run"
            phx-value-harness={@harness}
            phx-value-set={@set}
            phx-target={@myself}
            disabled={match?({:refused, _}, @readiness)}
          >
            Run again
          </.button>
          <.link
            :if={@state == :running}
            navigate={"/sessions/" <> @run.session_id}
            id={@id <> "-session"}
            class="text-meta font-semibold text-graphite hover:text-ink max-desk:inline-flex max-desk:min-h-(--o-hit) max-desk:items-center"
          >
            Open session
          </.link>
        </span>
      </div>
      <%= if @answers != [] do %>
        <button
          id={@id <> "-toggle"}
          type="button"
          phx-click="acc-toggle"
          phx-value-run={@run.id}
          phx-value-open={to_string(not @open)}
          phx-target={@myself}
          aria-expanded={to_string(@open)}
          aria-controls={@id <> "-answers"}
          class="flex w-full cursor-pointer items-center gap-1.5 border-t border-line px-3 py-2 text-left text-meta font-semibold text-ink-2 hover:bg-hover hover:text-ink max-desk:min-h-(--o-hit)"
        >
          <.icon
            name="hero-chevron-right-mini"
            class={[
              "size-4 text-icon transition-transform duration-(--o-dur-fast)",
              @open && "rotate-90"
            ]}
          />
          {if(@open,
            do: "Hide the answers",
            else: "Show #{length(@answers)} #{plural(length(@answers), "answer")}"
          )}
        </button>
        <.answers
          :if={@open}
          id={@id <> "-answers"}
          prefix={@id}
          harness={@harness}
          answers={@answers}
          questions={@questions}
          facts={@facts}
          sources={@sources}
          texts={@texts}
          myself={@myself}
        />
      <% end %>
    </article>
    """
  end

  defp state(nil), do: :not_run
  defp state(%Run{status: status}), do: status

  defp count(:claude, answers), do: Enum.count(answers, &(&1.grade == :right))
  defp count(_harness, answers), do: Evals.passing(answers)

  defp run_word(:acceptance), do: "Run"
  defp run_word(:rehearsal), do: "Rehearse"

  defp not_run_line(:ok, total), do: "Ready to ask #{total} #{plural(total, "question")}."
  defp not_run_line({_advice_or_refused, why}, _total), do: sentence(why)
  defp not_run_line(_readiness, _total), do: ""

  # What to do before Retry or Run again, or why they are off.
  defp blocked_line({_advice_or_refused, why}), do: " " <> sentence(why)
  defp blocked_line(_readiness), do: ""

  # What a failed run's Diagnose sends.
  defp eval_failure(run, name, set) do
    %{
      what: "The #{set} eval run on #{name}",
      error: failed_line(run),
      at: run.finished_at || run.updated_at,
      records: [
        {"eval run", run.id},
        {"session", run.session_id},
        {"failure reason", run.failure_reason}
      ],
      modules: ["Ontic.Evals.Runner", "Ontic.Jobs.EvalRun"]
    }
  end

  defp failed_line(run, hint \\ nil) do
    hint = hint || why_line(run.failure_reason)
    at = run.stopped_at || run.asking || 1
    reset = if run.reset_at, do: " Resets #{Stamp.at(run.reset_at)}.", else: ""
    kept = if at > 1, do: " Its earlier answers are kept.", else: ""

    "#{reason_text(run.failure_reason)} at question #{at} of #{Run.total(run)}.#{hint}#{reset}#{kept}"
  end

  # An unlisted reason stays out of the line; Diagnose reads it.
  defp why_line(reason)
       when reason in [nil, "quota", "login_expired", "crashed", "hung", "host_restarted"] or
              reason in ["ended_by_owner", "error"],
       do: ""

  defp why_line(_reason), do: " Diagnose can find out why."

  @doc "How a failed run's reason reads."
  @spec reason_text(String.t() | nil) :: String.t()
  def reason_text("quota"), do: "Quota ran out"
  def reason_text("login_expired"), do: "The login expired"
  def reason_text("crashed"), do: "The harness crashed"
  def reason_text("hung"), do: "It stopped answering"
  def reason_text("host_restarted"), do: "Ontic restarted"

  def reason_text("ended_by_owner"), do: "You ended its session"

  def reason_text("error"), do: "It failed"
  def reason_text(nil), do: "It failed"
  def reason_text(_other), do: "It stopped"

  defp done_line(:claude, run, answers, right) do
    marked = Enum.count(answers, &Answer.marked?/1)
    left = length(answers) - marked
    time = Stamp.stamp(run.finished_at || run.updated_at)

    cond do
      marked == 0 -> "Finished #{time}."
      left > 0 -> "Finished #{time}. #{right} of #{marked} graded answers are right."
      true -> "Finished #{time}. #{right} of #{length(answers)} answers are right."
    end
  end

  defp done_line(_harness, run, _answers, _passing),
    do: "Finished #{Stamp.stamp(run.finished_at || run.updated_at)}."

  defp done_word(:claude, answers, right) do
    left = Enum.count(answers, &(not Answer.marked?(&1)))
    if left > 0, do: "#{left} to grade", else: "#{right} right"
  end

  defp done_word(_harness, answers, passing), do: "#{passing} of #{length(answers)} pass"

  # A Claude run with answers left to mark waits on the owner.
  defp done_kind(:claude, answers),
    do: if(Enum.all?(answers, &Answer.marked?/1), do: "done", else: "turn")

  defp done_kind(_harness, _answers), do: "done"

  defp plural(1, word), do: word
  defp plural(_n, word), do: word <> "s"

  ## Answers

  attr :id, :string, required: true
  attr :prefix, :string, required: true
  attr :harness, :atom, required: true
  attr :answers, :list, required: true
  attr :questions, :map, required: true
  attr :facts, :map, required: true
  attr :sources, :map, required: true
  attr :texts, :map, required: true
  attr :myself, :any, required: true

  defp answers(assigns) do
    ~H"""
    <table id={@id} class="w-full border-t border-line text-left max-desk:block max-desk:border-t-0">
      <thead class="max-desk:hidden">
        <tr class="text-caption font-semibold tracking-snug text-graphite">
          <th scope="col" class="w-10 px-3 py-2 text-right">#</th>
          <th scope="col" class="px-3 py-2">
            <span class="flex justify-between gap-3">
              <span>Question and answer</span>
              <span>Grade</span>
            </span>
          </th>
        </tr>
      </thead>
      <tbody class="max-desk:grid max-desk:gap-2.5 max-desk:p-2.5">
        <.answer_row
          :for={a <- @answers}
          id={"#{@prefix}-answer-#{a.position}"}
          harness={@harness}
          answer={a}
          question={question_text(@questions, a)}
          text={text(@texts, a)}
          facts={@facts}
          sources={@sources}
          myself={@myself}
        />
      </tbody>
    </table>
    """
  end

  attr :id, :string, required: true
  attr :harness, :atom, required: true
  attr :answer, Answer, required: true
  attr :question, :string, required: true
  attr :text, :any, required: true
  attr :facts, :map, required: true
  attr :sources, :map, required: true
  attr :myself, :any, required: true

  # The question with Wrong and Right on its line (last on the phone card),
  # then the answer text with its markers as chips. Below the text, chips
  # for what the text does not show inline: a cited ref absent from it, an
  # unknown ref, and every unserved ref with "not served".
  defp answer_row(assigns) do
    inline = inline_refs(assigns.text)
    a = assigns.answer

    assigns =
      assign(assigns,
        cited: a.cited_refs -- inline,
        unknown: a.unknown_refs -- inline,
        unserved: a.unserved_refs
      )

    ~H"""
    <tr
      id={@id}
      data-grade={@answer.grade}
      class="border-t border-line align-top max-desk:block max-desk:rounded-lg max-desk:border max-desk:bg-raised max-desk:p-3"
    >
      <td class="px-3 py-3 text-right text-meta font-semibold text-graphite tabular-nums max-desk:hidden">
        {@answer.position}
      </td>
      <td class="min-w-0 px-3 py-3 max-desk:block max-desk:p-0">
        <div class="flex flex-wrap items-start gap-x-4 gap-y-2">
          <p class="min-w-0 flex-1 text-body-sm font-semibold text-ink">
            <span class="mr-1.5 text-graphite tabular-nums desk:hidden">{@answer.position}</span>{@question}
          </p>
          <.segmented
            id={@id <> "-grade"}
            label="Grade"
            value={Answer.marked?(@answer) && @answer.grade}
            options={grades()}
            name="mark"
            on_pick="acc-mark"
            phx-value-answer={@answer.id}
            phx-target={@myself}
            class="shrink-0 max-desk:order-last max-desk:ml-auto"
          />
          <div class="basis-full text-body-sm text-ink-2 wrap-anywhere">
            <.answer_text id={@id <> "-text"} text={@text} facts={@facts} />
          </div>
          <div
            :if={@cited != [] or @unserved != [] or @unknown != []}
            id={@id <> "-chips"}
            class="flex basis-full flex-wrap items-center gap-1.5"
          >
            <FactComponents.chip
              :for={ref <- @cited}
              id={"#{@id}-cited-#{ref}"}
              ref={ref}
              fact={@facts[ref] && @facts[ref].fact}
              href={@facts[ref] && @facts[ref].href}
              label={ThreadComponents.prose_label(@facts[ref])}
            />
            <span
              :for={ref <- @unserved}
              id={"#{@id}-unserved-#{ref}"}
              data-chip="unserved"
              class="inline-flex items-center gap-1 rounded-sm bg-stuck-wash pr-2 text-meta font-medium text-stuck-ink"
            >
              <FactComponents.chip
                ref={ref}
                id={"#{@id}-unserved-#{ref}-chip"}
                fact={@facts[ref] && @facts[ref].fact}
                href={@facts[ref] && @facts[ref].href}
                label={ThreadComponents.prose_label(@facts[ref])}
              /> not looked up
            </span>
            <FactComponents.chip
              :for={ref <- @unknown}
              id={"#{@id}-unknown-#{ref}"}
              ref={ref}
              fact={nil}
            />
          </div>
          <.grader :if={@harness != :claude} answer={@answer} sources={@sources} facts={@facts} />
        </div>
      </td>
    </tr>
    """
  end

  defp inline_refs({:ok, text}), do: Ontic.Turns.cited(text)
  defp inline_refs(_text), do: []

  defp question_text(questions, %Answer{question_id: id}) do
    case questions[id] do
      nil -> "This question was removed."
      q -> q.text
    end
  end

  attr :id, :string, required: true
  attr :text, :any, required: true
  attr :facts, :map, required: true

  # message_text needs a whitespace-pre-wrap parent with nothing else in it.
  defp answer_text(assigns) do
    ~H"""
    <%= case @text do %>
      <% {:ok, text} -> %>
        <span class="whitespace-pre-wrap" phx-no-format><ThreadComponents.message_text id={@id} text={text} facts={@facts} /></span>
      <% none -> %>
        <span id={@id} class="text-graphite">
          {no_text(none)}{if match?({:error, why} when why not in [:gone, :no_reader], none),
            do: " Reload the page to try again."}
        </span>
    <% end %>
    """
  end

  defp text(texts, %Answer{session_id: id, turn: turn}) do
    case Map.get(texts, id) do
      nil -> :loading
      {:error, reason} -> {:error, reason}
      {:reading, turns} -> text_of(turns, turn, :loading)
      %{} = turns -> text_of(turns, turn, :none)
    end
  end

  defp text_of(turns, turn, blank),
    do: if(Map.get(turns, turn, "") == "", do: blank, else: {:ok, turns[turn]})

  attr :answer, Answer, required: true
  attr :sources, :map, required: true
  attr :facts, :map, default: %{}

  defp grader(assigns) do
    ~H"""
    <span class="grid min-w-0 basis-full gap-0.5 text-meta">
      <span class="flex items-center gap-1.5">
        <%= case @answer.grader_grade do %>
          <% :pass -> %>
            <.lamp kind="done">Grader: pass</.lamp>
          <% :fail -> %>
            <.lamp kind="stuck">Grader: fail</.lamp>
          <% nil -> %>
            <.lamp kind="quiet">Not graded</.lamp>
        <% end %>
        <span :if={Answer.marked?(@answer)} class="text-graphite">
          You marked it {if(@answer.grade == :right, do: "Right", else: "Wrong")}.
        </span>
      </span>
      <span :if={@answer.grader_reason == "no_accepted_sources"} class="text-graphite">
        No accepted sources for this question yet. Mark its Claude answer Right to accept the sources it cites.
      </span>
      <span :if={@answer.missing_source_ids != []} class="text-graphite">
        Missing {Enum.map_join(@answer.missing_source_ids, ", ", &(@sources[&1] || "a source"))}.
      </span>
      <span :if={@answer.unserved_refs != [] and @answer.grader_grade == :fail} class="text-graphite">
        Cites {@answer.unserved_refs
        |> Enum.map(&(ThreadComponents.prose_label(@facts[&1]) || &1))
        |> and_list()} without looking {if length(@answer.unserved_refs) == 1,
          do: "it",
          else: "them"} up for this answer.
      </span>
    </span>
    """
  end

  ## For a linked machine

  # Each session's answers are read from harness storage beside the others, and one that takes
  # longer is told as still being read.
  @report_ms 4_000

  @doc """
  The acceptance runs of `project` as the Handover tab on a linked machine draws them
  (ontic.web.project.req.linked_handover): plain data, each line worded as on the tab here.
  Without the rehearsal.
  """
  @spec report(Ontic.Projects.Project.t()) :: map()
  def report(project) do
    questions = Evals.questions(project, :acceptance)
    runs = reconciled(Evals.latest(project, :acceptance))
    answers = Evals.answers(for {_harness, run} <- runs, do: run.id)
    all = answers |> Map.values() |> List.flatten()
    texts = report_texts(all)
    readiness = readiness(project, questions, [])
    ready? = readiness[{:acceptance, :claude}] == :ok

    refs = Enum.flat_map(all, &(&1.cited_refs ++ &1.unserved_refs)) ++ text_refs(texts)
    facts = Thread.project_facts(Enum.uniq(refs), project)

    step =
      step(%{
        ready?: ready?,
        acceptance: runs,
        waiting: waiting(runs, answers),
        verdict: if(ready?, do: Evals.verdict(project))
      })

    seen = %{
      questions: Map.new(questions, &{&1.id, &1}),
      texts: texts,
      facts: facts,
      sources: sources(Enum.flat_map(all, & &1.missing_source_ids), project)
    }

    %{
      "state" => step.state,
      "lamp" => Tuple.to_list(step.lamp),
      "verdict" => if(ready?, do: verdict_words(Evals.verdict(project), Evals.slide?(project))),
      "facts" =>
        for(
          {ref, fact} <- facts,
          label = ThreadComponents.prose_label(fact),
          into: %{},
          do: {ref, label}
        ),
      "runs" =>
        if(questions == [],
          do: [],
          else:
            for harness <- Run.harnesses() do
              run = runs[harness]
              found = answers_of(answers, run)

              harness
              |> report_run(run, found, readiness[{:acceptance, harness}], length(questions))
              |> Map.put("answers", Enum.map(found, &report_answer(&1, harness, seen)))
            end
        )
    }
  end

  defp report_texts(answers) do
    ids = answers |> Enum.map(& &1.session_id) |> Enum.uniq()

    ids
    |> Task.async_stream(&texts/1, timeout: @report_ms, on_timeout: :kill_task)
    |> Enum.zip(ids)
    |> Map.new(fn
      {{:ok, {:ok, turns}}, id} -> {id, turns}
      {{:ok, {:error, why}}, id} -> {id, {:error, why}}
      {{:exit, _slow}, id} -> {id, {:reading, %{}}}
    end)
  end

  defp report_run(harness, run, answers, readiness, total) do
    count = count(harness, answers)

    {line, kind, word, start} =
      case state(run) do
        :not_run ->
          {not_run_line(readiness, total), "quiet", "Not run", "Run"}

        :running ->
          {"Question #{run.asking || 1} of #{Run.total(run)}.", "live", "Running", nil}

        :failed ->
          {failed_line(run, "") <> blocked_line(readiness), "stuck", "Failed", "Retry"}

        :done ->
          {done_line(harness, run, answers, count) <> blocked_line(readiness),
           done_kind(harness, answers), done_word(harness, answers, count), "Run again"}
      end

    %{
      "harness" => harness,
      "state" => state(run),
      "line" => line,
      "kind" => kind,
      "word" => word,
      "start" => start,
      "refused" => match?({:refused, _}, readiness)
    }
  end

  defp report_answer(answer, harness, seen) do
    text = text(seen.texts, answer)
    label = &(ThreadComponents.prose_label(seen.facts[&1]) || &1)

    %{
      "id" => answer.id,
      "position" => answer.position,
      "question" => question_text(seen.questions, answer),
      "text" => with({:ok, words} <- text, do: words, else: (_none -> nil)),
      "no_text" => no_text(text),
      "mark" => if(Answer.marked?(answer), do: answer.grade),
      "cited" => Enum.map(answer.cited_refs -- inline_refs(text), label),
      "not_looked_up" => Enum.map(answer.unserved_refs, label),
      "unknown" => answer.unknown_refs -- inline_refs(text),
      "grader" => if(harness != :claude, do: answer.grader_grade || "none"),
      "missing" => Enum.map(answer.missing_source_ids, &(seen.sources[&1] || "a source"))
    }
  end

  defp no_text({:ok, _text}), do: nil
  defp no_text(:loading), do: "Reading the answer from the harness."
  defp no_text(:none), do: "The answer holds no text."
  defp no_text({:error, :gone}), do: "The harness no longer holds this answer."

  defp no_text({:error, :no_reader}),
    do: "Ontic cannot read answers from this harness yet."

  defp no_text({:error, _reason}), do: "Ontic could not read this answer from the harness."

  # Wrong and Right, each with the icon that names it beside its color.
  @doc false
  def grades,
    do: [
      %{value: :wrong, label: "Wrong", tone: :wrong, icon: "hero-x-mark-mini"},
      %{value: :right, label: "Right", tone: :right, icon: "hero-check-mini"}
    ]
end
