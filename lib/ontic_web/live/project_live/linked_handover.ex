defmodule OnticWeb.ProjectLive.LinkedHandover do
  @moduledoc """
  The Handover tab of a project on a linked machine (ontic.web.project.req.linked_handover):
  the owner's questions, the archive from Downloads there and the list of sources, as on that
  machine's own tab, the digest of what the backfill added, then the acceptance runs and the
  owner's Right or Wrong for each answer. `OnticWeb.ProjectLive.LinkedBackfill` draws the run and its
  digest, and for an older Ontic there this tab shows the digest alone.

  `Ontic.Fleet.Handover` reads them when the tab opens and does one step per click. What was
  typed stays until that machine has saved it. While a run asks its questions the tab reads
  again every few seconds.
  """
  use OnticWeb, :html

  import OnticWeb.HandoverComponents,
    only: [digest_body: 1, hs_lamp: 1, hs_step: 1, plural: 2, source_lines: 1]

  import OnticWeb.ShellComponents, only: [lamp: 1]
  import OnticWeb.ProjectComponents, only: [day: 1, size: 1]
  import Phoenix.LiveView, only: [connected?: 1, put_flash: 3, start_async: 3]

  alias Ontic.Evals.Run
  alias Ontic.Fleet
  alias OnticWeb.ProjectLive.{Acceptance, LinkedBackfill}
  alias OnticWeb.ProjectLive.Handover, as: HandoverTab
  alias OnticWeb.ThreadComponents
  alias OnticWeb.ThreadLive.Remote

  @again_ms 10_000

  def new do
    %{
      found: nil,
      failed: nil,
      busy: nil,
      drafts: %{},
      picked: [],
      step: nil,
      toggled: %{},
      again?: false
    }
  end

  @doc "Reads the steps there. Nothing is asked while a step runs."
  def read(%{assigns: %{handover: %{busy: nil}}} = socket) do
    if connected?(socket), do: socket |> change(busy: :read) |> ask(), else: socket
  end

  def read(socket), do: socket

  defp ask(%{assigns: %{instance: instance, slug: slug}} = socket),
    do: start_async(socket, :linked_handover, fn -> Fleet.Handover.get(instance, slug) end)

  @doc "Reads again in a while when a run there asks its questions, with one timer at most."
  def watch(
        %{assigns: %{handover: %{again?: false, found: %{"acceptance" => %{} = acceptance}}}} =
          socket
      ) do
    if Enum.any?(acceptance["runs"], &(&1["state"] == "running")) do
      Process.send_after(self(), :read_linked_handover, @again_ms)
      change(socket, again?: true)
    else
      socket
    end
  end

  def watch(socket), do: socket

  @doc """
  The read `watch/1` asked for. It holds no button back: a step taken meanwhile starts under the
  same name, so LiveView drops this answer for the step's own.
  """
  def read_again(socket) do
    socket = change(socket, again?: false)

    if socket.assigns.tab == "handover" and socket.assigns.handover.busy == nil,
      do: ask(socket),
      else: socket
  end

  @doc "The tab's clicks. The machine and the project are the page's own."
  def handle_event("questions-change", %{"questions" => %{} = texts}, socket),
    do: change(socket, drafts: texts)

  def handle_event("save-questions", %{"questions" => %{} = texts}, socket),
    do: socket |> change(drafts: texts) |> step("questions", %{"texts" => texts})

  def handle_event("pick-downloads", params, socket), do: change(socket, picked: picked(params))
  def handle_event("refresh-downloads", _params, socket), do: read(socket)

  def handle_event("import", params, socket) do
    case picked(params) do
      [] -> socket
      names -> step(socket, "archive", %{"files" => names})
    end
  end

  def handle_event("hs-approve", %{"list" => id}, socket),
    do: step(socket, "sources", %{"list" => id})

  def handle_event("acc-run", %{"harness" => harness}, socket) do
    socket
    |> change(toggled: Map.delete(socket.assigns.handover.toggled, harness))
    |> step("run", %{"harness" => harness})
  end

  def handle_event("acc-mark", %{"answer" => id, "mark" => mark}, socket),
    do: step(socket, "mark", %{"answer" => id, "mark" => mark})

  def handle_event("acc-toggle", %{"harness" => harness, "open" => open}, socket) do
    toggled = Map.put(socket.assigns.handover.toggled, harness, open == "true")
    change(socket, toggled: toggled)
  end

  defp picked(params) do
    for name <- List.wrap(get_in(params, ["import", "files"])), is_binary(name), do: name
  end

  defp step(%{assigns: %{handover: %{busy: nil}}} = socket, step, params) do
    %{instance: instance, slug: slug} = socket.assigns
    params = Map.put(params, "step", step)

    socket
    |> change(busy: step)
    |> start_async(:linked_handover, fn -> Fleet.Handover.step(instance, slug, params) end)
  end

  defp step(socket, _step, _params), do: socket

  def answered(%{assigns: %{handover: %{busy: did}}} = socket, {:ok, {:ok, found}}) do
    socket = socket |> change(busy: nil, failed: nil, found: found) |> watch()

    case did do
      "questions" ->
        socket
        |> change(drafts: %{})
        |> put_flash(
          :info,
          "Saved. #{map_size(found["questions"])} of #{found["count"]} questions have text."
        )

      "archive" ->
        socket
        |> change(picked: [])
        |> put_flash(:info, "Imported on #{socket.assigns.instance}.")

      "sources" ->
        put_flash(socket, :info, "Approved the sources on #{socket.assigns.instance}.")

      "run" ->
        put_flash(socket, :info, "Asking the questions on #{socket.assigns.instance}.")

      _mark_or_read ->
        socket
    end
  end

  def answered(socket, result) do
    why =
      case result do
        {:ok, {:error, why}} -> why
        {:exit, _reason} -> "That stopped. Try again."
      end

    case socket.assigns.handover do
      %{busy: :read} -> change(socket, busy: nil, failed: why)
      %{busy: nil} -> watch(socket)
      _step -> socket |> change(busy: nil) |> put_flash(:error, why)
    end
  end

  defp change(socket, changes),
    do: update(socket, :handover, &Map.merge(&1, Map.new(changes)))

  attr :handover, :map, required: true
  attr :backfill, :map, required: true, doc: "`OnticWeb.ProjectLive.LinkedBackfill`"
  attr :instance, :string, required: true
  attr :name, :string, required: true
  attr :slug, :string, required: true
  attr :lead, :map, default: nil

  def tab(%{handover: %{found: nil}} = assigns) do
    ~H"""
    <p
      :if={!@handover.failed}
      id="linked-handover-loading"
      class="flex items-center gap-2 text-body-sm text-graphite"
    >
      <.spinner size="sm" /> Asking {@instance} for the handover.
    </p>
    <.failed :if={@handover.failed} why={@handover.failed} />
    """
  end

  def tab(assigns) do
    %{found: found, drafts: drafts} = assigns.handover

    texts =
      for n <- 1..found["count"],
          key = Integer.to_string(n),
          do: {n, drafts[key] || found["questions"][key]}

    assigns =
      assign(assigns,
        found: found,
        inputs: assigns.backfill.found && assigns.backfill.found.inputs,
        busy: assigns.handover.busy,
        picked: assigns.handover.picked,
        step: assigns.handover.step,
        texts: texts,
        typed: Enum.count(texts, fn {_n, text} -> String.trim(text || "") != "" end),
        saved_at: time(found["saved_at"]),
        archive: found["archive"],
        list: found["list"],
        approved_at: found["list"] && time(found["list"]["approved_at"]),
        digest?: is_map_key(found, "digest"),
        digest: found["digest"],
        acceptance: found["acceptance"],
        toggled: assigns.handover.toggled
      )

    ~H"""
    <div class="mx-auto w-full max-w-(--o-layout-object)">
      <.failed :if={@handover.failed} why={@handover.failed} />
      <LinkedBackfill.failed :if={@backfill.failed} why={@backfill.failed} />
      <ol id="handover" class="flex flex-col gap-3">
        <.hs_step
          id="hs-questions"
          n={1}
          title={"Your #{@found["count"]} questions"}
          state={if(@saved_at, do: :done, else: :call)}
          target={@step == "questions"}
        >
          <:lamp>
            <.hs_lamp id="hs-questions-lamp" lamp={done_lamp(@saved_at)} />
          </:lamp>
          <:receipt :if={@saved_at}>Hidden from agents until the acceptance run.</:receipt>
          <p :if={!@saved_at} class="mb-3 text-body-sm text-graphite">
            Write the questions the project's PM must answer from the ontology at acceptance.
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
              <li :for={{n, text} <- @texts} class="flex items-start gap-2.5">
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
                  value={text}
                  rows="1"
                  phx-debounce="300"
                />
              </li>
            </ol>
            <div class="mt-3 flex flex-wrap items-center justify-between gap-2">
              <span id="questions-count" class="text-meta text-graphite tabular-nums">
                {@typed} of {@found["count"]} written
              </span>
              <.button id="save-questions" type="submit" disabled={@busy != nil}>
                Save questions
              </.button>
            </div>
          </.form>
        </.hs_step>

        <.hs_step
          id="hs-archive"
          n={2}
          title={"#{@found["from"]}'s conversation"}
          state={if(@archive, do: :done, else: :call)}
          target={@step == "archive"}
        >
          <:lamp>
            <.hs_lamp id="hs-archive-lamp" lamp={done_lamp(@archive && time(@archive["at"]))} />
          </:lamp>
          <:receipt :if={@archive}>
            {length(@archive["files"])} {plural(length(@archive["files"]), "file")}.
          </:receipt>
          <p class="mb-3 text-body-sm text-graphite">
            Copy {@found["from"]}'s session files (.jsonl) into Downloads on {@instance}. Ontic
            reads only the copies there.
          </p>
          <.downloads
            files={@found["downloads"]}
            picked={@picked}
            busy={@busy}
            instance={@instance}
          />
        </.hs_step>

        <.hs_step
          id="hs-sources"
          n={3}
          title="Sources to read"
          state={
            cond do
              @approved_at -> :done
              @list -> :call
              true -> :waiting
            end
          }
          target={@step == "sources"}
        >
          <:lamp>
            <.hs_lamp
              id="hs-sources-lamp"
              lamp={if(@list, do: done_lamp(@approved_at), else: {:quiet, "Not yet"})}
            />
          </:lamp>
          <:receipt :if={@approved_at}>
            You approved {length(@list["sources"])} {plural(length(@list["sources"]), "source")}.
          </:receipt>
          <.source_lines :if={@list} sources={@list["sources"]} />
          <p :if={!@list} id="sources-waiting" class="text-body-sm text-graphite">
            {if(@archive,
              do: "The archive is in. Ask the project's PM to search it and propose sources.",
              else: "The project's PM proposes sources once you import the archive."
            )}
          </p>
          <:foot :if={!@list && @archive && @inputs && @inputs.ask?}>
            <.button
              id="ask-pm-propose"
              aria-label={"Ask PM for sources" <> if(@lead, do: ", " <> @lead.name, else: "")}
              intent={:tertiary}
              phx-click="hs-ask-pm"
              class="ml-auto max-w-full text-left"
            >
              <.icon name="hero-chat-bubble-left-ellipsis-mini" class="size-4 shrink-0" />
              <span class="whitespace-normal">Ask PM for sources</span>
            </.button>
          </:foot>
          <:foot :if={@list && !@approved_at}>
            <.button
              id="approve-sources"
              phx-click="hs-approve"
              phx-value-list={@list["id"]}
              disabled={@busy != nil}
              class="ml-auto"
            >
              <.icon name="hero-check-mini" class="size-4" /> Approve list
            </.button>
          </:foot>
        </.hs_step>

        <LinkedBackfill.steps
          :if={@backfill.found}
          backfill={@backfill}
          instance={@instance}
          name={@name}
          slug={@slug}
          lead={@lead}
          target={@step}
        />
        <.digest
          :if={@digest? and !@backfill.found}
          digest={@digest}
          target={@step == "digest"}
        />

        <.acceptance
          :if={is_map(@acceptance)}
          acceptance={@acceptance}
          toggled={@toggled}
          busy={@busy}
          target={@step == "acceptance"}
        />
        <HandoverTab.missed_step
          :if={@inputs}
          from={@found["from"]}
          missed={@inputs.missed}
          text={@backfill.missed_text}
        />
      </ol>
      <p :if={!@inputs} id="linked-handover-rest" class="mt-3 text-meta text-graphite">
        {there(@backfill.found != nil, @digest?, is_map(@acceptance))} on this project's page on {@instance}.
      </p>
    </div>
    """
  end

  # What only that machine's own page has. An older Ontic there sends less.
  defp there(true, _digest, _acceptance), do: "The questions Ontic missed are"
  defp there(false, true, true), do: "The backfill and its merges are"
  defp there(false, true, false), do: "The backfill, its merges and the acceptance run are"
  defp there(false, false, true), do: "The backfill and its review are"
  defp there(false, false, false), do: "The backfill, its review and the acceptance run are"

  attr :digest, :any, required: true
  attr :target, :boolean, required: true

  defp digest(%{digest: nil} = assigns) do
    ~H"""
    <.hs_step id="hs-digest" n={5} title="Review what it added" state={:waiting} target={@target}>
      <:lamp><.hs_lamp id="hs-digest-lamp" lamp={{:quiet, "Not yet"}} /></:lamp>
      <p class="text-body-sm text-graphite">The digest shows here when the backfill is done.</p>
    </.hs_step>
    """
  end

  defp digest(%{digest: digest} = assigns) do
    assigns =
      assign(assigns,
        settled_at: time(digest["settled_at"]),
        body: %{
          facts: digest["facts"],
          secrets: digest["secrets"],
          coverage: %{done: digest["coverage"]["done"], total: digest["coverage"]["total"]},
          source_count: digest["source_count"],
          by_source:
            for(s <- digest["sources"], do: %{id: s["id"], label: s["label"], count: s["count"]}),
          merges:
            for(
              m <- digest["merges"],
              do: %{a_id: m["a_id"], b_id: m["b_id"], a: m["a"], b: m["b"], why: m["why"]}
            )
        }
      )

    ~H"""
    <.hs_step
      id="hs-digest"
      n={5}
      title="Review what it added"
      state={if(@settled_at, do: :done, else: :call)}
      target={@target}
    >
      <:lamp>
        <.hs_lamp id="hs-digest-lamp" lamp={done_lamp(@settled_at)} />
      </:lamp>
      <:receipt :if={@settled_at}>You gave it a thumbs up.</:receipt>
      <.digest_body stats={@digest["states"]} digest={@body} />
      <p :if={!@settled_at} id="digest-on-home" class="mt-3 text-body-sm text-graphite">
        Its card on Home has the thumbs up.
      </p>
    </.hs_step>
    """
  end

  attr :acceptance, :map, required: true
  attr :toggled, :map, required: true
  attr :busy, :any, required: true
  attr :target, :boolean, required: true

  defp acceptance(assigns) do
    facts = Remote.cited_facts(assigns.acceptance["facts"])
    assigns = assign(assigns, facts: facts, verdict: assigns.acceptance["verdict"])

    ~H"""
    <.hs_step
      id="hs-acceptance"
      n={6}
      title="Acceptance"
      state={step_state(@acceptance["state"])}
      target={@target}
    >
      <:lamp>
        <.step_lamp lamp={@acceptance["lamp"]} />
      </:lamp>
      <p :if={@acceptance["runs"] == []} id="acceptance-waits" class="text-body-sm text-graphite">
        Save your questions first.
      </p>
      <p :if={@acceptance["runs"] != []} class="mb-3 max-w-prose text-body-sm text-ink-2">
        You grade the Claude answers. Codex, Antigravity and Grok pass a question when they cite every source you accepted for it.
      </p>
      <div id="acceptance-runs" class="grid gap-3">
        <.run_row
          :for={run <- @acceptance["runs"]}
          :if={harness(run)}
          id={"run-" <> run["harness"]}
          harness={harness(run)}
          run={run}
          open={open?(run, @toggled)}
          facts={@facts}
          busy={@busy}
        />
      </div>
      <p
        :if={@verdict}
        id="acceptance-verdict"
        class="mt-3 rounded-lg bg-well px-3 py-2.5 text-body-sm text-ink-2"
      >
        {@verdict}
      </p>
    </.hs_step>
    """
  end

  attr :lamp, :list, required: true

  defp step_lamp(%{lamp: [kind, word]} = assigns) do
    kind = %{"live" => "live", "turn" => "turn", "passed" => "done"}[kind]
    assigns = assign(assigns, kind: kind, word: word)

    ~H"""
    <.lamp :if={@kind} id="hs-acceptance-lamp" kind={@kind}>{@word}</.lamp>
    <.hs_lamp :if={!@kind} id="hs-acceptance-lamp" lamp={{:quiet, @word}} />
    """
  end

  defp step_state(state),
    do: Enum.find([:call, :waiting], :active, &(Atom.to_string(&1) == state))

  # A newer Ontic there may run a harness this one does not know.
  defp harness(run), do: Enum.find(Run.harnesses(), &(Atom.to_string(&1) == run["harness"]))

  # As on that machine's tab: open while it runs, and on Claude once it is done.
  defp open?(run, toggled) do
    Map.get_lazy(toggled, run["harness"], fn ->
      run["state"] == "running" or (run["state"] == "done" and run["harness"] == "claude")
    end)
  end

  attr :id, :string, required: true
  attr :harness, :atom, required: true
  attr :run, :map, required: true
  attr :open, :boolean, required: true
  attr :facts, :map, required: true
  attr :busy, :any, required: true

  defp run_row(assigns) do
    ~H"""
    <article id={@id} data-state={@run["state"]} class="rounded-lg border border-line bg-canvas">
      <div class="flex flex-wrap items-center gap-x-3 gap-y-2 px-3 py-2.5">
        <span class="grid min-w-0 flex-1 gap-0.5">
          <.harness_name harness={@harness} class="text-body-sm" />
          <span id={@id <> "-line"} class="text-meta text-graphite">{@run["line"]}</span>
        </span>
        <span class="flex items-center gap-3 max-desk:basis-full max-desk:justify-between">
          <.lamp id={@id <> "-lamp"} kind={@run["kind"]}>{@run["word"]}</.lamp>
          <.button
            :if={@run["start"]}
            id={@id <> "-start"}
            intent={if(@run["state"] == "done", do: :tertiary, else: :secondary)}
            size="sm"
            phx-click="acc-run"
            phx-value-harness={@run["harness"]}
            disabled={@run["refused"] or @busy != nil}
          >
            {@run["start"]}
          </.button>
        </span>
      </div>
      <button
        :if={@run["answers"] != []}
        id={@id <> "-toggle"}
        type="button"
        phx-click="acc-toggle"
        phx-value-harness={@run["harness"]}
        phx-value-open={to_string(not @open)}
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
          else: "Show #{length(@run["answers"])} #{plural(length(@run["answers"]), "answer")}"
        )}
      </button>
      <ol :if={@open and @run["answers"] != []} id={@id <> "-answers"}>
        <.answer
          :for={answer <- @run["answers"]}
          id={"#{@id}-answer-#{answer["position"]}"}
          answer={answer}
          facts={@facts}
          busy={@busy}
        />
      </ol>
    </article>
    """
  end

  attr :id, :string, required: true
  attr :answer, :map, required: true
  attr :facts, :map, required: true
  attr :busy, :any, required: true

  # message_text needs a whitespace-pre-wrap parent with nothing else in it.
  defp answer(assigns) do
    ~H"""
    <li id={@id} data-grade={@answer["mark"]} class="flex gap-3 border-t border-line p-3">
      <span class="w-5 shrink-0 text-right text-meta font-semibold text-graphite tabular-nums">
        {@answer["position"]}
      </span>
      <div class="flex min-w-0 flex-1 flex-wrap items-start gap-x-4 gap-y-2">
        <p class="min-w-0 flex-1 text-body-sm font-semibold text-ink">{@answer["question"]}</p>
        <.segmented
          id={@id <> "-grade"}
          label="Grade"
          value={Enum.find([:right, :wrong], &(Atom.to_string(&1) == @answer["mark"]))}
          options={Enum.map(Acceptance.grades(), &Map.put(&1, :disabled, @busy != nil))}
          name="mark"
          on_pick="acc-mark"
          phx-value-answer={@answer["id"]}
          class="shrink-0 max-desk:order-last max-desk:ml-auto"
        />
        <div class="basis-full text-body-sm text-ink-2 wrap-anywhere">
          <span :if={@answer["text"]} class="whitespace-pre-wrap" phx-no-format><ThreadComponents.message_text id={@id <> "-text"} text={@answer["text"]} facts={@facts} /></span>
          <span :if={!@answer["text"]} id={@id <> "-text"} class="text-graphite">
            {@answer["no_text"]}
          </span>
        </div>
        <p :if={@answer["cited"] != []} class="basis-full text-meta text-graphite">
          Also cites {Enum.join(@answer["cited"], ", ")}.
        </p>
        <p
          :if={@answer["not_looked_up"] != []}
          id={@id <> "-unserved"}
          class="basis-full text-meta text-stuck-ink"
        >
          Not looked up: {Enum.join(@answer["not_looked_up"], ", ")}.
        </p>
        <p :if={@answer["unknown"] != []} class="basis-full text-meta text-graphite">
          Not known there: {Enum.join(@answer["unknown"], ", ")}.
        </p>
        <span :if={@answer["grader"]} class="flex basis-full flex-wrap items-center gap-1.5 text-meta">
          <.lamp :if={@answer["grader"] == "pass"} kind="done">Grader: pass</.lamp>
          <.lamp :if={@answer["grader"] == "fail"} kind="stuck">Grader: fail</.lamp>
          <.lamp :if={@answer["grader"] not in ["pass", "fail"]} kind="quiet">Not graded</.lamp>
          <span :if={@answer["missing"] != []} class="text-graphite">
            Missing {Enum.join(@answer["missing"], ", ")}.
          </span>
        </span>
      </div>
    </li>
    """
  end

  attr :files, :any, required: true
  attr :picked, :list, required: true
  attr :busy, :any, required: true
  attr :instance, :string, required: true

  defp downloads(assigns) do
    ~H"""
    <.form
      for={%{}}
      as={:import}
      id="import-form"
      phx-change="pick-downloads"
      phx-submit="import"
    >
      <p :if={is_map(@files)} id="downloads-error" class="text-body-sm text-stuck-ink">
        {@files["error"]}
      </p>
      <p :if={@files == []} id="downloads-empty" class="text-body-sm text-graphite">
        No .jsonl files in Downloads on {@instance} yet.
      </p>
      <ul :if={is_list(@files) and @files != []} id="downloads" class="flex flex-col gap-0.5">
        <li :for={{file, i} <- Enum.with_index(@files)}>
          <label
            for={"download-#{i}"}
            class="flex min-h-(--o-hit) cursor-pointer items-center gap-3 rounded-md px-2 hover:bg-hover"
          >
            <input
              type="checkbox"
              id={"download-#{i}"}
              name="import[files][]"
              value={file["name"]}
              checked={file["name"] in @picked}
              class="size-4 accent-ink"
            />
            <span class="min-w-0 flex-1 truncate text-body-sm text-ink">{file["name"]}</span>
            <span class="shrink-0 text-meta text-graphite tabular-nums">
              {size(file["size"])}, {day(time(file["at"]))}
            </span>
          </label>
        </li>
      </ul>
      <div class="mt-3 flex flex-wrap items-center gap-2">
        <.button id="import-archive" type="submit" disabled={@picked == [] or @busy != nil}>
          {if(@busy == "archive", do: "Importing…", else: "Import")}
        </.button>
        <.button
          id="downloads-refresh"
          type="button"
          intent={:tertiary}
          phx-click="refresh-downloads"
          disabled={@busy != nil}
        >
          Check Downloads again
        </.button>
      </div>
    </.form>
    """
  end

  attr :why, :string, required: true

  defp failed(assigns) do
    ~H"""
    <p id="linked-handover-failed" class="mb-3 flex flex-wrap items-center gap-2 text-body-sm">
      {@why}
      <.button id="linked-handover-retry" size="sm" phx-click="refresh-downloads">Retry</.button>
    </p>
    """
  end

  defp done_lamp(nil), do: :your_call
  defp done_lamp(at), do: {:done, day(at)}

  defp time(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, at, _offset} -> at
      _unreadable -> nil
    end
  end

  defp time(_none), do: nil
end
