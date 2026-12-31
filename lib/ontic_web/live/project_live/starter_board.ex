defmodule OnticWeb.ProjectLive.StarterBoard do
  @moduledoc """
  Adding the first board to a project's repo, and then the decisions its files hold, one at a time
  (`Ontic.Repos.Starter`). It stands above the Board tab and on the sheet of a repo on Projects.

  The page keeps `starter` in its assigns and hands over the events of `events/0` and the answers to
  a `{:starter, _, _}` task.
  """
  use OnticWeb, :html
  require Logger

  import Phoenix.LiveView, only: [push_navigate: 2, start_async: 3]

  alias Ontic.{Instances, Projects.Project, Repos}
  alias OnticWeb.Paths

  @doc "The events of `board/1`."
  def events,
    do: ~w(add-local-board keep-decision edit-decision skip-decision cancel-decision-edit)

  @doc "Whether the Board tab has it: with no board yet, or while its decisions are asked."
  def shown?(project, bwt, starter),
    do:
      project.repo_key != nil and
        (bwt.boards == [] or bwt.setup_incomplete? or starter != nil)

  @doc false
  def handle_event("add-local-board", _, socket) do
    entry =
      case socket.assigns do
        %{repo_sheet: %{entry: entry}} ->
          entry

        %{project: %{repo_key: key, workdir: path}, tab: "tickets"}
        when is_binary(key) and is_binary(path) ->
          case Repos.by_key(key) do
            %{path: ^path} = entry ->
              entry

            _ ->
              case Repos.Catalog.selected(path) do
                %{repo_key: ^key} = entry -> entry
                _ -> nil
              end
          end

        _ ->
          nil
      end

    cond do
      not is_nil(socket.assigns.starter) and not match?({:failed, _}, socket.assigns.starter) ->
        {:noreply, socket}

      is_nil(entry) ->
        {:noreply, assign(socket, starter: {:failed, :stale_repo})}

      true ->
        request = {:starter, entry.path, make_ref()}

        {:noreply,
         socket
         |> assign(starter: request)
         |> start_async(request, fn -> Repos.Starter.add(entry) end)}
    end
  end

  def handle_event(
        "cancel-decision-edit",
        %{"suggestion" => token},
        %{assigns: %{starter: %{token: token, form: _} = state}} = socket
      ) do
    {:noreply,
     assign(socket, starter: %{state | token: Ecto.UUID.generate(), form: nil, failed: false})}
  end

  def handle_event(
        "edit-decision",
        %{"suggestion" => token},
        %{assigns: %{starter: %{token: token, items: [item | _]} = state}} = socket
      ) do
    {:noreply,
     assign(socket,
       starter: %{
         state
         | token: Ecto.UUID.generate(),
           form: to_form(%{"text" => item.text}, as: :decision)
       }
     )}
  end

  def handle_event(
        "skip-decision",
        %{"suggestion" => token},
        %{assigns: %{starter: %{token: token, items: [_ | rest], project: project}}} = socket
      ),
      do: next_decision(socket, project, rest)

  def handle_event(
        "keep-decision",
        %{"suggestion" => token} = params,
        %{assigns: %{starter: %{token: token, items: [item | rest], project: project} = state}} =
          socket
      ) do
    text = get_in(params, ["decision", "text"]) || item.text

    case Repos.Starter.keep(project, item, text) do
      {:ok, _} ->
        next_decision(socket, project, rest)

      _ ->
        form = if state.form, do: to_form(%{"text" => text}, as: :decision)

        {:noreply,
         assign(socket, starter: %{state | token: Ecto.UUID.generate(), form: form, failed: true})}
    end
  end

  def handle_event(event, _, socket)
      when event in ~w(keep-decision edit-decision skip-decision cancel-decision-edit),
      do: {:noreply, socket}

  @doc false
  def handle_async(
        {:starter, path, _token} = request,
        result,
        %{assigns: %{starter: request}} = socket
      ) do
    case result do
      {:ok, {:ok, %{workdir: ^path} = project, items}} ->
        next_decision(socket, project, items)

      {:ok, {:error, reason}} ->
        {:noreply, assign(socket, starter: {:failed, reason})}

      other ->
        {:noreply, assign(socket, starter: {:failed, other})}
    end
  end

  def handle_async({:starter, _, _}, _result, socket), do: {:noreply, socket}

  defp next_decision(socket, project, []) do
    {:noreply, push_navigate(assign(socket, :starter, nil), to: page(project.slug))}
  end

  defp next_decision(socket, project, items) do
    {:noreply,
     assign(socket,
       starter: %{
         token: Ecto.UUID.generate(),
         project: project,
         items: items,
         form: nil,
         failed: false
       }
     )}
  end

  # The Board tab has a page of its own in a frame (`OnticWeb.ProjectTabLive`).
  defp page(slug) do
    if Paths.framed?(),
      do: Paths.path("/projects/#{slug}/board"),
      else: ~p"/projects/#{slug}?tab=tickets"
  end

  attr :starter, :any, required: true

  def board(assigns) do
    assigns =
      assign(assigns,
        pending?: match?({:starter, _, _}, assigns.starter),
        failed: with({:failed, reason} <- assigns.starter, do: message(reason))
      )

    ~H"""
    <section id="starter-board" class="grid min-w-0 gap-2">
      <%= if is_map(@starter) do %>
        <% item = hd(@starter.items) %>
        <h3 class="text-body font-semibold text-ink">Keep this project decision?</h3>
        <p class="text-meta text-graphite wrap-anywhere">
          {item.file} at line {item.line} · {String.slice(item.commit, 0, 10)}
        </p>
        <p class="text-body text-ink wrap-anywhere">{item.text}</p>
        <.refusal :if={@starter.failed} id="decision-refused">
          Could not save this decision. Check the text or skip it.
        </.refusal>
        <.form
          :if={@starter.form}
          for={@starter.form}
          id="decision-edit"
          class="grid gap-2"
          phx-submit="keep-decision"
        >
          <input type="hidden" name="suggestion" value={@starter.token} />
          <.input
            field={@starter.form[:text]}
            type="textarea"
            label="Decision"
            required
            maxlength="1000"
          />
          <div class="flex flex-wrap gap-2">
            <.button id="decision-save" size="sm" type="submit" phx-disable-with="Saving">
              Keep edit
            </.button>
            <.button
              id="decision-cancel"
              size="sm"
              intent={:tertiary}
              type="button"
              phx-click="cancel-decision-edit"
              phx-value-suggestion={@starter.token}
            >
              Cancel
            </.button>
          </div>
        </.form>
        <div class="flex flex-wrap gap-2">
          <.button
            :if={!@starter.form}
            id="decision-keep"
            size="sm"
            phx-click="keep-decision"
            phx-value-suggestion={@starter.token}
          >
            Keep
          </.button>
          <.button
            :if={!@starter.form}
            id="decision-change"
            size="sm"
            intent={:tertiary}
            phx-click="edit-decision"
            phx-value-suggestion={@starter.token}
          >
            Edit
          </.button>
          <.button
            id="decision-skip"
            size="sm"
            intent={:tertiary}
            phx-click="skip-decision"
            phx-value-suggestion={@starter.token}
          >
            Skip
          </.button>
        </div>
      <% else %>
        <p class="text-meta text-graphite">
          Ontic uses or creates a local beadwork branch without switching your checkout. An existing local board stays available offline.
          Without a local board, Ontic uses a private board if the checkout is read-only, your Git identity is missing, or a remote is unreachable and no other remote has a board.
        </p>
        <.failure
          :if={is_binary(@failed)}
          id="local-board-failure"
          failure={%{what: "Add board", error: @failed, modules: ["Ontic.Bw.Provision"]}}
        >
          {@failed}
        </.failure>
        <.button id="add-local-board" phx-click="add-local-board" disabled={@pending?}>
          {if @pending?, do: "Adding board", else: "Add repo and local board"}
        </.button>
      <% end %>
    </section>
    """
  end

  @doc "Why no board was attached, with the way out where the owner has one."
  def message(:missing_bundle),
    do: "Beadwork is missing or cannot run. Reinstall Ontic and try again."

  def message(:git_unavailable),
    do: "Git is not installed on #{machine()}. Install it, then add the board."

  def message(:no_commit),
    do: "Git found no commit in this repo. Make its first commit, then add the board."

  def message(:stale_repo),
    do: "This repo moved or changed since the list loaded. Refresh the list and review it again."

  def message({:tracked_elsewhere, %Project{name: name, workdir: path}}),
    do: "#{name} already tracks this repo in #{path || "another folder"}. Add the board there."

  def message(:tracking_failed),
    do:
      "This repo's beadwork branch does not match its remote's. Fix the branch with git, then add the board."

  def message(:invalid_board),
    do: "This repo has a beadwork branch, but bw cannot read a board in it."

  def message(:invalid_repo),
    do: "This folder is not the top folder of a git repo. Review the top folder."

  def message(reason) when reason in [:seed_failed, :companion_failed],
    do: "bw could not make a board for this repo. The Operator finds out why."

  def message({:domain_mismatch, %Project{name: name}}),
    do:
      "#{name} already works in this folder in the other domain. Open it and change its domain first."

  def message(:domain_mismatch),
    do: "That repo's domain changed since the list loaded. Refresh the list and try again."

  def message(text) when is_binary(text), do: text

  def message(reason) do
    Logger.warning("Could not attach a board: #{inspect(reason)}")
    "Could not attach the board. Ontic's log on #{machine()} has the reason."
  end

  # In a frame "this machine" would read as the one that shows it.
  defp machine, do: if(Paths.framed?(), do: Instances.name(), else: "this machine")
end
