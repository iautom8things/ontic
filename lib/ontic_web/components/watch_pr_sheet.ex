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

  alias Ontic.Fleet.{Protocol, Reach, Remote, Store}
  alias Ontic.PrWatcher
  alias OnticWeb.{DomainFocus, PrWatchView}

  ## A thread or a project's lead on a linked machine

  defp linked(nil), do: nil

  defp linked(%{instance: instance} = linked),
    do: Map.put(linked, :form?, Protocol.takes_acts?(Store.get(instance)))

  # Its machine watches the pull request and says which repositories it has and who can wake.
  # Until it did, and on an older Ontic, a link and that one alone stand.
  #
  # /prs has no `target` yet for a new watch, says the `pr` when a row names it, and lets the
  # owner pick among `machines`, whose choice goes back to the page.
  defp linked_sheet(linked) do
    pr = linked[:pr] || %{repo: "", number: ""}

    %{
      mode: if(linked[:pr], do: "repo", else: "link"),
      locked_pr?: linked[:pr] != nil,
      machine: linked.instance,
      machines: linked[:machines],
      linked?: true,
      link_only?: not linked.form?,
      note: if(not linked.form?, do: older(linked.instance)),
      renew?: false,
      resolved_ref: nil,
      initial_repo: "",
      initial_target: linked.target,
      params: %{
        "pr_url" => linked[:draft] || "",
        "repo" => pr.repo,
        "number" => to_string(pr.number),
        "target" => linked.target
      },
      wake_on: linked[:wake_on] || PrWatchView.default_wake_on(),
      repos: [],
      targets:
        if(linked.target == "",
          do: [],
          else: [
            %{
              value: linked.target,
              label: linked.name,
              mark: linked.mark,
              kind_label: linked.instance,
              target_kind: linked.kind
            }
          ]
        ),
      target_cleared_reason: nil,
      error: nil
    }
  end

  defp open_there(%{assigns: %{linked: linked}} = socket) do
    sheet = linked_sheet(linked)
    socket |> assign(sheet: sheet) |> validate_there(sheet.params) |> ask_form()
  end

  defp older(name),
    do:
      Reach.no_acts(
        name,
        "#{name} runs an older Ontic, which takes a link alone. Update it there to pick a repository or somebody else."
      )

  defp validate_there(socket, incoming, targets \\ nil) do
    %{sheet: sheet, linked: linked} = socket.assigns

    sheet =
      validate_sheet(sheet, incoming,
        targets: targets || sheet.targets,
        find_existing: &find_existing_there(linked.instance, &1, &2, &3)
      )

    assign(socket, sheet: sheet)
  end

  # Who can wake depends on the repository, so it asks once for each one they picked.
  defp ask_form(%{assigns: %{linked: %{form?: true} = linked, sheet: sheet}} = socket) do
    %{"repo" => repo, "number" => number, "target" => target} = sheet.params
    # A link names its repository once it is whole.
    repo = if sheet.mode == "repo" or number != "", do: repo, else: ""

    if socket.assigns[:asked] == repo do
      socket
    else
      socket
      |> assign(asked: repo, sheet: %{sheet | note: "Asking #{linked.instance} who can wake."})
      |> start_async(:form, fn -> Remote.get_watch_form(linked.instance, repo, target) end)
    end
  end

  defp ask_form(socket), do: socket

  defp watch_there(%{assigns: %{sheet: sheet, linked: %{instance: instance}}} = socket) do
    %{"pr_url" => url, "repo" => repo, "number" => typed, "target" => target} = sheet.params
    number = positive(typed)

    with {:ok, {kind, ref}} <- parse_target(target),
         :ok <- validate_watch_input(sheet.mode, false, String.trim(url), repo, number) do
      body = %{
        "target_kind" => to_string(kind),
        "target_ref" => ref,
        "repo" => if(sheet.mode == "link", do: String.trim(url), else: repo),
        "number" => if(sheet.mode == "repo", do: number),
        "wake_on" => sheet.wake_on
      }

      start_async(socket, :watch_there, fn -> Remote.operate_pr_watch(instance, :watch, body) end)
    else
      {:error, words} -> assign(socket, sheet: %{sheet | error: words})
    end
  end

  defp find_existing_there(instance, repo, number, target) do
    with {number, ""} <- Integer.parse(to_string(number)),
         {:ok, {kind, ref}} <- parse_target(target) do
      for(
        %{repo_slug: slug, pr_number: ^number, watches: watches} <-
          instance |> Store.get() |> List.wrap() |> Remote.pr_watches(),
        String.downcase(slug) == String.downcase(repo),
        watch <- watches,
        do: watch
      )
      |> Enum.find(
        &(&1.status == :active and &1.target_kind == kind and to_string(&1.target_ref) == ref)
      )
    else
      _none -> nil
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
  detecting whether the target already has an active watch (renewal mode). A linked machine's
  sheet brings its `:targets`.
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
      Keyword.get_lazy(opts, :targets, fn ->
        PrWatchView.load_eligible_targets(repo_domain, focus, resolved_repo,
          selected_target: requested_target
        )
      end)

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

    parsed_number = positive(raw_number)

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

  @doc """
  What stays when they pick another machine: the ticks and the pull request, as its link.
  """
  @spec typed(map(), map()) :: %{draft: String.t(), wake_on: [String.t()]}
  def typed(%{params: params} = sheet, incoming) do
    %{"pr_url" => url, "repo" => repo, "number" => number} = Map.merge(params, incoming)

    link =
      if sheet.mode == "repo" and String.contains?(repo, "/") and positive(number),
        do: "https://github.com/#{repo}/pull/#{number}",
        else: url

    ticks =
      if incoming["wake_on_present"],
        do: List.wrap(incoming["wake_on"]),
        else: sheet.wake_on

    %{draft: link, wake_on: ticks}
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
        linked: linked(Map.get(assigns, :linked))
      )

    # The page draws the one of a linked thread only while it is open.
    socket =
      if socket.assigns.linked && socket.assigns.sheet == nil,
        do: open_there(socket),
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

  # Another machine opens its own sheet, with what they typed.
  def handle_event(
        "validate_watch",
        %{"watch" => %{"machine" => name} = incoming},
        %{assigns: %{linked: %{instance: was}}} = socket
      )
      when name != was do
    send(self(), {:watch_pr_machine, name, typed(socket.assigns.sheet, incoming)})
    {:noreply, socket}
  end

  def handle_event("validate_watch", %{"watch" => incoming}, %{assigns: %{linked: %{}}} = socket),
    do: {:noreply, socket |> validate_there(incoming) |> ask_form()}

  def handle_event("save_watch", %{"watch" => incoming}, %{assigns: %{linked: %{}}} = socket),
    do: {:noreply, socket |> validate_there(incoming) |> watch_there()}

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
  def handle_async(:form, {:ok, {:ok, %{repos: repos, targets: targets}}}, socket) do
    sheet = %{socket.assigns.sheet | repos: repos, note: nil}
    {:noreply, socket |> assign(sheet: sheet) |> validate_there(sheet.params, targets)}
  end

  # The next change asks again.
  def handle_async(:form, answer, %{assigns: %{sheet: sheet, linked: %{instance: name}}} = socket) do
    note =
      if answer == {:ok, {:error, :offline}},
        do: Reach.away(name),
        else: "#{name} did not say who can wake. Open this again to ask again."

    {:noreply, assign(socket, asked: nil, sheet: %{sheet | note: note})}
  end

  def handle_async(
        :watch_there,
        {:ok, {:ok, %{"repo_slug" => repo, "pr_number" => number}}},
        socket
      ) do
    renew? = socket.assigns.sheet.renew?
    send(self(), {:watch_pr_started, %{repo_slug: repo, pr_number: number}, renew?})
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

  @doc "The domain of the repository `slug`, by the project among `repos` that has it, else by its owner."
  @spec repo_domain_for(String.t(), [map()]) :: :work | :personal | nil
  def repo_domain_for("", _repos), do: nil

  def repo_domain_for(slug, repos) do
    case Enum.find(repos, &(&1.slug == slug)) do
      %{domain: dom} -> dom
      nil -> if String.contains?(slug, "/"), do: PrWatcher.repo_domain(slug), else: nil
    end
  end

  defp positive(text) do
    case Integer.parse(text) do
      {n, ""} when n > 0 -> n
      _none -> nil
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
