defmodule OnticWeb.SafetyWordsTest do
  # The sentences of the Safety page, word for word.
  use ExUnit.Case, async: true

  @moduletag :web_pages
  @moduletag spec: "ontic.web.shell.req.safety_page"

  alias OnticWeb.SafetyWords

  @asks "before they change a file or run a command that does more than read. " <>
          "Ontic's own tools, and what you allowed before, run without asking."
  @claude " A repo you trusted in Claude can still allow its own calls."
  @pages "Setup pages of linked machines that open in here run with your rights."

  defp state(free, total, others, more \\ %{}) do
    Map.merge(
      %{
        preset: nil,
        free: %{agents: free, total: total, others: others},
        asks_on_grok?: false,
        codex_sandbox?: false,
        new_agents: :ask,
        grants: %{post: [], routines: [], domains: [], programs: []},
        servers: [],
        shared: [],
        links: [],
        links_allow?: false,
        ask_first?: true,
        terminals?: true,
        new_links?: true,
        setup_pages?: true,
        linked_facts?: true,
        only: nil
      },
      more
    )
  end

  defp thing(kind, name \\ nil), do: %{kind: kind, name: name, key: name}

  defp link(name, rights, more \\ %{}),
    do:
      Map.merge(
        %{name: name, rights: rights, all?: false, domains: [:work], shared?: false},
        more
      )

  test "all agents run free" do
    state = state(14, 14, thread: 3)
    assert SafetyWords.heading(state) == "Closest to Open"

    assert SafetyWords.summary(state) == [
             "Agents run free, and existing links keep what they may do.",
             "Some MCP actions still ask. An agent can do what your account on this computer can do. " <>
               @pages,
             "Slack and Jira posts wait for you, except where you allowed them."
           ]

    assert SafetyWords.free(state) ==
             {true,
              "Most tools run without asking you. Some MCP actions still ask. This goes for all 14 agents."}
  end

  @off %{
    ask_first?: false,
    terminals?: false,
    new_links?: false,
    setup_pages?: false,
    linked_facts?: false
  }

  @tag spec: "ontic.web.shell.req.safety_presets"
  test "a machine that is as its preset has it" do
    here = Ontic.Instances.name()
    open = state(14, 14, [], %{preset: :open})
    standard = state(0, 14, [], %{preset: :standard})
    locked = state(0, 14, [], Map.put(@off, :preset, :locked))

    for {state, name} <- [{open, "Open"}, {standard, "Standard"}, {locked, "Locked"}] do
      assert SafetyWords.heading(state) == "#{here} is set to #{name}"
      assert SafetyWords.differences(state) == []
    end

    assert SafetyWords.summary(open) == SafetyWords.summary(%{open | preset: nil})
    assert SafetyWords.summary(standard) == SafetyWords.summary(%{standard | preset: nil})

    assert SafetyWords.summary(locked) == [
             "Agents ask first, and linked machines may do nothing here.",
             "Agents ask " <> @asks,
             "What an agent starts asks too. Terminals are off.",
             "Agents still run under your account on this computer, so read what you allow."
           ]

    asks = "Agents ask before they change a file or run a command that does more than read."
    codex = " Codex works in its own folder without asking."
    assert SafetyWords.about(:locked, open) == asks <> " Linked machines may do nothing here."

    assert SafetyWords.about(:standard, %{open | codex_sandbox?: true}) ==
             asks <> codex <> " Existing links keep what they may do."

    assert SafetyWords.about(:open, open) ==
             "Agents run free. Some MCP actions still ask. Existing links keep what they may do."
  end

  @tag spec: "ontic.access.req.claim_preset"
  test "what the presets mean to somebody who claims Ontic" do
    asks = "Agents ask before they change a file or run a command that does more than read."
    codex = " Codex works in its own folder without asking."
    link = " A new link starts with most rights ticked."

    Ontic.TestEnv.mark_async()
    Ontic.TestEnv.put(Ontic.Instances.Config, seed_set: :home)
    assert SafetyWords.first_run(:standard) == asks <> link
    Ontic.TestEnv.put(Ontic.Instances.Config, seed_set: :starter)
    assert SafetyWords.first_run(:standard) == asks <> codex <> link

    assert SafetyWords.first_run(:locked) ==
             "Agents ask in the same way, and what they start asks too. Terminals are off. " <>
               "Linked machines may do nothing until you allow it."
  end

  @tag spec: "ontic.web.shell.req.safety_presets"
  test "a machine that differs says where, and nothing that the change made untrue" do
    here = Ontic.Instances.name()
    open = state(12, 14, [thread: 2], %{preset: :open, terminals?: false, new_links?: false})
    assert SafetyWords.heading(open) == "#{here} is set to Open, except 3 switches"

    assert SafetyWords.differences(open) == [
             "2 of 14 agents ask first here. Open has all of them run free.",
             "Terminals are off here. Open has them on.",
             "\"New links start with every right\" is off here. Open has it on."
           ]

    assert SafetyWords.tag(:terminals, open) == "Differs from Open"
    assert SafetyWords.tag(:ask_first, open) == nil

    facts = "\"Linked facts count as confirmed\" is"
    waits = state(14, 14, [], %{preset: :open, linked_facts?: false})
    assert SafetyWords.differences(waits) == [facts <> " off here. Open has it on."]
    counts = state(0, 14, [], Map.merge(@off, %{preset: :locked, linked_facts?: true}))
    assert SafetyWords.differences(counts) == [facts <> " on here. Locked has it off."]

    # What is allowed by name differs from Locked alone.
    given = %{
      grants: %{
        post: [thing(:project, "Garden"), thing(:agent, "Kip")],
        routines: [],
        domains: [],
        programs: []
      },
      servers: [thing(:thread, "Seeds")],
      links: [link("annex", []), link("harbor", [:ask])],
      links_allow?: true,
      shared: [%{project: %{name: "Letters", domain: :personal}, links: []}]
    }

    assert SafetyWords.differences(state(14, 14, [], Map.put(given, :preset, :open))) == []
    locked = state(0, 14, [thread: 1], Map.merge(Map.put(@off, :preset, :locked), given))
    assert SafetyWords.heading(locked) == "#{here} is set to Locked, except 5 switches"

    assert SafetyWords.differences(locked) == [
             "All 14 agents ask first, but 1 thread runs free. Locked has all of them ask.",
             "\"Post to Slack and Jira without you\" is on for Garden and Kip. Locked has it off.",
             "\"Use your own MCP servers\" is on for one thread. Locked has it off.",
             "harbor may do something here. Locked has every right off.",
             "Letters is shared. Locked shares none."
           ]

    # A frame names no third machine.
    framed = %{locked | links: [link("annex", [])], only: "annex"}

    assert "A linked machine may do something here. Locked has every right off." in SafetyWords.differences(
             framed
           )

    summary = SafetyWords.summary(%{locked | terminals?: true, ask_first?: true})
    assert hd(summary) == "All 14 agents ask first, but 1 thread runs free."

    refute Enum.any?(
             summary,
             &(&1 =~ "Terminals are off" or &1 =~ "nothing here" or &1 =~ "asks too")
           )

    assert hd(SafetyWords.summary(%{locked | free: %{locked.free | others: []}})) ==
             "Agents ask first."
  end

  test "with setup pages open only there, the card says nothing of them" do
    off = %{setup_pages?: false}

    for state <- [state(14, 14, [], off), state(0, 14, [], off)],
        do: refute(Enum.any?(SafetyWords.summary(state), &(&1 =~ "Setup pages")))

    assert Enum.at(SafetyWords.summary(state(14, 14, [], off)), 1) ==
             "Some MCP actions still ask. An agent can do what your account on this computer can do."
  end

  test "some agents run free" do
    state = state(12, 14, thread: 4, worker: 3, helper: 2)
    count = "12 of 14 agents run free, and so do 9 threads, workers and helpers."
    assert hd(SafetyWords.summary(state)) == count <> " Existing links keep what they may do."
    assert SafetyWords.free(state) == {true, count <> " 2 agents ask first." <> @claude}

    one = state(1, 2, [helper: 1], %{asks_on_grok?: true})
    assert SafetyWords.heading(one) == "Closest to Standard"

    assert SafetyWords.free(one) ==
             {true,
              "1 of 2 agents runs free, and so does 1 helper. 1 agent asks first." <>
                @claude <> " Grok does not ask when its own profile approves every tool."}

    assert SafetyWords.free(state(3, 4, [])) ==
             {true, "3 of 4 agents run free. 1 agent asks first." <> @claude}
  end

  test "all agents ask" do
    state = state(0, 14, [])
    assert SafetyWords.heading(state) == "Closest to Standard"

    assert SafetyWords.summary(state) == [
             "Agents ask first, and existing links keep what they may do.",
             "Agents ask " <> @asks,
             @pages
           ]

    assert SafetyWords.free(state) == {false, "All 14 agents ask " <> @asks <> @claude}

    fresh = state(0, 14, [], %{codex_sandbox?: true, asks_on_grok?: true})
    codex = " Codex works in its own folder without asking."
    assert Enum.at(SafetyWords.summary(fresh), 1) == "Agents ask " <> @asks <> codex

    assert SafetyWords.free(fresh) ==
             {false,
              "All 14 agents ask " <>
                @asks <>
                codex <> @claude <> " Grok does not ask when its own profile approves every tool."}

    assert SafetyWords.free(state(0, 14, thread: 1)) ==
             {true, "All 14 agents ask first, but 1 thread runs free." <> @claude}

    assert SafetyWords.free(state(0, 0, [])) ==
             {false, "No agents yet. New ones ask first."}

    assert SafetyWords.free(state(0, 0, [], %{new_agents: :run_free})) ==
             {true, "No agents yet. New ones run free."}
  end

  test "what was allowed by name" do
    projects = [thing(:project, "Garden"), thing(:project, "Letters")]
    kip = thing(:agent, "Kip")

    for {grant, things, says} <- [
          {:post, [], "Every post waits for your sign-off."},
          {:post, projects, "Agents in Garden and Letters post without your sign-off."},
          {:post, projects ++ [kip],
           "Kip and agents in Garden and Letters post without your sign-off."},
          {:routines, [], "Every new routine and command waits for your yes."},
          {:routines, [kip], "Kip starts routines and commands at once."},
          {:domains, [],
           "An agent asks you before it writes to an agent of the other domain or starts one."},
          {:domains, tl(projects),
           "Agents in Letters write to agents of the other domain, and start them, without asking."},
          {:programs, [],
           "An agent that asks first needs your yes to start another agent program."},
          {:programs, List.duplicate(kip, 4),
           "4 agents start other agent programs, also when they ask first."}
        ],
        do: assert(SafetyWords.grant(grant, things) == says)

    assert Enum.map([[], projects, [kip], [kip | projects]], &SafetyWords.amount/1) ==
             ["Off", "2 projects", "1 agent", "3 on"]
  end

  test "who can use the owner's MCP servers" do
    own = "can use the servers you set up in Claude, Codex and Antigravity"
    picks = [thing(:agent, "Kip"), thing(:agent, "Reed"), thing(:thread, "Seeds")]
    assert SafetyWords.servers([]) == "Agents use only the servers that Ontic gives them."
    assert SafetyWords.servers(picks) == "Kip, Reed and one thread #{own}."
    assert SafetyWords.servers([thing(:worker)]) == "One worker #{own}."

    assert SafetyWords.servers([thing(:all) | picks]) ==
             "Agents #{own}, except where you turned them off."

    assert SafetyWords.amount(picks) == "3 on"
  end

  test "what links allow" do
    here = Ontic.Instances.name()
    annex = link("annex", [:connect, :write], %{all?: true, domains: [:work, :personal]})
    harbor = link("harbor", [:connect, :write, :ask], %{shared?: true})
    nothing = link("attic", [])

    assert SafetyWords.links([annex, harbor]) ==
             "annex may do everything here. harbor sees Work plus shared projects, and starts nothing."

    assert SafetyWords.links([nothing, %{nothing | name: "barn"}]) ==
             "attic and barn may do nothing here."

    for {rights, says} <- [
          {[:connect], "sees Work only, and starts nothing"},
          {[:write], "writes to agents in Work only, and starts nothing"},
          {[:ask, :start], "sees Work only, and starts work"},
          {[:connect, :start, :manage], "sees Work only, starts work and manages #{here}"},
          {[:start], "starts work"}
        ],
        do: assert(SafetyWords.links([link("harbor", rights)]) == "harbor #{says}.")

    assert SafetyWords.rights(nothing) == "May do nothing here."

    assert SafetyWords.rights(harbor) ==
             "May connect to #{here}, write to agents, read threads and read or change memory. " <>
               "Sees Work plus shared projects."

    assert SafetyWords.whose([annex, harbor]) == "What annex and harbor may do on #{here}."
    assert SafetyWords.whose([]) == nil
  end

  test "what facts of linked machines do here" do
    assert SafetyWords.title(:linked_facts) == "Linked facts count as confirmed"

    assert SafetyWords.linked_facts(true) ==
             "What you confirmed there counts here too. That machine can also end facts here."

    assert SafetyWords.linked_facts(false) ==
             "They wait for your review, and they end no fact that you confirmed here."
  end

  test "what links get of shared projects" do
    project = fn name -> %{name: name, domain: :personal} end
    links = [link("annex", [:connect]), link("harbor", [:connect])]
    shared = fn shared -> SafetyWords.shared(state(0, 1, [], %{links: links, shared: shared})) end

    assert shared.([]) == "No project is shared beyond the domains of a link."

    for {shares, gets} <- [
          messages: "the threads and messages of Letters",
          files: "the threads, messages, changed files and council rooms of Letters",
          full: "all of Letters"
        ],
        do:
          assert(
            shared.([%{project: project.("Letters"), links: [{"harbor", shares}]}]) ==
              "harbor also sees #{gets}, a personal project."
          )

    idle = %{project: project.("Letters"), links: []}
    assert shared.([idle]) == "Letters is shared. No link uses it now."

    assert shared.([idle, %{idle | project: project.("Garden")}]) ==
             "Letters and Garden are shared. No link uses them now."

    # In a frame, a link it does not name may use it.
    framed = state(0, 1, [], %{shared: [idle], only: "annex"})
    assert SafetyWords.shared(framed) == "Letters is shared."
    assert SafetyWords.shared_with(idle, framed) == nil
    assert SafetyWords.shared_with(idle, %{framed | only: nil}) == "No link uses it now."
  end
end
