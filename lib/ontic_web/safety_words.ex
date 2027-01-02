defmodule OnticWeb.SafetyWords do
  @moduledoc """
  What `Ontic.Safety` read, in the sentences of the Safety page
  (ontic.web.shell.req.safety_page).
  """
  import OnticWeb.Components.Marks, only: [domain_word: 1]

  alias Ontic.{Instances, Safety}
  alias OnticWeb.ShellComponents

  @asking "Agents ask before they change a file or run a command that does more than read."
  @unasked "Ontic's own tools, and what you allowed before, run without asking."
  @codex "Codex works in its own folder without asking."
  @grok "Grok does not ask when its own profile approves every tool."
  @some_ask "Some MCP actions still ask."
  @links_keep "Existing links keep what they may do."
  @setup_pages "Setup pages of linked machines that open in here run with your rights."

  @doc "The heading of the card on top."
  @spec heading(Safety.t()) :: String.t()
  def heading(state) do
    case Safety.closest(state) do
      :open -> "Closest to Open"
      :standard -> "Closest to Standard"
    end
  end

  @doc "How agents run and what links may do: the first line of the card on top, then the rest."
  @spec summary(Safety.t()) :: [String.t()]
  def summary(state), do: [now(state) | meaning(Safety.closest(state), state)]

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
    {false, grok("#{asks} #{unasked(state)}", state)}
  end

  def free(%{free: %{agents: 0, total: total, others: others}} = state),
    do:
      {others != [] or (total == 0 and state.new_agents == :run_free), grok(count(state), state)}

  def free(%{free: %{agents: free, total: total}} = state) do
    asking = total - free
    ask = if asking == 1, do: "1 agent asks first.", else: "#{asking} agents ask first."
    {true, grok("#{count(state)} #{ask}", state)}
  end

  @doc "What an agent that asks can start, and turn on."
  @spec ask_first(boolean()) :: String.t()
  def ask_first(true),
    do: "They can start a worker or a thread that runs free, and turn on Run free for an agent."

  def ask_first(false),
    do: "What they start asks too. They cannot turn on Run free or terminals."

  defp grok(words, %{asks_on_grok?: true}), do: "#{words} #{@grok}"
  defp grok(words, _state), do: words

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

  def servers(things) do
    {agents, rest} = Enum.split_with(things, &(&1.kind == :agent))

    counts =
      for kind <- [:thread, :worker, :helper],
          n = Enum.count(rest, &(&1.kind == kind)),
          n > 0,
          do: if(n == 1, do: "one #{kind}", else: "#{n} #{kind}s")

    who = ShellComponents.names(named(agents, "agents") ++ counts)
    "#{upper(who)} can use #{own_servers()}."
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
