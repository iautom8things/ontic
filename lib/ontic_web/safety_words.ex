defmodule OnticWeb.SafetyWords do
  @moduledoc """
  What `Ontic.Safety` read, in the sentences of the Safety page
  (ontic.web.shell.req.safety_page). `OnticWeb.SafetySheet` has those of a preset's sheet.
  """
  import OnticWeb.Components.Marks, only: [domain_word: 1]

  alias Ontic.{Instances, Safety}
  alias Ontic.Runtime.Profiles
  alias Ontic.Safety.Presets
  alias OnticWeb.ShellComponents

  @presets %{locked: "Locked", standard: "Standard", open: "Open"}

  @titles %{
    free: "Agents run free",
    ask_first: "Agents that ask can start free ones",
    post: "Post to Slack and Jira without you",
    routines: "Start routines without you",
    domains: "Cross work and personal without you",
    programs: "Start agent programs without you",
    servers: "Use your own MCP servers",
    terminals: "Terminals",
    rights: "What each link allows",
    shared: "Projects shared over a link",
    new_links: "New links start with every right",
    setup_pages: "Linked setup pages open in here",
    linked_facts: "Linked facts count as confirmed"
  }

  @asking "Agents ask before they change a file or run a command that does more than read."
  @unasked "Ontic's own tools, and what you allowed before, run without asking."
  @codex "Codex works in its own folder without asking."
  @claude "A repo you trusted in Claude can still allow its own calls."
  @grok "Grok does not ask when its own profile approves every tool."
  @some_ask "Some MCP actions still ask."
  @links_keep "Existing links keep what they may do."
  @links_nothing "Linked machines may do nothing here."
  @setup_pages "Setup pages of linked machines that open in here run with your rights."

  @doc "The name of a preset."
  @spec preset(Presets.name()) :: String.t()
  def preset(name), do: Map.fetch!(@presets, name)

  @doc "The name of a row."
  @spec title(atom()) :: String.t()
  def title(row), do: Map.fetch!(@titles, row)

  @doc "The heading of the card on top."
  @spec heading(Safety.t()) :: String.t()
  def heading(%{preset: nil} = state), do: "Closest to #{preset(Safety.closest(state))}"

  def heading(state) do
    set = "#{Instances.name()} is set to #{preset(state.preset)}"

    case length(Presets.differs(state)) do
      0 -> set
      1 -> "#{set}, except one switch"
      n -> "#{set}, except #{n} switches"
    end
  end

  @doc "What a preset means, where the owner picks one."
  @spec about(Presets.name(), Safety.t()) :: String.t()
  def about(:locked, state), do: "#{asking(state)} #{@links_nothing}"
  def about(:standard, state), do: "#{asking(state)} #{@links_keep}"
  def about(:open, _state), do: "Agents run free. #{@some_ask} #{@links_keep}"

  @doc "What a preset means to somebody who claims Ontic, before there is an agent or a link."
  @spec first_run(:standard | :locked) :: String.t()
  def first_run(:standard) do
    asking = asking(%{codex_sandbox?: Profiles.native_policy?(:codex)})
    "#{asking} A new link starts with most rights ticked."
  end

  def first_run(:locked),
    do:
      "Agents ask in the same way, and what they start asks too. Terminals are off. " <>
        "Linked machines may do nothing until you allow it."

  defp asking(%{codex_sandbox?: true}), do: "#{@asking} #{@codex}"
  defp asking(_state), do: @asking

  @doc "How agents run and what links may do: the first line of the card on top, then the rest."
  @spec summary(Safety.t()) :: [String.t()]
  def summary(%{preset: nil} = state), do: [now(state) | meaning(Safety.closest(state), state)]
  def summary(%{preset: :locked} = state), do: [locked(state) | locked_meaning(state)]

  def summary(%{preset: :standard} = state),
    do: [
      now(state) | if(state.free.agents == 0, do: meaning(:standard, state), else: pages(state))
    ]

  def summary(%{preset: :open} = state),
    do: [now(state) | meaning(if(state.free.agents == 0, do: :standard, else: :open), state)]

  # What a changed switch makes untrue is left out, in each line.
  defp locked(%{free: %{agents: 0, others: [], total: n}} = state) when n > 0 do
    if state.links_allow?,
      do: "Agents ask first.",
      else: "Agents ask first, and linked machines may do nothing here."
  end

  defp locked(%{links_allow?: true} = state), do: count(state)
  defp locked(state), do: "#{count(state)} #{@links_nothing}"

  defp locked_meaning(state) do
    asks = if state.free.agents == 0, do: "#{@asking} #{unasked(state)}"
    starts = if not state.ask_first?, do: "What an agent starts asks too."
    terminals = if not state.terminals?, do: "Terminals are off."

    Enum.reject(
      [
        asks,
        [starts, terminals] |> Enum.reject(&is_nil/1) |> Enum.join(" "),
        "Agents still run under your account on this computer, so read what you allow."
      ],
      &(&1 in [nil, ""])
    )
  end

  @doc "A line for each row that is not as the picked preset has it."
  @spec differences(Safety.t()) :: [String.t()]
  def differences(state), do: for(row <- Presets.differs(state), do: differs(row, state))

  defp differs(:free, %{preset: :open, free: %{total: 0}} = state),
    do: "#{count(state)} Open has them run free."

  defp differs(:free, %{preset: :open, free: %{agents: free, total: total}}) do
    asking = total - free

    "#{asking} of #{total} agents #{if asking == 1, do: "asks", else: "ask"} first here. " <>
      "Open has all of them run free."
  end

  defp differs(:free, state), do: "#{count(state)} #{preset(state.preset)} has all of them ask."

  defp differs(:terminals, %{terminals?: on?} = state),
    do: "Terminals are #{word(on?)} here. #{preset(state.preset)} has them #{word(not on?)}."

  defp differs(:rights, %{links: links}) do
    who =
      case Enum.reject(links, &(&1.rights == [])) do
        # A frame names no third machine.
        [] -> "A linked machine"
        links -> some(links, "linked machines")
      end

    "#{who} may do something here. Locked has every right off."
  end

  defp differs(:shared, %{shared: shared}) do
    of = Enum.map(shared, & &1.project)

    "#{some(of, "projects")} #{if length(of) == 1, do: "is", else: "are"} shared. Locked shares none."
  end

  defp differs(:servers, %{servers: [%{kind: :all} | _picks]}),
    do: differs_for(:servers, "all agents")

  defp differs(:servers, %{servers: things}), do: differs_for(:servers, users(things))

  defp differs(row, %{grants: grants}) when is_map_key(grants, row),
    do: differs_for(row, some(grants[row], "projects and agents"))

  defp differs(row, state) do
    on? =
      Map.fetch!(
        %{
          ask_first: state.ask_first?,
          new_links: state.new_links?,
          setup_pages: state.setup_pages?,
          linked_facts: state.linked_facts?
        },
        row
      )

    "\"#{title(row)}\" is #{word(on?)} here. #{preset(state.preset)} has it #{word(not on?)}."
  end

  defp differs_for(row, who), do: "\"#{title(row)}\" is on for #{who}. Locked has it off."

  defp word(on?), do: on? |> on() |> String.downcase()

  @doc "What a row that is not as the picked preset has it is tagged with, or nil."
  @spec tag(atom(), Safety.t()) :: String.t() | nil
  def tag(row, state),
    do: if(row in Presets.differs(state), do: "Differs from #{preset(state.preset)}")

  defp now(%{free: %{agents: n, total: n}}) when n > 0,
    do: "Agents run free, and existing links keep what they may do."

  defp now(%{free: %{agents: 0, others: [], total: n}}) when n > 0,
    do: "Agents ask first, and existing links keep what they may do."

  defp now(state), do: "#{count(state)} #{@links_keep}"

  defp meaning(:open, state),
    do: [
      Enum.join(
        [
          "#{@some_ask} An agent can do what your account on this computer can do." | pages(state)
        ],
        " "
      ),
      "Slack and Jira posts wait for you, except where you allowed them."
    ]

  defp meaning(:standard, state), do: ["#{@asking} #{unasked(state)}" | pages(state)]

  # What a switch makes untrue is left out.
  defp pages(%{setup_pages?: true}), do: [@setup_pages]
  defp pages(_state), do: []

  defp unasked(%{codex_sandbox?: true}), do: "#{@unasked} #{@codex}"
  defp unasked(_state), do: @unasked

  # What runs free now. The card on top and the first row say the same.
  defp count(%{free: %{total: 0}, new_agents: :ask}), do: "No agents yet. New ones ask first."
  defp count(%{free: %{total: 0}}), do: "No agents yet. New ones run free."

  defp count(%{free: %{agents: 0, total: total, others: others}}),
    do: "All #{total} agents ask first, but #{others(others)} #{verb(others, "run")} free."

  defp count(%{free: %{agents: free, total: total, others: others}}) do
    run = "#{free} of #{total} agents #{if free == 1, do: "runs", else: "run"} free"

    if others == [],
      do: run <> ".",
      else: "#{run}, and so #{if one?(others), do: "does", else: "do"} #{others(others)}."
  end

  defp others([{kind, 1}]), do: "1 #{kind}"

  defp others(others) do
    kinds = Enum.map(others, fn {kind, _n} -> "#{kind}s" end)
    "#{sum(others)} #{ShellComponents.names(kinds)}"
  end

  defp sum(others), do: others |> Keyword.values() |> Enum.sum()
  defp one?(others), do: sum(others) == 1
  defp verb(others, word), do: if(one?(others), do: word <> "s", else: word)

  @doc "Whether anything runs free, and what that means."
  @spec free(Safety.t()) :: {boolean(), String.t()}
  def free(%{free: %{agents: n, total: n}}) when n > 0,
    do: {true, "Most tools run without asking you. #{@some_ask} This goes for all #{n} agents."}

  def free(%{free: %{agents: 0, total: n, others: []}} = state) when n > 0 do
    asks = String.replace_prefix(@asking, "Agents", "All #{n} agents")
    {false, exceptions("#{asks} #{unasked(state)}", state)}
  end

  def free(%{free: %{agents: 0, total: total, others: others}} = state),
    do:
      {others != [] or (total == 0 and state.new_agents == :run_free),
       exceptions(count(state), state)}

  def free(%{free: %{agents: free, total: total}} = state) do
    asking = total - free
    ask = if asking == 1, do: "1 agent asks first.", else: "#{asking} agents ask first."
    {true, exceptions("#{count(state)} #{ask}", state)}
  end

  @doc "What an agent that asks can start, and turn on."
  @spec ask_first(boolean()) :: String.t()
  def ask_first(true),
    do: "They can start a worker or a thread that runs free, and turn on Run free for an agent."

  def ask_first(false),
    do: "What they start asks too. They cannot turn on Run free or terminals."

  # Where an agent that asks may not ask.
  defp exceptions(words, state) do
    claude = if state.free.agents < state.free.total, do: @claude
    grok = if state.asks_on_grok?, do: @grok
    [words, claude, grok] |> Enum.reject(&is_nil/1) |> Enum.join(" ")
  end

  @doc "What the owner allowed by name to `things`, and what it means when that is nothing."
  @spec grant(:post | :routines | :domains | :programs, [Safety.thing()]) :: String.t()
  def grant(:post, []), do: "Every post waits for your sign-off."
  def grant(:routines, []), do: "Every new routine and command waits for your yes."

  def grant(:domains, []),
    do: "An agent asks you before it writes to an agent of the other domain or starts one."

  def grant(:programs, []),
    do: "An agent that asks first needs your yes to start another agent program."

  def grant(grant, things) do
    {projects, agents} = Enum.split_with(things, &(&1.kind == :project))
    inside = if projects != [], do: ["agents in " <> some(projects, "projects")], else: []
    who = ShellComponents.names(named(agents, "agents") ++ inside)
    does(grant, upper(who), match?([%{kind: :agent}], things))
  end

  defp does(:post, who, true), do: "#{who} posts without your sign-off."
  defp does(:post, who, false), do: "#{who} post without your sign-off."
  defp does(:routines, who, true), do: "#{who} starts routines and commands at once."
  defp does(:routines, who, false), do: "#{who} start routines and commands at once."

  defp does(:domains, who, true),
    do: "#{who} writes to agents of the other domain, and starts them, without asking."

  defp does(:domains, who, false),
    do: "#{who} write to agents of the other domain, and start them, without asking."

  defp does(:programs, who, true),
    do: "#{who} starts other agent programs, also when it asks first."

  defp does(:programs, who, false),
    do: "#{who} start other agent programs, also when they ask first."

  @doc "Whether a row is on, for its end."
  @spec on(boolean()) :: String.t()
  def on(true), do: "On"
  def on(false), do: "Off"

  @doc "How much of it is on, for the end of a row."
  @spec amount([Safety.thing()]) :: String.t()
  def amount([]), do: on(false)

  def amount(things) do
    case things |> Enum.map(& &1.kind) |> Enum.uniq() do
      [kind] when kind in [:project, :agent] -> many(length(things), kind)
      _mixed -> "#{length(things)} on"
    end
  end

  @doc "How many of `word`: \"1 project\", \"2 projects\"."
  @spec many(pos_integer(), atom() | String.t()) :: String.t()
  def many(1, word), do: "1 #{word}"
  def many(n, word), do: "#{n} #{word}s"

  @doc "Who can use the owner's own MCP servers."
  @spec servers([Safety.thing()]) :: String.t()
  def servers([]), do: "Agents use only the servers that Ontic gives them."

  def servers([%{kind: :all} | _picks]),
    do: "Agents can use #{own_servers()}, except where you turned them off."

  def servers(things), do: "#{upper(users(things))} can use #{own_servers()}."

  defp users(things) do
    {agents, rest} = Enum.split_with(things, &(&1.kind == :agent))

    counts =
      for kind <- [:thread, :worker, :helper],
          n = Enum.count(rest, &(&1.kind == kind)),
          n > 0,
          do: if(n == 1, do: "one #{kind}", else: "#{n} #{kind}s")

    ShellComponents.names(named(agents, "agents") ++ counts)
  end

  defp own_servers, do: "the servers you set up in Claude, Codex and Antigravity"

  @doc "What having terminals means, or having none."
  @spec terminals(boolean()) :: String.t()
  def terminals(true),
    do: "Threads have terminals. A terminal reaches everything your account can."

  def terminals(false),
    do: "No page shows a terminal and no agent gets one. What runs in an open one goes on."

  @doc "Whose rights the card of the linked machines is about, or nil with no link."
  @spec whose([Safety.link()]) :: String.t() | nil
  def whose([]), do: nil
  def whose(links), do: "What #{some(links, "linked machines")} may do on #{Instances.name()}."

  @doc "What the links allow, all of them in one line."
  @spec links([Safety.link()]) :: String.t()
  def links(links) do
    {all, rest} = Enum.split_with(links, & &1.all?)
    {none, some} = Enum.split_with(rest, &(&1.rights == []))

    [
      all != [] && "#{some(all, "linked machines")} may do everything here.",
      for(link <- some, do: "#{link.name} #{part(link)}."),
      none != [] && "#{some(none, "linked machines")} may do nothing here."
    ]
    |> List.flatten()
    |> Enum.filter(& &1)
    |> Enum.join(" ")
  end

  # What a link that allows a part comes to. The list has each right.
  defp part(%{rights: rights} = link) do
    sees =
      cond do
        :connect in rights or :ask in rights -> ["sees #{scope(link)}"]
        :write in rights -> ["writes to agents in #{scope(link)}"]
        true -> []
      end

    does =
      for {right, words} <- [start: "starts work", manage: "manages #{Instances.name()}"],
          right in rights,
          do: words

    case {sees, does} do
      {[sees], []} -> "#{sees}, and starts nothing"
      {[sees], [does]} -> "#{sees}, and #{does}"
      {sees, does} -> ShellComponents.names(sees ++ does)
    end
  end

  defp scope(%{domains: [domain], shared?: true}),
    do: "#{domain_word(domain)} plus shared projects"

  defp scope(%{domains: [domain]}), do: "#{domain_word(domain)} only"
  defp scope(%{domains: domains}), do: Enum.map_join(domains, " and ", &domain_word/1)

  @doc "Every right of one link."
  @spec rights(Safety.link()) :: String.t()
  def rights(%{rights: []}), do: "May do nothing here."

  def rights(link) do
    may = ShellComponents.names(Enum.flat_map(link.rights, &right/1))
    if Safety.sees?(link), do: "May #{may}. Sees #{scope(link)}.", else: "May #{may}."
  end

  defp right(:connect), do: ["connect to #{Instances.name()}"]
  defp right(:write), do: ["write to agents"]
  defp right(:ask), do: ["read threads", "read or change memory"]
  defp right(:start), do: ["start workers and threads"]
  defp right(:take), do: ["send work here by itself"]
  defp right(:manage), do: ["manage #{Instances.name()}"]
  defp right(:terminals), do: ["use terminals"]

  @doc "What the links get of the projects that are shared."
  @spec shared(Safety.t()) :: String.t()
  def shared(%{shared: []}), do: "No project is shared beyond the domains of a link."

  def shared(%{shared: shared, links: links} = state) do
    {used, unused} = Enum.split_with(shared, &(&1.links != []))

    also =
      for %{name: name} <- links,
          of = for(%{project: p, links: l} <- used, {^name, shares} <- l, do: {p, shares}),
          [{%{domain: domain}, shares} | _] <- [of] do
        projects = Enum.map(of, &elem(&1, 0))
        a = if length(of) == 1, do: "a #{domain} project", else: "#{domain} projects"
        "#{name} also sees #{gets(shares, some(projects, "projects"))}, #{a}."
      end

    Enum.join(also ++ unused(unused, state), " ")
  end

  defp unused([], _state), do: []

  # A frame on another machine names no third one, so it does not say that no link uses them.
  defp unused(unused, %{only: only}) do
    names = unused |> Enum.map(& &1.project) |> some("projects")
    {are, them} = if length(unused) == 1, do: {"is", "it"}, else: {"are", "them"}
    alone = if only, do: "", else: " No link uses #{them} now."
    ["#{upper(names)} #{are} shared.#{alone}"]
  end

  defp gets(:messages, of), do: "the threads and messages of #{of}"

  defp gets(:files, of),
    do: "the threads, messages, changed files and council rooms of #{of}"

  defp gets(:full, of), do: "all of #{of}"

  @doc "What the links get of one shared project, or nil where the page cannot say."
  @spec shared_with(Safety.shared(), Safety.t()) :: String.t() | nil
  def shared_with(%{links: []}, %{only: nil}), do: "No link uses it now."
  def shared_with(%{links: []}, _framed), do: nil

  def shared_with(%{links: links}, _state),
    do: Enum.map_join(links, " ", fn {name, shares} -> "#{name} sees #{gets(shares, "it")}." end)

  @doc "What the form for a new link starts with."
  @spec new_links(boolean()) :: String.t()
  def new_links(true),
    do:
      "The form starts with every right ticked, except taking work by itself. You untick what you do not want."

  def new_links(false), do: "The form starts with no right ticked. You tick what you want."

  @doc "What setup pages of linked machines may do, or where they open."
  @spec setup_pages(boolean()) :: String.t()
  def setup_pages(true), do: "They run with your rights on this machine."
  def setup_pages(false), do: "They open on that machine, never in here."

  @doc "What facts of linked machines may do here, or what they wait for."
  @spec linked_facts(boolean()) :: String.t()
  def linked_facts(true),
    do: "What you confirmed there counts here too. That machine can also end facts here."

  def linked_facts(false),
    do: "They wait for your review, and they end no fact that you confirmed here."

  # A few by name, and more by their number.
  defp some(things, word) do
    things |> named(word) |> ShellComponents.names()
  end

  defp named(things, word) when length(things) > 3, do: ["#{length(things)} #{word}"]
  defp named(things, _word), do: Enum.map(things, & &1.name)

  # "one thread" and "agents in Garden" can start a sentence, and a name stays as it is.
  defp upper("one " <> rest), do: "One " <> rest
  defp upper("agents in " <> rest), do: "Agents in " <> rest
  defp upper(words), do: words
end
