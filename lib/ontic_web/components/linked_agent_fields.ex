defmodule OnticWeb.Components.LinkedAgentFields do
  @moduledoc """
  The fields of an agent's definition that a sheet here changes on a linked machine: its
  instructions, login, model, effort and Run free, and its tools, skills and MCP servers, drawn
  with the parts of /agents. `OnticWeb.Components.LinkedAgentSheet` edits an agent with them and
  `OnticWeb.Components.LinkedNewAgent` makes one.
  """
  use OnticWeb, :html

  import OnticWeb.AgentComponents,
    only: [autonomy_fields: 1, local_mounts: 1, skills_and_mounts: 1, tool_switches: 1]

  alias Ontic.Agents.Version
  alias Ontic.Harness.Models
  alias Ontic.Mcp.Mounts
  alias OnticWeb.AgentComponents

  @autonomy ~w(set_autonomy save_autonomy_allowlists clear_autonomy_allowlist)
  @picks ~w(toggle_tool toggle_builtin add_item remove_item) ++ @autonomy

  @type choices :: %{
          :logins => [OnticWeb.ThreadLive.RemoteAgent.login()],
          :login => String.t(),
          optional(atom()) => term()
        }

  @doc "`form` with `params`. A model and effort that a new login does not offer go to what it does."
  @spec change(map(), map(), choices()) :: map()
  def change(was, params, choices) do
    form = was |> Map.merge(params) |> Map.update!("instructions", &lines/1)
    if form["login"] == was["login"], do: form, else: fit(form, choices)
  end

  @doc "The events of the switches and chips in `holds_fields/1`, for `pick/3`."
  defguard is_pick(event) when event in @picks

  @doc "What `agent` holds as fields of a form, or none from an Ontic that does not change it from here."
  @spec holds(map()) :: map()
  def holds(agent) do
    tools =
      if agent.offers,
        do: %{
          "tools" => agent.tools,
          "tools_off" => agent.tools_off,
          "builtin_tools" => agent.builtin_tools,
          "skills" => agent.skills,
          "mounts" => agent.mounts
        },
        else: %{}

    tools = if agent.autonomy, do: Map.put(tools, "autonomy", agent.autonomy), else: tools
    if agent.hosts, do: Map.put(tools, "host", agent.host), else: tools
  end

  @doc "What a tap on a switch or a chip changes of `form`."
  @spec pick(map(), String.t(), map()) :: map()
  def pick(%{"tools" => tools, "tools_off" => off}, "toggle_tool", %{"grant" => grant}) do
    %{tools: tools, tools_off: off} = AgentComponents.flip(grant, tools, off)
    %{"tools" => tools, "tools_off" => off}
  end

  def pick(%{"builtin_tools" => on?}, "toggle_builtin", _params),
    do: %{"builtin_tools" => not on?}

  def pick(form, "add_item", %{"field" => field, "item" => item})
      when is_map_key(form, "tools") do
    {key, item} = item(field, item)
    if item == "" or item in form[key], do: %{}, else: %{key => form[key] ++ [item]}
  end

  def pick(form, "remove_item", %{"field" => field, "item" => item})
      when is_map_key(form, "tools") do
    {key, item} = item(field, item)
    %{key => List.delete(form[key], item)}
  end

  def pick(%{"autonomy" => autonomy}, event, params) when event in @autonomy,
    do: %{"autonomy" => AgentComponents.pick_autonomy(autonomy, event, params)}

  def pick(_form, _event, _params), do: %{}

  defp item("skills", item), do: {"skills", String.trim(item)}
  defp item("mcpd_mounts", item), do: {"mounts", Version.normalize_mount(item)}

  @doc "Whether two forms say the same. A switch that is off and on again moved its tool to the end."
  @spec same?(map(), map()) :: boolean()
  def same?(form, other), do: sorted(form) == sorted(other)

  defp sorted(form),
    do:
      Map.new(form, fn {key, value} ->
        {key, if(is_list(value), do: Enum.sort(value), else: value)}
      end)

  defp fit(form, choices) do
    login = login(choices, form["login"])
    model = if Enum.any?(login.models, &(&1.id == form["model"])), do: form["model"]
    effort = if form["effort"] in login.efforts, do: form["effort"], else: ""
    first = with [first | _] <- login.models, do: first.id, else: ([] -> "")

    form =
      Map.merge(form, %{"login" => login.value, "model" => model || first, "effort" => effort})

    if tools = form["tools"],
      do: %{form | "tools" => Mounts.keep(tools, login.reads)},
      else: form
  end

  defp login(choices, value),
    do:
      Enum.find(choices.logins, &(&1.value == value)) ||
        Enum.find(choices.logins, &(&1.value == choices.login))

  # A browser sends a field's line breaks as CRLF.
  defp lines(text), do: String.replace(text, "\r\n", "\n")

  attr :id, :string, required: true
  attr :form, :map, required: true
  attr :choices, :map, required: true, doc: "the logins, each with its models and efforts"
  attr :saved, :map, default: nil, doc: "the agent as it is saved, whose changed fields show it"
  attr :starts, :atom, default: nil, doc: "what its Host takes: :chats, :workers or nothing"
  attr :target, :any, required: true, doc: "takes pick_permission"

  def definition_fields(assigns) do
    assigns = assign(assigns, :login, login(assigns.choices, assigns.form["login"]))

    ~H"""
    <div>
      <label for={@id <> "-instructions"} class="mb-1 block text-meta font-semibold text-ink">
        Instructions
      </label>
      <.input
        bare
        type="textarea"
        id={@id <> "-instructions"}
        name="instructions"
        value={@form["instructions"]}
        data-saved={@saved && @saved.instructions}
        rows="10"
        phx-debounce="200"
        dirty={@saved != nil and @form["instructions"] != @saved.instructions}
        class="px-3 py-2 text-body-sm"
      />
    </div>
    <div class="grid grid-cols-2 gap-3">
      <.picker
        id={@id <> "-login"}
        name="login"
        label="Login"
        value={@login.value}
        saved={@saved && @saved.login}
        options={for l <- @choices.logins, do: {l.label, l.value}}
        dirty={@saved != nil and @login.value != @saved.login}
        class="col-span-full"
        label_class="mb-1 block text-meta font-semibold text-ink"
      />
      <.picker
        id={@id <> "-model"}
        name="model"
        label="Model"
        value={@form["model"]}
        saved={@saved && @saved.model}
        options={for m <- @login.models, do: {m.label, m.id}}
        dirty={@saved != nil and @form["model"] != @saved.model}
        class=""
        label_class="mb-1 block text-meta font-semibold text-ink"
      />
      <.picker
        id={@id <> "-effort"}
        name="effort"
        label="Effort"
        value={@form["effort"]}
        saved={@saved && @saved.effort}
        options={for level <- [nil | @login.efforts], do: {Models.effort_label(level), level || ""}}
        dirty={@saved != nil and @form["effort"] != @saved.effort}
        class=""
        label_class="mb-1 block text-meta font-semibold text-ink"
      />
      <div :if={@choices.hosts} class="col-span-full">
        <.picker
          id={@id <> "-host"}
          name="host"
          label="Host"
          value={@form["host"]}
          saved={@saved && @saved.host}
          options={@choices.hosts.options}
          dirty={@saved != nil and @form["host"] != @saved.host}
          class=""
          label_class="mb-1 block text-meta font-semibold text-ink"
        />
        <p
          :if={words = host_words(@starts, @form["host"], @choices.hosts)}
          id={@id <> "-host-says"}
          class="mt-1 text-caption text-pretty text-graphite"
        >
          {words}
        </p>
      </div>
    </div>
    <div class="flex items-center justify-between gap-4">
      <div class="min-w-0">
        <label
          for={@id <> "-permission"}
          class="cursor-pointer text-meta font-semibold text-ink"
        >
          Run free
        </label>
        <p class="text-caption text-graphite">
          {if @form["permission"] == "run_free",
            do: "Tools run without asking you.",
            else: "Tool calls wait for you to allow them."}
        </p>
      </div>
      <.switch
        id={@id <> "-permission"}
        on={@form["permission"] == "run_free"}
        label="Run free"
        phx-click="pick_permission"
        phx-target={@target}
        phx-value-permission={if @form["permission"] == "run_free", do: "ask", else: "run_free"}
      />
    </div>
    """
  end

  # As on the agent's own page, in the words of the machine that has it.
  defp host_words(starts, host, %{here: here}) when starts == nil or host in ["", here], do: nil

  defp host_words(starts, host, %{here: here, options: options}) do
    # A Host that the link may not name stands under a label of its own.
    host = if List.keymember?(options, host, 0), do: host, else: "another machine"

    case starts do
      :chats ->
        "New chats start on #{host} when it has this agent too. Else they start on #{here}. Its routines and watches stay on #{here}."

      :workers ->
        "New workers start on #{host} when it has the repository and room. The others start on #{here}."
    end
  end

  attr :id, :string, required: true
  attr :form, :map, required: true
  attr :choices, :map, required: true, doc: "with the `offers` of its machine"
  attr :target, :any, required: true, doc: "takes the events of `pick/3`"

  @doc "The tools, skills and MCP servers. It has forms of its own, so it stands beside the sheet's."
  def holds_fields(assigns) do
    login = login(assigns.choices, assigns.form["login"])

    assigns =
      assign(assigns,
        login: login,
        profile: profile(login),
        tools: AgentComponents.held_tools(assigns.form["tools"], assigns.form["tools_off"])
      )

    ~H"""
    <div class="grid grid-cols-1 border-t border-line pt-1">
      <.fold id={@id <> "-tools"} label="Tools" detail={names(@tools)}>
        <.tool_switches
          groups={@choices.offers.groups}
          local_choices={@login.reads}
          tools={@form["tools"]}
          tools_off={@form["tools_off"]}
          builtin_tools={@form["builtin_tools"]}
          harness={@login.harness}
          target={@target}
        />
      </.fold>
      <.fold
        id={@id <> "-skills"}
        label="Skills and MCP servers"
        detail={names(@form["skills"] ++ @form["mounts"])}
      >
        <.skills_and_mounts
          skills={@form["skills"]}
          mounts={@form["mounts"]}
          host={@choices.offers.host}
          harness={@login.harness}
          profile={@profile}
          target={@target}
        />
        <.local_mounts
          :if={@login.reads != []}
          choices={@login.reads}
          tools={@form["tools"]}
          target={@target}
        />
      </.fold>
    </div>
    """
  end

  defp names([]), do: "None"
  defp names(names), do: Enum.join(names, ", ")

  # A login that the link may not name has none.
  defp profile(%{value: value}) do
    case String.split(value, ":", parts: 2) do
      [_harness, profile] -> profile
      [_kept] -> nil
    end
  end

  attr :id, :string, required: true
  attr :form, :map, required: true
  attr :inherits, :map, required: true, doc: "what the agent's project gives"
  attr :target, :any, required: true, doc: "takes the events of `pick/3`"

  @doc "The autonomy switches and allowlists. Like `holds_fields/1` it stands beside the sheet's form."
  def autonomy_fold(assigns) do
    ~H"""
    <.fold id={@id <> "-autonomy"} label="Autonomy" detail={autonomy(@inherits, @form["autonomy"])}>
      <.autonomy_fields autonomy={@form["autonomy"]} base={@inherits} target={@target} />
      <p class="mt-3 text-caption text-graphite">
        Inherit follows the project setting. Changes take effect on running and new sessions.
      </p>
    </.fold>
    """
  end

  defp autonomy(inherits, own) do
    on = Map.merge(inherits, own)

    case for {key, true} <- on, key != "linked_messages", do: AgentComponents.autonomy_label(key) do
      [] -> "Drafts only"
      labels -> Enum.join(labels, ", ")
    end
  end
end
