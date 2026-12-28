defmodule OnticWeb.ProjectLive.LinkedHandover do
  @moduledoc """
  The Handover tab of a project on a linked machine (ontic.web.project.req.linked_handover):
  the owner's questions, the archive from Downloads there and the list of sources, as on that
  machine's own tab. The later steps stay there.

  `Ontic.Fleet.Handover` reads them when the tab opens and does one step per click. What was
  typed stays until that machine has saved it.
  """
  use OnticWeb, :html

  import OnticWeb.HandoverComponents, only: [hs_lamp: 1, hs_step: 1, plural: 2, source_lines: 1]
  import OnticWeb.ProjectComponents, only: [day: 1, size: 1]
  import Phoenix.LiveView, only: [connected?: 1, put_flash: 3, start_async: 3]

  alias Ontic.Fleet

  def new, do: %{found: nil, failed: nil, busy: nil, drafts: %{}, picked: [], step: nil}

  @doc "Reads the steps there. Nothing is asked while a step runs."
  def read(%{assigns: %{handover: %{busy: nil}}} = socket) do
    %{instance: instance, slug: slug} = socket.assigns

    if connected?(socket),
      do:
        socket
        |> change(busy: :read)
        |> start_async(:linked_handover, fn -> Fleet.Handover.get(instance, slug) end),
      else: socket
  end

  def read(socket), do: socket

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
    socket = change(socket, busy: nil, failed: nil, found: found)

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

      :read ->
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
      _step -> socket |> change(busy: nil) |> put_flash(:error, why)
    end
  end

  defp change(socket, changes),
    do: update(socket, :handover, &Map.merge(&1, Map.new(changes)))

  attr :handover, :map, required: true
  attr :instance, :string, required: true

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
        busy: assigns.handover.busy,
        picked: assigns.handover.picked,
        step: assigns.handover.step,
        texts: texts,
        typed: Enum.count(texts, fn {_n, text} -> String.trim(text || "") != "" end),
        saved_at: time(found["saved_at"]),
        archive: found["archive"],
        list: found["list"],
        approved_at: found["list"] && time(found["list"]["approved_at"])
      )

    ~H"""
    <div class="mx-auto w-full max-w-(--o-layout-object)">
      <.failed :if={@handover.failed} why={@handover.failed} />
      <ol id="handover" class="flex flex-col gap-3">
        <.hs_step
          id="hs-questions"
          n={1}
          title={"Your #{@found["count"]} questions"}
          state={if(@saved_at, do: :done, else: :call)}
          target={@step == "questions"}
        >
          <:lamp>
            <.hs_lamp id="hs-questions-lamp" lamp={lamp(@saved_at)} />
          </:lamp>
          <:receipt :if={@saved_at}>Hidden from agents until the acceptance run.</:receipt>
          <p :if={!@saved_at} class="mb-3 text-body-sm text-graphite">
            Write the questions the project's lead must answer from the ontology at acceptance.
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
            <.hs_lamp id="hs-archive-lamp" lamp={lamp(@archive && time(@archive["at"]))} />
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
              lamp={if(@list, do: lamp(@approved_at), else: {:quiet, "Not yet"})}
            />
          </:lamp>
          <:receipt :if={@approved_at}>
            You approved {length(@list["sources"])} {plural(length(@list["sources"]), "source")}.
          </:receipt>
          <.source_lines :if={@list} sources={@list["sources"]} />
          <p :if={!@list} id="sources-waiting" class="text-body-sm text-graphite">
            {if(@archive,
              do: "The archive is in. Ask the project's lead to search it and propose sources.",
              else: "The project's lead proposes sources once you import the archive."
            )}
          </p>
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
      </ol>
      <p class="mt-3 text-meta text-graphite">
        The backfill, its review and the acceptance run are on this project's page on {@instance}.
      </p>
    </div>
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
      <.button id="linked-handover-retry" size="sm" phx-click="refresh-downloads">Try again</.button>
    </p>
    """
  end

  defp lamp(nil), do: :your_call
  defp lamp(at), do: {:done, day(at)}

  defp time(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, at, _offset} -> at
      _unreadable -> nil
    end
  end

  defp time(_none), do: nil
end
