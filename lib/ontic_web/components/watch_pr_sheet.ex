defmodule OnticWeb.Components.WatchPrSheet do
  @moduledoc """
  Reusable Watch PR sheet (`Phoenix.LiveComponent`) and pure form helpers shared
  across `/prs`, Thread Inspector Ledger, and Project Work (`#project-prs`).

  When mounted as a LiveComponent, it renders its own optional trigger button
  and opens `<.sheet width={:panel} desk={:popover}>` in place, submitting
  directly to `Ontic.PrWatcher.watch_for_target/4` so pages such as
  `ProjectLive` gain in-place PR watching with zero parent boilerplate.
  """
  use OnticWeb, :live_component

  import OnticWeb.Components.PrComponents, only: [watch_pr_sheet: 1]

  alias Ontic.Fleet.Remote
  alias Ontic.PrWatcher
  alias OnticWeb.{DomainFocus, PrWatchView}

  ## A thread of a linked machine

  # Its machine watches the pull request, so the thread alone can wake, and this
  # machine's repositories have no say in it.
  defp linked_sheet(linked) do
    %{
      mode: "link",
      locked_pr?: false,
      linked?: true,
      renew?: false,
      resolved_ref: nil,
      initial_repo: "",
      initial_target: linked.target,
      params: %{"pr_url" => "", "repo" => "", "number" => "", "target" => linked.target},
      wake_on: PrWatchView.default_wake_on(),
      repos: [],
      targets: [
        %{
          value: linked.target,
          label: linked.name,
          mark: linked.mark,
          kind_label: linked.instance,
          target_kind: linked.kind
        }
      ],
      target_cleared_reason: nil,
      error: nil
    }
  end

  defp typed(sheet, incoming) do
    url = String.trim(incoming["pr_url"] || "")
    {_repo, _number, ref} = resolve_pr_input("link", false, url, "", "")
    wake_on = List.wrap(incoming["wake_on"])

    %{
      sheet
      | params: %{sheet.params | "pr_url" => url},
        resolved_ref: ref,
        wake_on: wake_on,
        error: nil
    }
  end

  defp watch_there(socket, sheet) do
    %{instance: instance, target: target} = socket.assigns.linked
    [kind, ref] = String.split(target, ":", parts: 2)
    url = sheet.params["pr_url"]

    case validate_watch_input("link", false, url, "", nil) do
      :ok ->
        body = %{
          "target_kind" => kind,
          "target_ref" => ref,
          "repo" => url,
          "wake_on" => sheet.wake_on
        }

        socket
        |> assign(sheet: sheet)
        |> start_async(:watch_there, fn -> Remote.operate_pr_watch(instance, :watch, body) end)

      {:error, words} ->
        assign(socket, sheet: %{sheet | error: words})
    end
  end

  ## Pure state machine (shared with PrsLive)

  @doc "Builds initial Watch PR sheet state from options."
  @spec init_sheet(keyword()) :: map()
  def init_sheet(opts \\ []) do
    focus = Keyword.get(opts, :focus, :all)
    repos = Keyword.get_lazy(opts, :repos, fn -> load_repos(focus) end)
    default_repo = normalize_repo(Keyword.get(opts, :default_repo, ""))
    default_target = Keyword.get(opts, :default_target, "") |> to_string() |> String.trim()
    locked_pr? = Keyword.get(opts, :locked_pr?, false)
    pr_number = Keyword.get(opts, :pr_number, "") |> to_string() |> String.trim()

    mode =
      cond do
        locked_pr? -> "repo"
        default_repo != "" -> "repo"
        true -> "link"
      end

    repo_domain = repo_domain_for(default_repo, repos)

    targets =
      PrWatchView.load_eligible_targets(repo_domain, focus, default_repo,
        selected_target: default_target
      )

    initial_target =
      if default_target != "" and Enum.any?(targets, &(&1.value == default_target)),
        do: default_target,
        else: ""

    resolved_ref =
      if default_repo != "" and pr_number != "",
        do: "#{default_repo} ##{pr_number}",
        else: nil

    %{
      mode: mode,
      locked_pr?: locked_pr?,
      renew?: false,
      resolved_ref: resolved_ref,
      initial_repo: default_repo,
      initial_target: initial_target,
      params: %{
        "pr_url" => "",
        "repo" => default_repo,
        "number" => pr_number,
        "target" => initial_target
      },
      wake_on: PrWatchView.default_wake_on(),
      repos: repos,
      targets: targets,
      target_cleared_reason: nil,
      error: nil
    }
  end

  @doc "Switches input mode between `\"link\"` and `\"repo\"`."
  @spec switch_mode(map(), String.t()) :: map()
  def switch_mode(%{} = sheet, mode) when mode in ["link", "repo"],
    do: %{sheet | mode: mode, error: nil}

  def switch_mode(sheet, _mode), do: sheet

  @doc """
  Validates incoming form changes, recomputing eligible targets for the chosen
  repository, clearing any newly-ineligible target with an explanation, and
  detecting whether the target already has an active watch (renewal mode).
  """
  @spec validate_sheet(map(), map(), keyword()) :: map()
  def validate_sheet(%{} = sheet, incoming, opts \\ []) do
    focus = Keyword.get(opts, :focus, :all)
    existing_finder = Keyword.get(opts, :find_existing, &find_existing_in_db/3)

    mode = Map.get(incoming, "mode", sheet.mode)
    pr_url = Map.get(incoming, "pr_url", sheet.params["pr_url"])
    raw_repo = Map.get(incoming, "repo", sheet.params["repo"])
    raw_number = Map.get(incoming, "number", sheet.params["number"])
    prev_target = sheet.params["target"]
    requested_target = Map.get(incoming, "target", prev_target)

    {resolved_repo, resolved_num, resolved_ref} =
      resolve_pr_input(mode, sheet.locked_pr?, pr_url, raw_repo, raw_number)

    repo_domain = repo_domain_for(resolved_repo, sheet.repos)

    targets =
      PrWatchView.load_eligible_targets(repo_domain, focus, resolved_repo,
        selected_target: requested_target
      )

    {target, cleared_reason} =
      cond do
        requested_target == "" ->
          {"", nil}

        Enum.any?(targets, &(&1.value == requested_target)) ->
          {requested_target, nil}

        true ->
          prev_label =
            case Enum.find(sheet.targets, &(&1.value == requested_target)) do
              %{label: label} -> label
              _ -> "The selected target"
            end

          reason =
            if resolved_repo != "" do
              "#{prev_label} can't watch #{resolved_repo}. Choose an eligible target for this repository."
            else
              "#{prev_label} is no longer available. Choose another target."
            end

          {"", reason}
      end

    existing_watch = existing_finder.(resolved_repo, resolved_num, target)
    renew? = not is_nil(existing_watch)

    wake_on =
      cond do
        renew? and target != prev_target ->
          existing_watch.wake_on || []

        Map.has_key?(incoming, "wake_on_present") ->
          Map.get(incoming, "wake_on", []) |> List.wrap()

        true ->
          sheet.wake_on
      end

    %{
      sheet
      | mode: mode,
        renew?: renew?,
        resolved_ref: resolved_ref,
        params: %{
          "pr_url" => pr_url,
          "repo" => if(mode == "repo" or sheet.locked_pr?, do: raw_repo, else: resolved_repo),
          "number" =>
            if(mode == "repo" or sheet.locked_pr?, do: raw_number, else: resolved_num || ""),
          "target" => target
        },
        wake_on: wake_on,
        targets: targets,
        target_cleared_reason: cleared_reason,
        error: nil
    }
  end

  @doc """
  Submits the Watch PR form to `Ontic.PrWatcher.watch_for_target/4`, returning
  `{:ok, watch, renew?}` or `{:error, updated_sheet}`.
  """
  @spec submit_sheet(map(), map()) ::
          {:ok, Ontic.PrWatcher.Watch.t(), boolean()} | {:error, map()}
  def submit_sheet(%{} = sheet, incoming) do
    mode = Map.get(incoming, "mode", sheet.mode)
    pr_url = String.trim(Map.get(incoming, "pr_url", ""))
    repo = String.trim(Map.get(incoming, "repo", ""))
    raw_number = String.trim(Map.get(incoming, "number", ""))
    raw_target = Map.get(incoming, "target", "")

    # Preserve explicit empty list when user unchecked every trigger.
    wake_on =
      if Map.has_key?(incoming, "wake_on_present") do
        Map.get(incoming, "wake_on", []) |> List.wrap()
      else
        sheet.wake_on
      end

    repo_input = if mode == "link" and not sheet.locked_pr?, do: pr_url, else: repo

    parsed_number =
      case Integer.parse(raw_number) do
        {n, ""} when n > 0 -> n
        _ -> nil
      end

    submitted_params = %{
      "pr_url" => pr_url,
      "repo" => repo,
      "number" => raw_number,
      "target" => raw_target
    }

    with {:ok, target} <- parse_target(raw_target),
         :ok <- validate_watch_input(mode, sheet.locked_pr?, pr_url, repo, parsed_number),
         {:ok, watch} <- PrWatcher.watch_for_target(target, repo_input, parsed_number, wake_on) do
      {:ok, watch, sheet.renew?}
    else
      {:error, message} when is_binary(message) ->
        {:error, %{sheet | params: submitted_params, wake_on: wake_on, error: message}}

      {:error, _other} ->
        {:error,
         %{
           sheet
           | params: submitted_params,
             wake_on: wake_on,
             error: "Could not start watching that pull request."
         }}
    end
  end

  @doc "Loads tracked repositories matching `focus`."
  @spec load_repos(DomainFocus.focus()) :: [map()]
  def load_repos(focus) do
    PrWatcher.tracked_repos()
    |> Enum.filter(&DomainFocus.matches?(&1.domain, focus))
  end

  ## LiveComponent callbacks

  @impl Phoenix.LiveComponent
  def mount(socket) do
    {:ok, assign(socket, sheet: nil)}
  end

  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    socket =
      socket
      |> assign(
        id: assigns.id,
        focus: Map.get(assigns, :focus, :all),
        default_repo: Map.get(assigns, :default_repo, ""),
        default_target: Map.get(assigns, :default_target, ""),
        trigger_id: Map.get(assigns, :trigger_id, "#{assigns.id}-trigger"),
        trigger_label: Map.get(assigns, :trigger_label, "Watch PR"),
        trigger_size: Map.get(assigns, :trigger_size, "xs"),
        trigger_intent: Map.get(assigns, :trigger_intent, :tertiary),
        trigger_class: Map.get(assigns, :trigger_class, nil),
        trigger_icon: Map.get(assigns, :trigger_icon, nil),
        show_trigger: Map.get(assigns, :show_trigger, true),
        anchor: Map.get(assigns, :anchor, nil),
        desk: Map.get(assigns, :desk, :popover),
        notify_parent: Map.get(assigns, :notify_parent, true),
        linked: Map.get(assigns, :linked)
      )

    # The page draws the one of a linked thread only while it is open.
    socket =
      if socket.assigns.linked && socket.assigns.sheet == nil,
        do: assign(socket, sheet: linked_sheet(socket.assigns.linked)),
        else: socket

    socket =
      case Map.get(assigns, :open_command) do
        {:open, opts} ->
          assign(socket, sheet: open_sheet_from(socket.assigns, opts))

        :close ->
          assign(socket, sheet: nil)

        _ ->
          socket
      end

    {:ok, socket}
  end

  @impl Phoenix.LiveComponent
  def handle_event("open_watch_sheet", _params, socket) do
    sheet = open_sheet_from(socket.assigns, [])
    {:noreply, assign(socket, sheet: sheet)}
  end

  def handle_event("close_watch_sheet", _params, %{assigns: %{linked: %{}}} = socket) do
    send(self(), :watch_pr_closed)
    {:noreply, socket}
  end

  def handle_event("close_watch_sheet", _params, socket) do
    {:noreply, assign(socket, sheet: nil)}
  end

  def handle_event("watch_mode", %{"mode" => mode}, socket) when mode in ["link", "repo"] do
    case socket.assigns.sheet do
      %{} = sheet -> {:noreply, assign(socket, sheet: switch_mode(sheet, mode))}
      nil -> {:noreply, socket}
    end
  end

  def handle_event("validate_watch", %{"watch" => incoming}, %{assigns: %{linked: %{}}} = socket),
    do: {:noreply, assign(socket, sheet: typed(socket.assigns.sheet, incoming))}

  def handle_event("save_watch", %{"watch" => incoming}, %{assigns: %{linked: %{}}} = socket),
    do: {:noreply, watch_there(socket, typed(socket.assigns.sheet, incoming))}

  def handle_event("validate_watch", %{"watch" => incoming}, socket) do
    case socket.assigns.sheet do
      %{} = sheet ->
        next = validate_sheet(sheet, incoming, focus: socket.assigns.focus)
        {:noreply, assign(socket, sheet: next)}

      nil ->
        {:noreply, socket}
    end
  end

  def handle_event("save_watch", %{"watch" => incoming}, socket) do
    case socket.assigns.sheet do
      %{} = sheet ->
        case submit_sheet(sheet, incoming) do
          {:ok, watch, renew?} ->
            if socket.assigns.notify_parent do
              send(self(), {:watch_pr_started, watch, renew?})
            end

            {:noreply, assign(socket, sheet: nil)}

          {:error, next_sheet} ->
            {:noreply, assign(socket, sheet: next_sheet)}
        end

      nil ->
        {:noreply, socket}
    end
  end

  @impl Phoenix.LiveComponent
  def handle_async(
        :watch_there,
        {:ok, {:ok, %{"repo_slug" => repo, "pr_number" => number}}},
        socket
      ) do
    send(self(), {:watch_pr_started, %{repo_slug: repo, pr_number: number}, false})
    {:noreply, socket}
  end

  def handle_async(:watch_there, result, socket) do
    instance = socket.assigns.linked.instance

    words =
      case result do
        {:ok, {:error, {:refused, words}}} when is_binary(words) -> words
        _no_answer -> "#{instance} did not answer. Try again once it is back."
      end

    {:noreply, assign(socket, sheet: %{socket.assigns.sheet | error: words})}
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    anchor = assigns.anchor || if(assigns.show_trigger, do: "#" <> assigns.trigger_id, else: nil)
    assigns = assign(assigns, :resolved_anchor, anchor)

    ~H"""
    <div id={@id} class="inline-flex">
      <.button
        :if={@show_trigger}
        id={@trigger_id}
        type="button"
        size={@trigger_size}
        intent={@trigger_intent}
        class={@trigger_class}
        phx-click="open_watch_sheet"
        phx-target={@myself}
        aria-haspopup="dialog"
        aria-expanded={to_string(@sheet != nil)}
      >
        <.icon :if={@trigger_icon} name={@trigger_icon} class="size-4" />
        {@trigger_label}
      </.button>

      <.watch_pr_sheet
        :if={@sheet}
        sheet={@sheet}
        anchor={@resolved_anchor}
        desk={@desk}
        target={@myself}
        close={JS.push("close_watch_sheet", target: @myself)}
      />
    </div>
    """
  end

  ## Internal helpers

  defp open_sheet_from(assigns, extra_opts) do
    opts =
      Keyword.merge(
        [
          focus: assigns.focus,
          default_repo: assigns.default_repo,
          default_target: assigns.default_target
        ],
        extra_opts
      )

    init_sheet(opts)
  end

  defp normalize_repo(repo) when is_binary(repo), do: repo |> String.trim() |> String.downcase()
  defp normalize_repo(_), do: ""

  defp resolve_pr_input(_mode, true, _pr_url, raw_repo, raw_number) do
    slug = raw_repo |> to_string() |> String.trim() |> String.downcase()
    num = raw_number |> to_string() |> String.trim()
    ref = if slug != "" and num != "", do: "#{slug} ##{num}", else: nil
    {slug, num, ref}
  end

  defp resolve_pr_input("link", false, pr_url, _raw_repo, _raw_number) do
    case PrWatcher.parse_repo(pr_url) do
      {:ok, slug, num} when is_integer(num) ->
        {slug, Integer.to_string(num), "#{slug} ##{num}"}

      {:ok, slug, nil} ->
        {slug, nil, slug}

      :error ->
        {"", nil, nil}
    end
  end

  defp resolve_pr_input("repo", false, _pr_url, raw_repo, raw_number) do
    slug = raw_repo |> to_string() |> String.trim() |> String.downcase()
    num = raw_number |> to_string() |> String.trim()
    ref = if slug != "" and num != "", do: "#{slug} ##{num}", else: nil
    {slug, if(num == "", do: nil, else: num), ref}
  end

  defp repo_domain_for("", _repos), do: nil

  defp repo_domain_for(slug, repos) do
    case Enum.find(repos, &(&1.slug == slug)) do
      %{domain: dom} -> dom
      nil -> if String.contains?(slug, "/"), do: PrWatcher.repo_domain(slug), else: nil
    end
  end

  defp validate_watch_input(_mode, true, _pr_url, repo, number) do
    if repo != "" and is_integer(number) and number > 0,
      do: :ok,
      else: {:error, "Choose a pull request to watch."}
  end

  defp validate_watch_input("link", false, "", _repo, _number),
    do: {:error, "Paste a GitHub pull request link."}

  defp validate_watch_input("link", false, pr_url, _repo, _number) do
    case PrWatcher.parse_repo(pr_url) do
      {:ok, _slug, num} when is_integer(num) and num > 0 ->
        :ok

      _ ->
        {:error, "Paste a full GitHub pull request link, like github.com/owner/repo/pull/641."}
    end
  end

  defp validate_watch_input("repo", false, _pr_url, "", _number),
    do: {:error, "Choose a repository."}

  defp validate_watch_input("repo", false, _pr_url, _repo, nil),
    do: {:error, "Enter a pull request number."}

  defp validate_watch_input(_mode, _locked, _pr_url, _repo, _number), do: :ok

  defp parse_target("thread:" <> id) when id != "", do: {:ok, {:thread, id}}
  defp parse_target("agent:" <> id) when id != "", do: {:ok, {:agent, id}}
  defp parse_target("worker:" <> ref) when ref != "", do: {:ok, {:worker, ref}}
  defp parse_target(_), do: {:error, "Choose who should wake when this pull request changes."}

  defp find_existing_in_db("", _num, _target), do: nil
  defp find_existing_in_db(_repo, nil, _target), do: nil
  defp find_existing_in_db(_repo, "", _target), do: nil
  defp find_existing_in_db(_repo, _num, ""), do: nil

  defp find_existing_in_db(repo, num, target_key) do
    with {pr_num, ""} <- Integer.parse(to_string(num)),
         {:ok, {kind, ref}} <- parse_target(target_key) do
      down = String.downcase(repo)

      PrWatcher.list(status: :active)
      |> Enum.find(fn w ->
        String.downcase(w.repo_slug) == down and w.pr_number == pr_num and
          w.target_kind == kind and w.target_ref == ref
      end)
    else
      _ -> nil
    end
  end
end
