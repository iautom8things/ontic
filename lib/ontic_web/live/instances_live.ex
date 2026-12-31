defmodule OnticWeb.InstancesLive do
  @moduledoc """
  /instances: this machine's environment for agents, on four URL tabs
  (ontic.web.shell.req.instances_page), each a page of Settings with its
  own entry in the side nav. Machines shows the local instance:
  its profile setup, a summary of its profiles, mcpd, with Check now, and
  under it each peer from `Ontic.Fleet.Store`,
  live from the `fleet` topic, whose drawer `?item=<name>` opens. A failing
  peer's state opens a popover with Retry and Diagnose. Check now and Retry
  read peers.json and the peers' keys again (`Ontic.Fleet.Manager`).
  Profiles leads with Ontic's own model, its pick and its runs, with Change
  (ontic.house.req.settings_card), then has one card per harness with its switch
  (`Ontic.Instances.Harnesses`), how to install it when it is not here, and a
  row per profile: its domain, its sign-in state and weekly headroom from
  `Ontic.Logins.windows/1`, and inline controls for its domain, availability and note
  (ontic.web.shell.req.instances_profiles). Add a profile shows the
  profile manager commands that make one. Skills lists the shared skills
  grouped Active, Manual only and Hidden in Ontic and names their folder,
  and MCP lists the harnesses with their canaries, then mcpd's
  mounts with their fences and wiring; both mark what a reporting peer
  lacks (ontic.web.shell.req.instances_drift). `?item=<name>` opens a
  skill's or a mount's drawer.

  Everything shown comes from `Ontic.HostCatalog`'s snapshot, the mcpd
  poller's table, the canary cache, agent-usage's cached limits and the
  peers' snapshots. Link a machine opens
  `OnticWeb.InstancesLive.LinkSheet`, which writes the link's files.
  Profile settings live in `Ontic.Domains`.
  """
  use OnticWeb, :live_view

  import Ecto.Query, only: [from: 2]
  import OnticWeb.ShellComponents, only: [page_head: 1, settings_page: 1]
  import OnticWeb.InstancesComponents

  alias Ontic.{
    Agents,
    Canary,
    Domains,
    HostCatalog,
    House,
    ImageGen,
    Instances,
    Logins,
    Repo,
    Workers
  }

  alias Ontic.Fleet.{AgentRpc, Links, Manager, Outbox, Peer, Remote, RemoteNotify, Store}
  alias Ontic.Flows.Run
  alias Ontic.Instances.Harnesses
  alias Ontic.Mcp.Servers
  alias Ontic.Mcpd.Poller
  alias Ontic.Ops.Capacity.Weight
  alias Ontic.Tools.Status
  alias OnticWeb.UpdateComponents
  alias Phoenix.LiveView.AsyncResult

  require Logger

  @tabs ~w(machines profiles skills mcp)
  @actor :owner
  @harnesses [:claude, :codex, :antigravity, :grok]

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    loaded? = connected?(socket)

    socket =
      assign(socket,
        tab_request: nil,
        tab_failure: nil,
        editing_note: nil,
        loaded_tabs: MapSet.new(),
        hidden: Ontic.Runtime.Launch.hidden_skills(),
        q: "",
        tab: "machines",
        item: nil,
        problem: nil,
        link: nil,
        github: nil,
        server_sheet: nil,
        servers: {:ok, []},
        github_open?: false,
        signing: nil,
        limits: nil,
        ctx: nil,
        toast: nil,
        adding: nil,
        drift: false,
        house_edit: nil,
        image_gen_edit: nil,
        instance: Instances.local!(),
        local_build: Remote.local_build(),
        machine_update: if(loaded?, do: Ontic.Updates.Machine.watch()),
        local_workers: 0,
        local_flows: 0,
        peers: [],
        checking: MapSet.new(),
        weight: nil,
        outbox: [],
        remote_watches: [],
        domains: nil,
        pins: %{skills: %{}, mounts: %{}, profiles: %{}},
        house: nil,
        image_gen: nil,
        host: HostCatalog.snapshot(),
        programs: Harnesses.states(),
        mcpd: Poller.status(),
        canaries: %{},
        uncited: %{}
      )

    if loaded? do
      Phoenix.PubSub.subscribe(Ontic.PubSub, HostCatalog.topic())
      Phoenix.PubSub.subscribe(Ontic.PubSub, Peer.topic())
      Phoenix.PubSub.subscribe(Ontic.PubSub, Outbox.topic())
      Phoenix.PubSub.subscribe(Ontic.PubSub, House.topic())
      Phoenix.PubSub.subscribe(Ontic.PubSub, "workers")
      Phoenix.PubSub.subscribe(Ontic.PubSub, Ontic.Env.test_topic(Workers.Server.topic()))
      Phoenix.PubSub.subscribe(Ontic.PubSub, Ontic.Env.test_topic("flows"))
      HostCatalog.look()
    end

    {:ok, socket}
  end

  @impl Phoenix.LiveView
  def handle_params(params, _uri, socket) do
    tab = if params["tab"] in @tabs, do: params["tab"], else: "machines"

    # Even a cached destination supersedes any read still in flight.
    socket =
      assign(socket,
        tab: tab,
        item: params["item"],
        ctx: nil,
        tab_request: nil,
        tab_failure: nil,
        editing_note: nil
      )

    socket =
      cond do
        not connected?(socket) -> socket
        not MapSet.member?(socket.assigns.loaded_tabs, tab) -> load_tab(socket)
        tab == "mcp" -> assign(socket, servers: Servers.list())
        true -> socket
      end

    {:noreply, maybe_load_limits(socket)}
  end

  defp load_tab(%{assigns: %{tab: tab}} = socket) do
    request = {:load_tab, tab, make_ref()}

    socket
    |> assign(tab_request: request, tab_failure: nil)
    |> start_async(request, fn -> fetch_tab_data(tab) end)
  end

  defp tab_name("mcp"), do: "harnesses"
  defp tab_name(tab), do: tab

  defp maybe_load_limits(%{assigns: %{tab: "profiles", limits: nil}} = socket) do
    load_limits(socket)
  end

  defp maybe_load_limits(socket), do: socket

  defp load_limits(%{assigns: %{domains: domains}} = socket, opts \\ []) do
    if connected?(socket) do
      OnticWeb.Live.Shell.assign_windows(socket, :limits, fn ->
        Logins.windows(Keyword.put(opts, :shell_domains, domains || Domains.snapshot(nil)))
      end)
    else
      assign(socket, :limits, AsyncResult.loading())
    end
  end

  defp fetch_tab_data("machines") do
    {instance, outbox, remote_watches, local_workers, local_flows} =
      Ontic.Repo.read_many([
        &Instances.local!/0,
        &Outbox.unsent/0,
        &RemoteNotify.list_active/0,
        &Workers.active_count/0,
        &active_flows_count/0
      ])

    %{
      instance: instance,
      outbox: outbox,
      remote_watches: remote_watches,
      local_workers: local_workers,
      local_flows: local_flows,
      peers: peers(),
      weight: Weight.saved(),
      host: HostCatalog.snapshot(),
      mcpd: Poller.status()
    }
  end

  defp fetch_tab_data("profiles") do
    domains = Domains.snapshot(nil)

    {instance, agent_pins, house, image_gen} =
      Ontic.Repo.read_many([
        &Instances.local!/0,
        &pins/0,
        fn -> house_data(domains) end,
        fn -> image_gen_data(domains) end
      ])

    %{
      instance: instance,
      domains: domains,
      pins: agent_pins,
      house: house,
      image_gen: image_gen,
      peers: peers(),
      host: HostCatalog.snapshot()
    }
  end

  defp fetch_tab_data("skills") do
    {domains, agent_pins} =
      Ontic.Repo.read_many([
        fn -> Domains.snapshot(nil) end,
        &pins/0
      ])

    %{
      domains: domains,
      pins: agent_pins,
      peers: peers(),
      host: HostCatalog.snapshot()
    }
  end

  defp fetch_tab_data("mcp") do
    {domains, agent_pins} =
      Ontic.Repo.read_many([
        fn -> Domains.snapshot(nil) end,
        &pins/0
      ])

    %{
      domains: domains,
      pins: agent_pins,
      peers: peers(),
      host: HostCatalog.snapshot(),
      mcpd: Poller.status(),
      servers: Servers.list(),
      canaries: Map.new(Canary.harnesses(), &{&1, Canary.latest(&1)}),
      uncited: Status.uncited(Status.owner(DateTime.utc_now()))
    }
  end

  # Each machine with the domains its link has no agent key for. The components read no file.
  defp peers,
    do: Enum.map(Store.list(), &Map.put(&1, :keyless, AgentRpc.missing_keys(&1)))

  @impl Phoenix.LiveView
  def handle_async({:check_peer, name}, answer, socket) do
    socket = socket |> update(:checking, &MapSet.delete(&1, name)) |> assign(peers: peers())

    case answer do
      {:ok, :ok} ->
        {:noreply, socket}

      {:ok, {:error, {:refused, words}}} ->
        {:noreply, put_flash(socket, :error, words)}

      _away ->
        {:noreply, put_flash(socket, :error, "#{name} did not answer. Try again.")}
    end
  end

  def handle_async({:load_tab, tab, _} = request, result, socket) do
    case {socket.assigns.tab_request, result} do
      {^request, {:ok, data}} ->
        {:noreply,
         socket
         |> assign(data)
         |> update(:loaded_tabs, &MapSet.put(&1, tab))
         |> assign(tab_request: nil)}

      {^request, {:exit, reason}} ->
        Logger.warning("Could not load /instances tab #{tab}: #{inspect(reason)}")

        failure = %{
          what: "Loading #{tab_name(tab)}",
          error: inspect(reason),
          at: DateTime.utc_now(),
          modules: ["OnticWeb.InstancesLive"]
        }

        {:noreply, assign(socket, tab_request: nil, tab_failure: failure)}

      _stale ->
        {:noreply, socket}
    end
  end

  @impl Phoenix.LiveView
  def handle_event(
        "retry-tab",
        %{"tab" => tab},
        %{assigns: %{tab: tab, tab_failure: failure}} = socket
      )
      when not is_nil(failure),
      do: {:noreply, load_tab(socket)}

  # "Re-run acceptance on <program>" (ontic.evals.chief_rerun), with the refusals of the Run
  # button on the Handover tab, where it then opens the program's row.
  def handle_event("rerun_acceptance", %{"harness" => name}, socket) do
    with harness when harness != nil <- Enum.find(@harnesses, &(Atom.to_string(&1) == name)),
         %{project_id: id} when is_binary(id) <- Agents.get("triage-pm"),
         %{} = project <- Ontic.Projects.get(id, as: @actor) do
      socket =
        case Ontic.Evals.run(project, harness) do
          {:ok, _run} ->
            put_flash(socket, :info, "Running acceptance on #{Ontic.Harness.label(harness)}.")

          {:error, {:refused, why}} ->
            put_flash(socket, :error, String.trim_trailing(why, ".") <> ".")

          {:error, reason} ->
            Logger.warning("instances: acceptance did not start: #{inspect(reason)}")
            put_flash(socket, :error, "The acceptance run did not start. Try again.")
        end

      {:noreply, push_navigate(socket, to: ~p"/projects/#{project.slug}?tab=handover#acceptance")}
    else
      _none -> {:noreply, put_flash(socket, :error, "There is no project with test questions.")}
    end
  end

  def handle_event("retry-tab", _params, socket), do: {:noreply, socket}

  def handle_event("retry-limits", _params, %{assigns: %{tab: "profiles"}} = socket),
    do: {:noreply, load_limits(socket, force: true)}

  def handle_event("retry-limits", _params, socket), do: {:noreply, socket}

  def handle_event("check-now", _params, socket) do
    socket =
      case HostCatalog.check_now() do
        :cooldown -> put_flash(socket, :info, "Checked a few seconds ago. Nothing new yet.")
        _started_or_running -> socket
      end

    Manager.check_now()
    OnticWeb.Rail.refresh_fleet()

    {:noreply,
     socket
     |> read_host()
     |> assign(peers: peers())
     |> reload_fleet_queues()}
  end

  def handle_event("check-peer", %{"name" => name}, socket) do
    peer = Enum.find(socket.assigns.peers, &(&1.name == name))

    if peer && Remote.can?(peer, "machine_check") do
      {:noreply,
       socket
       |> update(:checking, &MapSet.put(&1, name))
       |> start_async({:check_peer, name}, fn -> Remote.check_machine(name) end)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("machine-update", params, socket),
    do: {:noreply, UpdateComponents.take(socket, params)}

  def handle_event("retry-outbox", %{"id" => id}, socket),
    do: {:noreply, queue_answer(socket, Outbox.retry_now(id), &"Retrying delivery to #{&1}.")}

  def handle_event("cancel-outbox", %{"id" => id}, socket),
    do: {:noreply, queue_answer(socket, Outbox.cancel(id), &"Cancelled message to #{&1}.")}

  def handle_event("cancel-remote-watch", %{"peer" => peer, "ref" => ref}, socket) do
    _ = RemoteNotify.cancel(peer, ref)

    {:noreply,
     socket
     |> reload_fleet_queues()
     |> put_flash(:info, "Stopped watching #{ref} on #{peer}.")}
  end

  def handle_event("peer-problem", %{"name" => name}, socket),
    do: {:noreply, assign(socket, :problem, if(socket.assigns.problem != name, do: name))}

  def handle_event("close-peer-problem", _params, socket),
    do: {:noreply, assign(socket, :problem, nil)}

  def handle_event("retry-peer", %{"name" => name}, socket) do
    Manager.check_now(name)
    OnticWeb.Rail.refresh_fleet()

    {:noreply,
     socket
     |> assign(problem: nil, peers: peers())
     |> put_flash(:info, "Trying #{name} again.")}
  end

  def handle_event("machine-weight", %{"weight" => name}, socket) do
    weight = Weight.parse(name)

    case Weight.save(weight) do
      :ok -> {:noreply, assign(socket, weight: weight)}
      {:error, text} -> {:noreply, put_flash(socket, :error, text)}
    end
  end

  def handle_event("github-accounts", _params, socket),
    do: {:noreply, assign(socket, github_open?: true, link: nil, problem: nil)}

  def handle_event("mcp-server", params, socket) do
    server =
      case Servers.list() do
        {:ok, servers} -> Enum.find(servers, &(&1.name == params["name"]))
        {:error, _shown_on_the_page} -> nil
      end

    {:noreply, assign(socket, :server_sheet, %{server: server})}
  end

  def handle_event("undo-mcp-server", %{"name" => name}, socket) do
    case Servers.restore(name) do
      :ok -> {:noreply, socket |> clear_flash() |> assign(:servers, Servers.list())}
      {:error, text} -> {:noreply, put_flash(socket, :error, text)}
    end
  end

  # The owner's links to other machines (ontic.platform.peer_links).
  def handle_event("link-machine", params, socket),
    do: {:noreply, assign(socket, link: %{name: params["name"]}, problem: nil)}

  def handle_event("undo-unlink", %{"name" => name}, socket) do
    case Links.restore(name) do
      :ok -> {:noreply, socket |> clear_flash() |> assign(peers: peers())}
      {:error, text} -> {:noreply, put_flash(socket, :error, text)}
    end
  end

  def handle_event("filter", %{"q" => q}, socket), do: {:noreply, assign(socket, :q, q)}

  def handle_event("drift-filter", %{"show" => show}, socket),
    do: {:noreply, assign(socket, :drift, show == "drift")}

  # A profile's row menu (ontic.web.shell.req.row_menus): the profile comes
  # from the cards the tab draws.
  def handle_event("ctx_open", %{"row" => "mount-row-" <> name} = params, socket) do
    ctx =
      if socket.assigns.tab == "mcp" and Enum.any?(socket.assigns.host.mounts, &(&1.name == name)) do
        row_context(params, name, [
          %{label: "Open server", icon: "hero-arrow-right-mini", patch: tab_path("mcp", name)},
          %{label: "Copy server name", icon: "hero-document-duplicate-mini", copy: name}
        ])
      end

    {:noreply, assign(socket, :ctx, ctx)}
  end

  def handle_event("ctx_open", params, socket) do
    %{host: host, domains: domains} = socket.assigns
    cards = Enum.map(Instances.enabled_harnesses(), &profile_card(&1, host, domains))
    {:noreply, assign(socket, :ctx, profile_ctx(cards, params))}
  end

  def handle_event("ctx_close", _params, socket), do: {:noreply, assign(socket, :ctx, nil)}

  def handle_event("profile-toggle", %{"disabled" => value} = params, socket)
      when value in ["true", "false"] do
    save_option(socket, params, fn pair ->
      # The row stands for the account, so for each profile signed in to it.
      for one <- Logins.same(pair), reduce: {:ok, nil} do
        {:error, _} = error -> error
        _ok -> Domains.set_profile_disabled(@actor, one, value == "true")
      end
    end)
  end

  def handle_event("edit-note", params, socket),
    do: {:noreply, assign(socket, :editing_note, profile_param(params))}

  def handle_event("cancel-note", _params, socket),
    do: {:noreply, assign(socket, :editing_note, nil)}

  def handle_event("profile-note", %{"note" => note} = params, socket) do
    save_option(socket, params, &Domains.set_profile_note(@actor, &1, note), editing_note: nil)
  end

  # A mark only picks where work starts, so it applies at once. Personal to Work
  # offers Undo.
  def handle_event("map-profile", %{"domain" => domain} = params, socket)
      when domain in ["work", "personal"] do
    profile = profile_param(params)
    was = Domains.mapped_domain(socket.assigns.domains, profile)
    domain = String.to_existing_atom(domain)

    {:noreply,
     map_profile(socket, profile, domain, if({was, domain} == {:personal, :work}, do: profile))}
  end

  def handle_event("undo-map", params, socket) do
    {:noreply, socket |> assign(:toast, nil) |> map_profile(profile_param(params), :personal)}
  end

  def handle_event("dismiss-toast", _params, socket), do: {:noreply, assign(socket, :toast, nil)}

  # The switch of a program (ontic.platform.enabled_harnesses). What runs on it goes on.
  def handle_event("switch-program", %{"harness" => name, "program" => word}, socket)
      when word in ["on", "off"] do
    case Enum.find(@harnesses, &(Atom.to_string(&1) == name)) do
      nil ->
        {:noreply, socket}

      harness ->
        case Harnesses.set(@actor, harness, word == "on") do
          :ok ->
            {:noreply, socket |> read_host() |> refresh_profiles()}

          {:error, _reason} ->
            {:noreply,
             put_flash(socket, :error, "Could not switch #{harness_text(harness)}. Try again.")}
        end
    end
  end

  def handle_event("sign-in", %{"harness" => harness, "profile" => profile}, socket) do
    program = Enum.find(Ontic.SignIns.harnesses(), &(Atom.to_string(&1) == harness))
    account = program && HostCatalog.account(socket.assigns.host, program, profile)
    signing = %{program: program, profile: profile, signed_in?: account && account.signed_in?}
    {:noreply, if(program, do: assign(socket, :signing, signing), else: socket)}
  end

  def handle_event("sign-in-new", _params, %{assigns: %{adding: %{} = adding}} = socket) do
    signing = %{program: adding.harness, name: adding.name}
    {:noreply, assign(socket, signing: signing, adding: nil)}
  end

  def handle_event("add-profile", _params, socket) do
    harness = socket.assigns.instance |> add_harnesses() |> List.first()
    {:noreply, assign(socket, :adding, %{harness: harness, name: ""})}
  end

  def handle_event("close-add-profile", _params, socket),
    do: {:noreply, assign(socket, :adding, nil)}

  def handle_event("add-profile-harness", %{"harness" => harness}, socket) do
    harness = Enum.find(add_harnesses(socket.assigns.instance), &(Atom.to_string(&1) == harness))

    {:noreply,
     if(harness && socket.assigns.adding,
       do: update(socket, :adding, &%{&1 | harness: harness}),
       else: socket
     )}
  end

  def handle_event("add-profile-name", %{"name" => name}, socket) do
    {:noreply,
     if(socket.assigns.adding,
       do: update(socket, :adding, &%{&1 | name: String.slice(name, 0, 64)}),
       else: socket
     )}
  end

  # Ontic's own model (ontic.house.req.settings_card).
  def handle_event("house-change", _params, socket) do
    pick = socket.assigns.house.pick
    {:noreply, assign(socket, :house_edit, Map.take(pick, [:harness, :profile, :model]))}
  end

  def handle_event("house-close", _params, socket),
    do: {:noreply, assign(socket, :house_edit, nil)}

  def handle_event("house-profile", %{"harness" => harness, "profile" => profile}, socket) do
    case Enum.find(socket.assigns.house.choices, &pick?(&1, harness, profile)) do
      %{} = choice ->
        models = Ontic.Harness.Models.models(choice.harness, choice.profile)
        model = socket.assigns.house_edit.model

        model =
          if choice.harness == socket.assigns.house_edit.harness and model in models,
            do: model,
            else: house_model(choice.harness, models)

        {:noreply,
         assign(socket, :house_edit, %{
           harness: choice.harness,
           profile: choice.profile,
           model: model
         })}

      _refused_or_gone ->
        {:noreply, socket}
    end
  end

  def handle_event("house-model", %{"model" => model}, socket),
    do: {:noreply, update(socket, :house_edit, &%{&1 | model: model})}

  def handle_event("house-save", _params, %{assigns: %{house_edit: %{} = edit}} = socket) do
    case House.save_pick(edit.harness, edit.profile, edit.model) do
      {:ok, _pick} ->
        {:noreply,
         socket
         |> assign(:house_edit, nil)
         |> read_house()
         |> put_flash(:info, "Ontic's model is saved.")}

      {:error, text} ->
        {:noreply, put_flash(socket, :error, text)}
    end
  end

  def handle_event("house-save", _params, socket), do: {:noreply, socket}

  # Image generation (ontic.tools.image_gen_setting): the sheet browses a
  # choice, and Save writes it.
  def handle_event("image-gen-change", _params, socket) do
    setting = socket.assigns.image_gen.setting

    editing =
      if setting.mode == :custom, do: {setting.harness, setting.profile}, else: setting.mode

    {:noreply, assign(socket, :image_gen_edit, editing)}
  end

  def handle_event("image-gen-close", _params, socket),
    do: {:noreply, assign(socket, :image_gen_edit, nil)}

  def handle_event("image-gen-pick", %{"mode" => mode} = params, socket) do
    editing =
      case mode do
        "auto" ->
          :auto

        "off" ->
          :off

        "custom" ->
          Enum.find_value(socket.assigns.image_gen.choices, fn
            %{} = choice ->
              if pick?(choice, params["harness"], params["profile"]),
                do: {choice.harness, choice.profile}

            _refused ->
              nil
          end)

        _other ->
          nil
      end

    {:noreply, if(editing, do: assign(socket, :image_gen_edit, editing), else: socket)}
  end

  def handle_event("image-gen-save", _params, %{assigns: %{image_gen_edit: edit}} = socket)
      when edit != nil do
    case ImageGen.save(edit) do
      {:ok, _setting} ->
        {:noreply,
         socket
         |> assign(:image_gen_edit, nil)
         |> read_image_gen()
         |> put_flash(:info, "Image generation is saved.")}

      {:error, text} ->
        {:noreply, put_flash(socket, :error, text)}
    end
  end

  def handle_event("image-gen-save", _params, socket), do: {:noreply, socket}

  def handle_event("check-profiles", _params, socket) do
    socket =
      case HostCatalog.check_now() do
        :cooldown -> put_flash(socket, :info, "Checked a few seconds ago. Nothing new yet.")
        _started_or_running -> socket
      end

    {:noreply, read_host(socket)}
  end

  defp save_option(socket, params, save, on_success \\ []) do
    {h, name} = pair = profile_param(params)

    if h in Instances.enabled_harnesses() and name in Map.get(socket.assigns.host.profiles, h, []) do
      case save.(pair) do
        {:ok, _} ->
          {:noreply, socket |> assign(on_success) |> refresh_profiles()}

        {:error, _} ->
          {:noreply, put_flash(socket, :error, "Could not save #{name}. Try again.")}
      end
    else
      {:noreply,
       put_flash(socket, :error, "This profile is no longer here. Check profiles again.")}
    end
  end

  defp refresh_profiles(socket) do
    socket
    |> assign(domains: Domains.snapshot(nil))
    |> read_house()
    |> read_image_gen()
    |> load_limits()
  end

  defp profile_param(%{"harness" => harness, "profile" => profile}) do
    {Enum.find(@harnesses, &(Atom.to_string(&1) == harness)), profile}
  end

  # The harnesses Add a profile offers: those the profile manager makes
  # profiles for, among the ones this host runs.
  defp add_harnesses(_instance),
    do: Enum.filter([:claude, :codex, :grok], &Instances.harness_enabled?/1)

  # Sets a profile's domain as the owner, then reads the mapping again. `undo`
  # is the profile a Personal to Work change can take back.
  defp map_profile(socket, profile, domain, undo \\ nil)
  defp map_profile(socket, {nil, _name}, _domain, _undo), do: socket

  defp map_profile(socket, {harness, name} = profile, domain, undo) do
    case Domains.AccountMarks.mark(profile, domain) do
      {:ok, _row} ->
        socket
        |> assign(domains: Domains.snapshot(nil))
        |> OnticWeb.Live.Shell.remap_usage(profile, domain)
        |> read_house()
        |> read_image_gen()
        |> assign(:toast, if(undo, do: %{harness: harness, profile: name}))
        |> then(fn socket ->
          if domain == :personal,
            do: put_flash(socket, :info, "#{name} is personal now."),
            else: socket
        end)

      {:error, reason} ->
        Logger.warning(
          "instances: mapping #{harness}:#{name} to #{domain} failed: #{inspect(reason)}"
        )

        put_flash(socket, :error, "Could not map #{name}. Try again.")
    end
  end

  @impl Phoenix.LiveView
  def handle_info({:host_catalog, :updated}, socket), do: {:noreply, read_host(socket)}
  def handle_info({:mcpd_cards, _cards}, socket), do: {:noreply, read_host(socket)}

  def handle_info({:machine_update, status}, socket),
    do: {:noreply, assign(socket, :machine_update, status)}

  def handle_info({:mcp_server, :closed}, socket),
    do: {:noreply, assign(socket, :server_sheet, nil)}

  def handle_info({:mcp_server, {:saved, name}}, socket) do
    {:noreply,
     socket
     |> assign(server_sheet: nil, servers: Servers.list())
     |> put_flash(:info, "The server #{name} is saved.")}
  end

  def handle_info({:mcp_server, {:removed, name}}, socket) do
    {:noreply,
     socket
     |> assign(server_sheet: nil, servers: Servers.list())
     |> put_flash(:info, %{
       text: "Removed #{name}.",
       undo: "undo-mcp-server",
       undo_value: %{name: name}
     })}
  end

  def handle_info({:sign_in, :closed}, socket), do: {:noreply, assign(socket, :signing, nil)}

  # The scan that the new login starts brings its row and its account.
  def handle_info({:sign_in, :done}, socket),
    do: {:noreply, assign(socket, :domains, Domains.snapshot(nil))}

  def handle_info({:github_accounts, :closed}, socket),
    do: {:noreply, assign(socket, :github_open?, false)}

  def handle_info({:github_accounts, :saved}, socket) do
    {:noreply,
     socket
     |> assign(:github, github(socket.assigns.instance))
     |> put_flash(:info, "The GitHub accounts are saved.")}
  end

  def handle_info({:machine_link, :closed}, socket), do: {:noreply, assign(socket, :link, nil)}

  # A new link still needs its SSH key let in, so the sheet stays and shows how.
  def handle_info({:machine_link, {:saved, name}}, %{assigns: %{link: link}} = socket) do
    step? = link != nil and link.name == nil and match?(%{enabled: true}, Store.get(name))

    {:noreply,
     socket
     |> assign(link: if(step?, do: %{name: name}), peers: peers())
     |> put_flash(:info, "The link to #{name} is saved.")
     |> push_patch(to: tab_path("machines"))}
  end

  def handle_info({:machine_link, {:removed, name}}, socket) do
    {:noreply,
     socket
     |> assign(link: nil, peers: peers())
     |> put_flash(:info, %{
       text: "Unlinked #{name}.",
       undo: "undo-unlink",
       undo_value: %{name: name}
     })
     |> push_patch(to: tab_path("machines"))}
  end

  def handle_info({:fleet_changed, _name, :load}, socket),
    do: {:noreply, assign(socket, :peers, peers())}

  def handle_info({:fleet_changed, _name, _kind}, socket) do
    socket = assign(socket, :peers, peers())

    {:noreply,
     if(socket.assigns.tab == "machines", do: reload_fleet_queues(socket), else: socket)}
  end

  def handle_info({:outbox_queued, _instance}, %{assigns: %{tab: "machines"}} = socket),
    do: {:noreply, reload_fleet_queues(socket)}

  def handle_info({:outbox_retry, _instance, _at}, %{assigns: %{tab: "machines"}} = socket),
    do: {:noreply, reload_fleet_queues(socket)}

  def handle_info({:house_ran, _run}, %{assigns: %{tab: "profiles"}} = socket),
    do: {:noreply, read_house(socket)}

  def handle_info({:flow_changed, _id}, %{assigns: %{tab: "machines"}} = socket),
    do: {:noreply, reload_local_activity(socket)}

  def handle_info({:flows, _msg}, %{assigns: %{tab: "machines"}} = socket),
    do: {:noreply, reload_local_activity(socket)}

  def handle_info({:workers, :activity, _}, %{assigns: %{tab: "machines"}} = socket),
    do: {:noreply, reload_local_activity(socket)}

  def handle_info({:ledger_changed, %{tables: tables}}, socket) do
    socket =
      cond do
        "profile_domains" in tables and socket.assigns.tab == "profiles" ->
          refresh_profiles(socket)

        "profile_domains" in tables and socket.assigns.tab in ["skills", "mcp"] ->
          assign(socket, domains: Domains.snapshot(nil))

        true ->
          socket
      end

    socket =
      if socket.assigns.tab == "machines" and
           ("workers" in tables or "sessions" in tables or "flow_runs" in tables),
         do: reload_local_activity(socket),
         else: socket

    {:noreply, socket}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  defp read_house(socket), do: assign(socket, :house, house_data(socket.assigns.domains))

  defp house_data(domains) do
    {pick, choices, runs_today, last_run} =
      Ontic.Repo.read_many([
        fn -> House.pick(domains) end,
        fn -> House.choices(domains) end,
        &House.runs_today/0,
        &House.last_run/0
      ])

    %{
      pick: pick,
      choices: one_each(choices, pick),
      runs_today: runs_today,
      last_run: last_run,
      note: House.note(pick, domains)
    }
  end

  defp read_image_gen(socket),
    do: assign(socket, :image_gen, image_gen_data(socket.assigns.domains))

  defp image_gen_data(domains) do
    {setting, choices} =
      Ontic.Repo.read_many([&ImageGen.setting/0, fn -> ImageGen.choices(domains) end])

    auto = ImageGen.resolve(nil, %{setting | mode: :auto}, choices)

    %{
      setting: setting,
      choices: one_each(choices, setting),
      auto: auto,
      resolved: if(setting.mode == :auto, do: auto)
    }
  end

  # Each account once, on the profile already picked where it has several.
  defp one_each(choices, %{harness: harness, profile: profile}) do
    for choice <- Logins.one_each(choices, {harness, profile}),
        do: Map.put(choice, :account, Logins.name({choice.harness, choice.profile}))
  end

  defp pick?(choice, harness, profile),
    do: Atom.to_string(choice.harness) == harness and choice.profile == profile

  # Claude's smallest model, else the profile's catalog default.
  defp house_model(:claude, models),
    do: if("haiku" in models, do: "haiku", else: List.first(models))

  defp house_model(_harness, models), do: List.first(models)

  defp read_host(socket) do
    canaries =
      if socket.assigns.tab == "mcp",
        do: Map.new(Canary.harnesses(), &{&1, Canary.latest(&1)}),
        else: socket.assigns[:canaries] || %{}

    assign(socket,
      host: HostCatalog.snapshot(),
      programs: Harnesses.states(),
      mcpd: Poller.status(),
      canaries: canaries
    )
  end

  defp queue_answer(socket, answer, words) do
    text =
      case answer do
        {:ok, instance} -> words.(instance)
        {:error, why} -> why
      end

    socket |> reload_fleet_queues() |> put_flash(:info, text)
  end

  defp reload_fleet_queues(socket) do
    assign(socket,
      outbox: Outbox.unsent(),
      remote_watches: RemoteNotify.list_active(),
      local_workers: Workers.active_count(),
      local_flows: active_flows_count()
    )
  end

  defp reload_local_activity(socket) do
    assign(socket, local_workers: Workers.active_count(), local_flows: active_flows_count())
  end

  defp active_flows_count do
    Repo.aggregate(from(r in Run, where: r.status in [:queued, :running]), :count)
  end

  # The agents that pin each skill and mount in their current definition.
  defp pins do
    agents = Agents.list()
    versions = Agents.current_versions(agents)

    for agent <- agents,
        version = versions[agent.id],
        version != nil,
        {kind, names} <- [
          skills: version.skills || [],
          mounts: version.mcpd_mounts || [],
          profiles: [{version.harness, version.profile}]
        ],
        name <- names,
        reduce: %{skills: %{}, mounts: %{}, profiles: %{}} do
      acc -> update_in(acc, [kind, Access.key(name, [])], &(&1 ++ [agent]))
    end
  end

  defp github(instance), do: for(d <- instance.domains, do: {d, Ontic.GithubAccounts.get(d)})

  @impl Phoenix.LiveView
  def render(assigns) do
    assigns =
      assign(
        assigns,
        :ready_tab,
        if(MapSet.member?(assigns.loaded_tabs, assigns.tab), do: assigns.tab)
      )

    ~H"""
    <Layouts.app
      chords={@chords}
      flash={@flash}
      look={@look}
      nav_active={@nav_active}
      current_path={@current_path}
      waiting={@waiting}
    >
      <.settings_page id="instances-page" active={@nav_active} tab={@tab}>
        <.page_head crumbs={@crumbs} show_current_crumb={false} />
        <.failure :if={@tab_failure} id="instances-failure" failure={@tab_failure}>
          Could not load {tab_name(@tab)}.
          <:retry>
            <.button id="instances-retry" size="sm" phx-click="retry-tab" phx-value-tab={@tab}>
              Retry
            </.button>
          </:retry>
        </.failure>
        <div
          :if={!@ready_tab and !@tab_failure}
          id="instances-loading"
          role="status"
          class="flex items-center gap-2 py-8 text-body-sm text-graphite"
        >
          <.spinner size="sm" /> Loading {tab_name(@tab)}
        </div>
        <.machines
          :if={@ready_tab == "machines"}
          instance={@instance}
          local_build={@local_build}
          update={@machine_update}
          local_workers={@local_workers}
          local_flows={@local_flows}
          host={@host}
          mcpd={@mcpd}
          peers={@peers}
          weight={@weight}
          outbox={@outbox}
          remote_watches={@remote_watches}
          item={@item}
          github={@github || github(@instance)}
          linking?={@link != nil}
          problem={@problem}
          checking={@checking}
        />
        <.live_component
          :if={@ready_tab == "profiles" and @signing}
          module={OnticWeb.InstancesLive.SignInSheet}
          id="sign-in-sheet-component"
          program={@signing.program}
          profile={@signing[:profile]}
          name={@signing[:name]}
          signed_in?={@signing[:signed_in?]}
        />
        <.live_component
          :if={@ready_tab == "machines" and @github_open?}
          module={OnticWeb.InstancesLive.GithubSheet}
          id="github-sheet-component"
          domains={@instance.domains}
        />
        <.live_component
          :if={@ready_tab == "machines" and @link}
          module={OnticWeb.InstancesLive.LinkSheet}
          id="link-sheet-component"
          name={@link.name}
          local_name={@instance.name}
        />
        <.profiles
          :if={@ready_tab == "profiles"}
          editing_note={@editing_note}
          host={@host}
          ctx={@ctx}
          domains={@domains}
          programs={@programs}
          domains_here={@instance.domains}
          limits={@limits}
          profile_pins={@pins.profiles}
          peers={@peers}
          work_only={Instances.work_default?()}
          adding={@adding}
          add_harnesses={add_harnesses(@instance)}
          house={@house}
          house_edit={@house_edit}
          image_gen={@image_gen}
          image_gen_edit={@image_gen_edit}
        />
        <.skills
          :if={@ready_tab == "skills"}
          host={@host}
          hidden={@hidden}
          pins={@pins.skills}
          q={@q}
          item={@item}
          peers={@peers}
          domains={@domains}
          drift={@drift}
        />
        <.mounts
          :if={@ready_tab == "mcp"}
          host={@host}
          harnesses={for %{on?: true, harness: harness} <- @programs, do: harness}
          canaries={@canaries}
          uncited={@uncited}
          mcpd={@mcpd}
          pins={@pins.mounts}
          domains={@domains}
          item={@item}
          peers={@peers}
          drift={@drift}
          servers={@servers}
        >
          <:own_servers>
            <.live_component module={OnticWeb.OwnServersSwitch} id="own-servers" chain={[:all]} />
          </:own_servers>
        </.mounts>
        <.live_component
          :if={@ready_tab == "mcp" and @server_sheet}
          module={OnticWeb.InstancesLive.McpServerSheet}
          id="mcp-server-sheet-component"
          server={@server_sheet.server}
          domains={@instance.domains}
        />
      </.settings_page>

      <.row_context :if={@ready_tab == "mcp"} id="mcp-ctx" ctx={@ctx} />

      <:toast>
        <.toast
          :if={@toast}
          id="profile-undo-toast"
          undo="undo-map"
          undo_value={%{harness: @toast.harness, profile: @toast.profile}}
          dismiss="dismiss-toast"
        >
          {@toast.profile} is work now.
        </.toast>
      </:toast>
    </Layouts.app>
    """
  end
end
