defmodule OnticWeb.InstancesLive.LinkSheet do
  @moduledoc """
  The sheet that links a machine or changes a link (ontic.platform.peer_links).
  `name` is the machine it changes, nil for a new one. It tells the page
  `{:machine_link, :closed | {:saved, name} | {:removed, name}}`.

  The shared key is typed here, sent once with Save and never drawn again. Make
  a key makes one in the browser, so it can be copied to the other machine
  before it is saved.

  In the frame of a linked machine (`OnticWeb.PageRouter`) it is the sheet of the link to that
  machine. What would cut the way that the owner came on is not there, and a save keeps it
  (ontic.decision.peer_ui_embed).

  Allow terminals here follows what the other machine may do here until the owner ticks or unticks
  it (`Ontic.Instances.may_terminal_here?/1`). While no page shows terminals, the sheet does not
  have it, and a save leaves what the link says of it as it is.

  While new links start with no right (`Ontic.Safety.Switches`), no tick brings another one with
  it, on a link that is there already too. Terminals that are not on then are saved as a no.
  """
  use OnticWeb, :live_component

  alias Ontic.Fleet.{Links, Served, Store}
  alias Ontic.Safety.Switches
  alias Ontic.Terminals
  alias OnticWeb.Paths

  require Logger

  @text ~w(name ssh_target remote_port ssh_key_path)
  @flags ~w(enabled may_call_here spillover_here whole_machine may_terminal_here accepts_offload)
  @acts ~w(write ask start)
  # What a frame comes over: the name and the key of its link, and what lets it in.
  @way ~w(name may_call_here domains whole_machine accepts_offload)
  @shares [
    {"messages", "Threads and messages", nil},
    {"files", "Also changed files and council rooms",
     "Not what an agent did step by step, its tickets, or files it did not show you."},
    {"full", "All of the project, and work in it",
     "For a project whose work is public. Threads and workers you or your agents start there run here, on a login of the domain ticked above. Activity shows what an agent read, also from a project you do not share."}
  ]

  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    {:ok,
     socket
     |> assign(assigns)
     |> assign_new(:form, fn -> Links.form(assigns.name) end)
     |> then(&assign_new(&1, :had, fn -> if(assigns.name, do: &1.assigns.form["domains"]) end))
     |> assign_new(:before_off, fn -> before_off(assigns.name) end)
     |> assign_new(:errors, fn -> %{} end)
     |> assign(:command, assigns.name && allow_command(assigns.name))}
  end

  @impl Phoenix.LiveComponent
  def handle_event("change", %{"link" => params} = event, socket) do
    touched = event |> Map.get("_target", []) |> Enum.at(1)
    errors = Map.reject(socket.assigns.errors, fn {field, _} -> field(field) == touched end)
    was = settled(socket.assigns.form)
    terminals = terminals_word(was, params["may_terminal_here"], touched)

    form =
      was
      |> merge(Map.put(params, "may_terminal_here", terminals))
      |> follow(touched, socket.assigns.before_off)
      |> again(touched, socket.assigns.before_off)
      |> whole(was)

    {:noreply, assign(socket, errors: errors, form: form)}
  end

  def handle_event("save", %{"link" => params}, socket) do
    # The last change came before this and holds whether the machine may connect, what its agents
    # may do, and the terminals. Save can be tapped while the boxes still show what they were
    # before that change turned them.
    kept = Map.take(socket.assigns.form, ["may_call_here", "agents", "may_terminal_here"])
    form = socket.assigns.form |> merge(params) |> Map.merge(kept) |> settled()

    link = %{
      name: form["name"],
      enabled: form["enabled"] == "true",
      may_call_here: form["may_call_here"] == "true",
      may_write_here: "write" in form["agents"],
      may_ask_here: "ask" in form["agents"],
      may_start_here: "start" in form["agents"],
      spillover_here: form["spillover_here"] == "true",
      whole_machine: form["whole_machine"] == "true",
      shared_projects: form["shared_projects"],
      ssh_target: form["ssh_target"],
      remote_port: form["remote_port"],
      ssh_key_path: form["ssh_key_path"],
      domains: form["domains"],
      key: if(Paths.framed?(), do: "", else: text(params["key_token"]))
    }

    link =
      if Terminals.on?() or form["may_terminal_here"] == "false",
        do: Map.put(link, :may_terminal_here, said(form["may_terminal_here"])),
        else: link

    link =
      if keeps?(socket.assigns),
        do: Map.put(link, :accepts_offload, form["accepts_offload"] == "true"),
        else: link

    case guarded(fn -> Links.save(socket.assigns.name, link) end) do
      :ok ->
        send(self(), {:machine_link, {:saved, String.trim(link.name)}})
        {:noreply, assign(socket, form: form, errors: %{})}

      {:error, errors} ->
        {:noreply, assign(socket, form: form, errors: errors)}
    end
  end

  def handle_event("remove", _params, %{assigns: %{name: name}} = socket) when is_binary(name) do
    with false <- Paths.framed?(), :ok <- Links.remove(name) do
      send(self(), {:machine_link, {:removed, name}})
      {:noreply, socket}
    else
      true -> {:noreply, socket}
      {:error, text} -> {:noreply, assign(socket, errors: %{base: text})}
    end
  end

  def handle_event("close", _params, socket) do
    send(self(), {:machine_link, :closed})
    {:noreply, socket}
  end

  # A crash would write the event, and so the key, into the log.
  defp guarded(save) do
    save.()
  catch
    kind, reason ->
      Logger.error("Saving a machine link failed: #{Exception.format_banner(kind, reason)}")
      {:error, %{base: "Ontic could not save the link. Try again."}}
  end

  # Only on this machine's own page, for one that says it is temporary, or that is ticked already.
  defp keeps?(%{name: name, form: form}) do
    is_binary(name) and Ontic.Instances.temporary_machines?() and not Paths.framed?() and
      not Ontic.Instances.temporary?() and
      (Served.temporary?(name) or form["accepts_offload"] == "true" or
         Ontic.Instances.accepts_offload?(name))
  end

  defp said(""), do: nil
  defp said(word), do: word == "true"

  # The box comes with every change of the form. It is the owner's word when they touched it, or
  # when a page that connected again brings back a tick they had taken out.
  defp terminals_word(_was, word, "may_terminal_here") when word in ["true", "false"], do: word

  defp terminals_word(was, "false", _touched) do
    if was["may_terminal_here"] == "" and terminals?(was),
      do: "false",
      else: was["may_terminal_here"]
  end

  defp terminals_word(was, _word, _touched), do: was["may_terminal_here"]

  # What the box shows, as Ontic.Instances.may_terminal_here?/1 reads the saved link.
  defp terminals?(%{"may_terminal_here" => ""} = form),
    do:
      form["may_call_here"] == "true" and
        ("start" in form["agents"] or form["whole_machine"] == "true")

  defp terminals?(form), do: form["may_terminal_here"] == "true"

  # An empty word would bring terminals with the right to start work or to manage this machine.
  defp settled(%{"may_terminal_here" => ""} = form) do
    if terminals?(form) or Switches.on?(:new_links),
      do: form,
      else: Map.put(form, "may_terminal_here", "false")
  end

  defp settled(form), do: form

  # Turning the whole machine away or letting it in answers for its agents too, so
  # nothing stays allowed unseen. Each one can be picked again after that. A link that was switched
  # off gets back what its agents could do.
  defp follow(%{"may_call_here" => "true"} = form, "may_call_here", %{
         "may_call_here" => "true",
         "agents" => agents
       }),
       do: Map.put(form, "agents", agents)

  defp follow(%{"may_call_here" => "true"} = form, "may_call_here", _had),
    do: if(Switches.on?(:new_links), do: Map.put(form, "agents", @acts), else: form)

  defp follow(form, "may_call_here", _had) do
    no = if form["may_terminal_here"] == "false", do: "false", else: ""
    Map.merge(form, %{"agents" => [], "may_terminal_here" => no})
  end

  defp follow(form, _touched, _had), do: form

  # A frame changes nothing of what lets its machine in.
  defp before_off(name), do: if(name && not Paths.framed?(), do: Links.had(name))

  # A link that was switched off both ways gets back what the machine could do here with the tick
  # that connects it again, and loses it with the tick taken out.
  defp again(%{"enabled" => "true"} = form, "enabled", %{} = had), do: Map.merge(form, had)

  defp again(form, "enabled", %{}),
    do: Map.merge(form, %{"may_call_here" => "false", "agents" => []})

  defp again(form, _touched, _had), do: form

  # A link with both domains manages this machine unless the owner says no, and one that loses
  # a domain does not until they tick it again.
  defp whole(%{"domains" => domains} = form, %{"domains" => before}) do
    cond do
      length(domains) == length(before) -> form
      length(domains) > length(before) and not Switches.on?(:new_links) -> form
      true -> Map.put(form, "whole_machine", to_string(length(domains) == 2))
    end
  end

  # A field the form hides sends nothing and keeps what it had.
  defp merge(form, params) do
    typed = for key <- @text ++ @flags, is_binary(params[key]), into: %{}, do: {key, params[key]}
    domains = for d <- List.wrap(params["domains"]), d in ["work", "personal"], do: d

    agents = for act <- List.wrap(params["agents"]), act in @acts, do: act
    shares = for {value, _, _} <- @shares, value == params["shared_projects"], do: value

    form
    |> Map.merge(typed)
    |> Map.merge(%{"domains" => domains, "agents" => agents})
    |> Map.merge(Map.new(shares, &{"shared_projects", &1}))
    |> Map.merge(if(Paths.framed?(), do: Map.take(form, @way), else: %{}))
  end

  # Which keys Save makes or takes away here, and what is left to do on the other machine.
  # `had` is what the link had before, nil for a new one.
  defp keys_line([only], nil, other, _local) do
    "Save makes two keys here: the shared one, and one for agents in #{named([only])}. " <>
      "Tick only #{named([only])} on #{other} too."
  end

  defp keys_line(_both, nil, _other, _local),
    do:
      "Save makes three keys here: the shared one, and one each for agents in Work and Personal."

  defp keys_line(domains, had, other, local) do
    # What the owner sees goes by this machine alone, what agents may by the ticks of both.
    seen =
      "You see it on #{other} right away. " <>
        "Agents need it ticked in the Ontic on #{other} too, in its link to #{local}."

    {gone, added} = {had -- domains, domains -- had}

    [
      gone != [] &&
        "Save takes the agent key for #{named(gone)} away on this machine. " <>
          "Untick it in the Ontic on #{other} too, in its link to #{local}.",
      added != [] && "Save makes an agent key for #{named(added)} here. #{seen}",
      gone == added &&
        "A new shared key also makes a new agent key for #{named(domains)}, and for nothing else."
    ]
    |> Enum.filter(& &1)
    |> Enum.join(" ")
  end

  defp named(domains), do: Enum.map_join(domains, " and ", &String.capitalize/1)

  defp field(:key), do: "key_token"
  defp field(field), do: Atom.to_string(field)

  defp text(value) when is_binary(value), do: value
  defp text(_value), do: ""

  defp allow_command(name) do
    case Store.get(name) do
      %{enabled: true, ssh_target: "" <> _} = peer -> Links.allow_command(peer)
      _off_or_gone -> nil
    end
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    assigns =
      assign(assigns,
        enabled?: assigns.form["enabled"] == "true",
        keeps?: keeps?(assigns),
        terminals?: Terminals.on?() and assigns.form["may_call_here"] == "true",
        shares: @shares,
        follows?: Switches.on?(:new_links),
        framed?: Paths.framed?(),
        this: Paths.this_machine(),
        # "Here" is the other machine for who looks at a frame.
        at: if(Paths.framed?(), do: "on #{assigns.local_name}", else: "here"),
        to: if(Paths.framed?(), do: "to #{assigns.local_name}", else: "here"),
        account: if(Paths.framed?(), do: "your account there", else: "your account"),
        other: if(assigns.form["name"] == "", do: "the other machine", else: assigns.form["name"])
      )

    ~H"""
    <div>
      <.sheet
        id="link-sheet"
        desk={:drawer}
        detents={[:large]}
        close={JS.push("close", target: @myself)}
        key={@name || "new"}
        pad={false}
        role="dialog"
        aria-labelledby="link-sheet-title"
      >
        <.form
          for={%{}}
          as={:link}
          id="link-form"
          phx-change="change"
          phx-submit="save"
          phx-target={@myself}
          autocomplete="off"
          class="grid min-h-0 flex-1 grid-cols-1 content-start gap-4 overflow-y-auto overscroll-contain px-4 pt-2 pb-safe-sheet desk:pt-3.5 desk:pb-4"
        >
          <header class="flex items-center justify-between gap-2">
            <h2 id="link-sheet-title" class="text-title font-semibold text-ink">
              {cond do
                @framed? -> "#{@local_name}'s link to #{@name}"
                @name -> "Link to #{@name}"
                true -> "Link a machine"
              end}
            </h2>
            <.icon_button
              id="link-close"
              icon="hero-x-mark-mini"
              label="Close"
              size="sm"
              phx-click={JS.push("close", target: @myself)}
            />
          </header>
          <p :if={!@framed?} id="link-other-side" class="text-body-sm text-ink-2">
            Do this in both Ontics. In the other one, name this machine
            <strong class="font-semibold text-ink">{@local_name}</strong>
            and use the same key.
          </p>
          <div :if={@errors[:base]} id="link-error" role="alert">
            <.field_error>{@errors[:base]}</.field_error>
          </div>

          <section
            :if={@command && !@framed?}
            id="link-allow"
            class="grid grid-cols-1 gap-2 rounded-lg border border-line bg-well p-3"
          >
            <h3 class="text-body-sm font-semibold text-ink">Let this machine in on {@name}</h3>
            <p class="text-meta text-graphite">
              Run this once in a terminal here, unless they connect already. The key can open Ontic's port and nothing else.
            </p>
            <code id="link-allow-command" class="font-mono text-meta wrap-anywhere text-ink">
              {@command}
            </code>
            <.button
              id="link-allow-copy"
              type="button"
              intent={:secondary}
              size="sm"
              data-copy={@command}
              class="justify-self-start"
            >
              <.icon name="hero-document-duplicate-micro" class="size-3.5" />
              <span data-copy-label>Copy</span>
            </.button>
          </section>

          <.input
            :if={!@framed?}
            id="link-name"
            name="link[name]"
            value={@form["name"]}
            label="Its name in its own Ontic"
            placeholder="annex"
            autocapitalize="none"
            spellcheck="false"
            errors={List.wrap(@errors[:name])}
          />

          <div :if={!@framed?} class="grid grid-cols-1 gap-1">
            <div id={"link-key-field-" <> (@name || "new")} phx-update="ignore" phx-hook=".LinkKey">
              <.input
                id="link-key"
                type="password"
                name="link[key_token]"
                value=""
                label={if @name, do: "New shared key", else: "Shared key"}
                placeholder={if @name, do: "Saved. Type to replace it."}
                autocomplete="new-password"
                autocapitalize="none"
                spellcheck="false"
              />
              <.button id="link-key-make" type="button" intent={:secondary} size="sm" data-make>
                Make a key
              </.button>
              <p data-made hidden class="mt-1.5 text-meta text-graphite">
                Copy it to the other machine now. Ontic never shows it again after you save.
              </p>
            </div>
            <.field_error :if={@errors[:key]}>{@errors[:key]}</.field_error>
          </div>
          <script :type={Phoenix.LiveView.ColocatedHook} name=".LinkKey">
            export default {
              mounted() {
                const field = this.el.querySelector("input")
                this.el.querySelector("[data-make]").addEventListener("click", () => {
                  const bytes = crypto.getRandomValues(new Uint8Array(32))
                  field.value = Array.from(bytes, b => b.toString(16).padStart(2, "0")).join("")
                  field.type = "text"
                  this.el.querySelector("[data-made]").hidden = false
                  field.dispatchEvent(new Event("input", {bubbles: true}))
                  field.focus()
                  field.select()
                })
              }
            }
          </script>

          <div class="grid grid-cols-1">
            <.input
              :if={!@framed?}
              id="link-may-call-here"
              type="checkbox"
              name="link[may_call_here]"
              value={@form["may_call_here"]}
              label={"Let #{@other} connect to this machine"}
            />
            <.input
              id="link-enabled"
              type="checkbox"
              name="link[enabled]"
              value={@form["enabled"]}
              label={"Connect #{@this} to #{@other}"}
            />
          </div>

          <div :if={@enabled?} id="link-ssh" class="grid grid-cols-1 gap-1">
            <.input
              id="link-ssh-target"
              name="link[ssh_target]"
              value={@form["ssh_target"]}
              label="SSH address"
              placeholder="me@annex"
              autocapitalize="none"
              spellcheck="false"
              errors={List.wrap(@errors[:ssh_target])}
            />
            <.input
              id="link-ssh-key"
              name="link[ssh_key_path]"
              value={@form["ssh_key_path"]}
              label="SSH key file"
              placeholder="Leave empty and Ontic makes one"
              autocapitalize="none"
              spellcheck="false"
              errors={List.wrap(@errors[:ssh_key_path])}
            />
            <.input
              id="link-port"
              name="link[remote_port]"
              value={@form["remote_port"]}
              label="Ontic's agent port there"
              inputmode="numeric"
              errors={List.wrap(@errors[:remote_port])}
            />
          </div>

          <.radio_list id="link-agents" legend={"What agents on #{@other} may do #{@at}"}>
            <.radio_card
              :for={
                {value, label, description} <- [
                  {"write", "Write to agents", nil},
                  {"ask", "Read threads, read and change memory",
                   "Shared projects have the same memory on both machines. A fact or decision added or ended on #{@other} is added or ended #{@at} too."},
                  {"start", "Start workers and threads", nil}
                ]
              }
              id={"link-agents-" <> value}
              name="link[agents][]"
              value={value}
              label={label}
              description={description}
              checked={value in @form["agents"]}
              multiple
              in_list
            />
          </.radio_list>
          <div :if={"start" in @form["agents"]} id="link-spillover" class="grid grid-cols-1">
            <.input
              id="link-spillover-here"
              type="checkbox"
              name="link[spillover_here]"
              value={@form["spillover_here"]}
              label={"Take work from #{@other} by itself"}
            />
            <p class="text-meta text-pretty text-graphite">
              Off, a worker comes {@to} only when someone names {@this}. On, {@other} also sends one when it is full or when Auto is picked there, and {@this} says no when it is busy.
            </p>
          </div>

          <div :if={!@framed?} class="grid grid-cols-1">
            <.radio_list id="link-domains" legend={"What #{@other} may see here"}>
              <.radio_card
                :for={{value, label} <- [{"work", "Work"}, {"personal", "Personal"}]}
                id={"link-domain-" <> value}
                name="link[domains][]"
                value={value}
                label={label}
                checked={value in @form["domains"]}
                multiple
                in_list
              />
            </.radio_list>
            <.field_error :if={@errors[:domains]}>{@errors[:domains]}</.field_error>
            <p
              :if={@form["domains"] != []}
              id="link-keys"
              class="mt-1.5 text-meta text-pretty text-graphite"
            >
              {keys_line(@form["domains"], @had, @other, @local_name)}
            </p>
          </div>

          <div :if={!@framed?} class="grid grid-cols-1">
            <.input
              id="link-whole-machine"
              type="checkbox"
              name="link[whole_machine]"
              value={@form["whole_machine"]}
              label={"Manage this machine from #{@other}"}
            />
            <p class="text-meta text-pretty text-graphite">
              Its settings, programs, logins and updates, and commands that run here.
            </p>
          </div>

          <div :if={@terminals?} id="link-terminals" class="grid grid-cols-1">
            <.input
              id="link-may-terminal-here"
              type="checkbox"
              name="link[may_terminal_here]"
              value={to_string(terminals?(@form))}
              label={"Allow terminals #{@at}"}
            />
            <p class="text-meta text-pretty text-graphite">
              <span :if={@follows?}>
                {@other} gets this with the right to start work {@at} or to manage {@this}, unless you untick it.
              </span>
              The owner on {@other} can open and use terminals {@at}. A terminal reaches everything {@account} can, also personal files.
            </p>
          </div>

          <div :if={@keeps?} id="link-copies" class="grid grid-cols-1">
            <.input
              id="link-accepts-offload"
              type="checkbox"
              name="link[accepts_offload]"
              value={@form["accepts_offload"]}
              label={"Keep copies of #{@other} here"}
            />
            <p class="text-meta text-pretty text-graphite">
              {@other} is temporary. Ontic copies its conversations, artifacts, attachments and usage to this machine, and always leaves 15&nbsp;GB free here. Off, it copies nothing more, and the copies stay.
            </p>
          </div>

          <%!-- A link with both domains sees every project. --%>
          <div :if={length(@form["domains"]) == 1} class="grid grid-cols-1">
            <.radio_list id="link-shared" legend={"What #{@other} sees of projects you share"}>
              <.radio_card
                :for={{value, label, description} <- @shares}
                id={"link-shared-" <> value}
                name="link[shared_projects]"
                value={value}
                label={label}
                description={description}
                checked={value == @form["shared_projects"]}
                in_list
              />
            </.radio_list>
            <p class="mt-1.5 text-meta text-pretty text-graphite">
              You share a project on its own page, under Autonomy. A project you do not share stays hidden.
            </p>
          </div>

          <div class="flex flex-wrap items-center justify-between gap-2">
            <.button
              :if={@name && !@framed?}
              id="link-remove"
              type="button"
              intent={:tertiary}
              phx-click="remove"
              phx-target={@myself}
            >
              Unlink
            </.button>
            <.button
              id="link-save"
              type="submit"
              intent={:primary}
              class="ml-auto"
              phx-disable-with="Saving"
            >
              {if @name, do: "Save", else: "Link"}
            </.button>
          </div>
        </.form>
      </.sheet>
    </div>
    """
  end
end
