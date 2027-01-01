defmodule Ontic.Activity do
  @moduledoc """
  Every word a thread line shows about a tool call (ontic.web.threads.req.activity_copy).

  It reads a tool's name, its input and its output and answers words, with no
  process, file or database. Only the host's own service names come from config.
  The session process calls it before it stamps a tool event
  (`Ontic.Runtime.Session.Core`), so the events a page receives carry these
  words and never the raw input or output.

    * `call/2`: what a call is, from its name and input: its family, the
      clause it adds to a run's line, its done and running words, the target
      and the command head, the icon and the words an ask shows.
    * `result/4`: what came back: the hint ("40 results"), the error
      sentence, the fact refs a write recorded and the hold a draft opened.
    * `clauses/1` and `run_text/1`: a run's line ("Checked Jira, searched
      the graph, and 3 more steps"); `live_text/1`: an open run's line.
    * `command_head/1`, `past/1`, `ing/1`, `service/1`, `json_digest/1`
      and `rows/2`: the pieces the detail and the ask object read too.

  The copy tables live here and nowhere else, so changing how a line reads
  is one edit. A target, hint or error that starts with "{" or "[" after
  trimming never comes out of it.
  """

  @verbs %{
    "run" => {"ran", "running"},
    "check" => {"checked", "checking"},
    "list" => {"listed", "listing"},
    "push" => {"pushed", "pushing"},
    "pull" => {"pulled", "pulling"},
    "fetch" => {"fetched", "fetching"},
    "show" => {"showed", "showing"},
    "get" => {"got", "getting"},
    "read" => {"read", "reading"},
    "find" => {"found", "finding"},
    "search" => {"searched", "searching"},
    "install" => {"installed", "installing"},
    "build" => {"built", "building"},
    "create" => {"created", "creating"},
    "delete" => {"deleted", "deleting"},
    "remove" => {"removed", "removing"},
    "update" => {"updated", "updating"},
    "start" => {"started", "starting"},
    "stop" => {"stopped", "stopping"},
    "restart" => {"restarted", "restarting"},
    "view" => {"viewed", "viewing"},
    "verify" => {"verified", "verifying"},
    "commit" => {"committed", "committing"},
    "merge" => {"merged", "merging"},
    "rebase" => {"rebased", "rebasing"},
    "deploy" => {"deployed", "deploying"},
    "apply" => {"applied", "applying"},
    "look" => {"looked", "looking"},
    "count" => {"counted", "counting"},
    "inspect" => {"inspected", "inspecting"},
    "tail" => {"tailed", "tailing"},
    "compile" => {"compiled", "compiling"},
    "format" => {"formatted", "formatting"},
    "lint" => {"linted", "linting"},
    "wait" => {"waited", "waiting"}
  }

  # The past forms the lines below start with, back to their base form.
  @bases Map.new(@verbs, fn {base, {past, _ing}} -> {past, base} end)
         |> Map.merge(%{
           "asked" => "ask",
           "cancelled" => "cancel",
           "changed" => "change",
           "closed" => "close",
           "commented" => "comment",
           "delegated" => "delegate",
           "drafted" => "draft",
           "edited" => "edit",
           "filed" => "file",
           "labeled" => "label",
           "linked" => "link",
           "marked" => "mark",
           "messaged" => "message",
           "paused" => "pause",
           "proposed" => "propose",
           "recorded" => "record",
           "refreshed" => "refresh",
           "reopened" => "reopen",
           "replaced" => "replace",
           "reported" => "report",
           "restored" => "restore",
           "resumed" => "resume",
           "sent" => "send",
           "set" => "set",
           "traced" => "trace",
           "tracked" => "track",
           "used" => "use",
           "watched" => "watch",
           "withdrew" => "withdraw",
           "wrote" => "write"
         })

  # Foreign MCP verbs: the past form a line reads, and whether it only reads.
  @service_verbs %{
    "get" => {"Read", "Reading", :read},
    "read" => {"Read", "Reading", :read},
    "fetch" => {"Read", "Reading", :read},
    "view" => {"Read", "Reading", :read},
    "show" => {"Read", "Reading", :read},
    "describe" => {"Read", "Reading", :read},
    "search" => {"Searched", "Searching", :search},
    "find" => {"Searched", "Searching", :search},
    "query" => {"Searched", "Searching", :search},
    "lookup" => {"Searched", "Searching", :search},
    "list" => {"Listed", "Listing", :read},
    "post" => {"Sent", "Sending", :write},
    "send" => {"Sent", "Sending", :write},
    "reply" => {"Sent", "Sending", :write},
    "create" => {"Created", "Creating", :write},
    "add" => {"Created", "Creating", :write},
    "update" => {"Updated", "Updating", :write},
    "edit" => {"Updated", "Updating", :write},
    "set" => {"Updated", "Updating", :write},
    "patch" => {"Updated", "Updating", :write},
    "delete" => {"Deleted", "Deleting", :write},
    "remove" => {"Deleted", "Deleting", :write}
  }

  @services %{
    "jira" => "Jira",
    "slack" => "Slack",
    "datadog" => "Datadog",
    "sentry" => "Sentry",
    "github" => "GitHub",
    "gh" => "GitHub",
    "gmail" => "Gmail",
    "google_calendar" => "Google Calendar",
    "google_drive" => "Google Drive",
    "linear" => "Linear",
    "notion" => "Notion",
    "playwright" => "Playwright"
  }

  @aggregators ~w(mcpd)

  # Code Mode's Poll only waits on a script that is still running.
  # Grok's todo_write sends some steps by id alone. Its plan comes as an event of its own.
  @plumbing ~w(ToolSearch ListMcpResourcesTool ReadMcpResourceTool Skill look.tokens think Poll
               todo_write)

  # Other harnesses' names for the tools Claude names.
  @fact_writes ~w(ontology.assert ontology.replace ontology.link_artifact)
  @aliases %{
    "read_file" => "Read",
    "view_file" => "Read",
    "view_image" => "Read",
    "write_file" => "Write",
    "write_to_file" => "Write",
    "edit_file" => "Edit",
    "replace_file_content" => "Edit",
    "multi_replace_file_content" => "MultiEdit",
    "grep_search" => "Grep",
    "find_by_name" => "Glob",
    "list_dir" => "LS",
    "search_web" => "WebSearch",
    "web_search" => "WebSearch",
    "read_url_content" => "WebFetch",
    "update_plan" => "TodoWrite",
    "update_steps" => "TodoWrite",
    "invoke_subagent" => "Task",
    "spawn_agent" => "Task"
  }

  @shells ~w(Bash bash shell run_command execute local_shell)
  @value_flags ~w(-n --namespace --context --kubeconfig -C -c --repo -R -f --file -o --output -l
                  --selector --label -p --profile --region -u --user -m --message -b --branch
                  --cluster --limit -L --seed --since --until --project -t --target)

  @type plan_step :: %{
          content: String.t(),
          status: :pending | :in_progress | :done | :skipped | :failed
        }

  @type call :: %{
          required(:family) => atom(),
          required(:key) => term(),
          required(:verb) => String.t(),
          required(:running) => String.t(),
          required(:clause) => String.t(),
          required(:many) => String.t(),
          required(:icon) => String.t(),
          optional(atom()) => term()
        }

  ## Calls

  @doc """
  What a call is, from its tool name and input: `family`, clause `key`,
  `write?`, `plumbing?`, `shell?`, the done `verb` and `running` words,
  `prep` and `target` (with `mono?` for paths, patterns and command
  heads), the command `head`, the `icon`, the one-call `clause` and the
  n-call `many` form ("%n" stands for the count), `service`, `file`,
  `adds` and `dels`, the `ask` words and a Bash call's `said`, its
  description as written.
  """
  @spec call(String.t() | nil, term()) :: call()
  def call(name, input) do
    name = to_string(name || "")
    input = if is_map(input), do: input, else: %{}
    tool = tool_name(name)
    key = tool_key(tool)

    tool
    |> describe(input, name)
    |> Map.merge(%{tool: key, detail_refs: input_refs(key, input)})
    |> then(&Map.put_new(&1, :ask, ask_words(&1)))
    |> clean()
  end

  # Claude's mcp__<server>__<tool>, Codex's and Antigravity's names, all
  # read as {:ontic, name}, {:mcp, server, tool} or a built-in name.
  defp tool_name("mcp__" <> rest) do
    case String.split(rest, "__", parts: 2) do
      ["ontic", tool] -> {:ontic, registry(tool)}
      [server, tool] when tool != "" -> {:mcp, server, tool}
      _ -> {:builtin, rest}
    end
  end

  defp tool_name("mcp_ontic_" <> tool), do: {:ontic, registry(tool)}

  defp tool_name(name) when name in ~w(ontology_assert ontology_replace ontology_link_artifact),
    do: {:ontic, registry(name)}

  defp tool_name(name), do: {:builtin, Map.get(@aliases, name, name)}

  defp tool_key({:ontic, name}), do: name
  defp tool_key({:mcp, server, tool}), do: "mcp__#{server}__#{tool}"
  defp tool_key({:builtin, name}), do: name

  # An Ontic tool name back to its registry name: "ontology_search" reads
  # "ontology.search", and a read verb the registry lacks is dropped
  # ("ontology.get_facts" reads "ontology.facts").
  defp registry(tool) do
    tool =
      if String.contains?(tool, "."),
        do: tool,
        else: String.replace(tool, "_", ".", global: false)

    case String.split(tool, ".", parts: 2) do
      [family, rest] ->
        short = String.replace(rest, ~r/^(get|read|list|fetch)_/, "")

        if ontic_known?(tool),
          do: tool,
          else: if(ontic_known?("#{family}.#{short}"), do: "#{family}.#{short}", else: tool)

      _ ->
        tool
    end
  end

  @ontic ~w(ontology.search ontology.get ontology.neighbors ontology.facts ontology.explain
            ontology.accounts ontology.assert ontology.replace ontology.link_artifact ontology.propose_kind
            ontology.propose_link_kind ontology.report outbox.draft outbox.withdraw
            status.waiting status.agents status.workers status.sessions status.usage status.since status.project status.instances status.machine machine.switches
            workers.status workers.start workers.stop workers.message workers.propose bw.list bw.show bw.create
            bw.update bw.label bw.comment bw.close bw.reopen bw.dep bw.history conversations.read archive.search archive.read_chunk sources.read
            sources.search sources.refresh sources.propose_list projects.create projects.update agents.create
            agents.update agents.restore_version look.set_tokens look.tokens candidates.propose
            candidates.standing thread.show_file watches.create watches.list watches.cancel
            events.subscribe events.list events.recent events.update events.unsubscribe
            pr.watch pr.unwatch pr.status helpers.council
            decisions.ask decisions.withdraw commitments.track commitments.resolve routines.propose
            routines.propose_command routines.list routines.read routines.control
            terminal.list terminal.open terminal.run terminal.read terminal.send terminal.close)

  defp ontic_known?(name), do: name in @ontic

  ## Built-ins

  defp describe({:builtin, name}, _input, _raw) when name in @plumbing,
    do:
      base(:plumbing, name, "Used #{name}", "Using #{name}", "hero-wrench-micro", plumbing?: true)

  defp describe({:builtin, name}, input, _raw) when name in @shells do
    command = text(input["command"]) || text(input["CommandLine"]) || text(input["cmd"]) || ""

    case codex_action(input) do
      nil ->
        shell(command, text(input["description"]))

      # The command's head still settles a search that found nothing and titles its ask.
      action ->
        head = command_head(command)
        Map.merge(action, %{head: head, ask: shell_ask(head)})
    end
  end

  # Claude's Code Mode script. The calls it ran are calls of their own,
  # and they name the run (`clauses/1`); the script reads as one more step.
  defp describe({:builtin, "REPL"}, _input, _raw) do
    base(:script, :script, "Ran a script", "Running a script", "hero-code-bracket-micro",
      script?: true,
      many: "ran %n scripts"
    )
  end

  defp describe({:builtin, name}, input, _raw) when name in ~w(Read NotebookRead) do
    path = path(input)

    base(:file, :file, "Read", "Reading", "hero-document-text-micro",
      target: short_path(path),
      mono?: true,
      file: file(path),
      clause: "read #{file(path) || "a file"}",
      many: "read %n files"
    )
  end

  defp describe({:builtin, "Grep"}, input, _raw) do
    pattern = text(input["pattern"]) || text(input["Query"]) || text(input["query"])

    base(:code, :code, "Searched for", "Searching for", "hero-magnifying-glass-micro",
      target: pattern,
      mono?: true,
      grep: text(input["output_mode"]) || "files_with_matches",
      clause: "searched the code",
      many: "searched the code %n times"
    )
  end

  defp describe({:builtin, "Glob"}, input, _raw) do
    base(:code, :code, "Listed", "Listing", "hero-magnifying-glass-micro",
      target: text(input["pattern"]) || text(input["Pattern"]),
      mono?: true,
      clause: "searched the code",
      many: "searched the code %n times"
    )
  end

  defp describe({:builtin, "LS"}, input, _raw) do
    base(:code, :code, "Listed", "Listing", "hero-magnifying-glass-micro",
      target: short_path(path(input) || text(input["DirectoryPath"])),
      mono?: true,
      clause: "searched the code",
      many: "searched the code %n times"
    )
  end

  defp describe({:builtin, name}, input, _raw) when name in ~w(Edit MultiEdit NotebookEdit) do
    path = path(input)
    {adds, dels} = diffstat(input)
    edit(path, adds, dels)
  end

  defp describe({:builtin, "Write"}, input, _raw) do
    path = path(input)
    lines = input |> Map.get("content", input["CodeContent"]) |> count_lines()

    base(:edit, :edit, "Wrote", "Writing", "hero-pencil-square-micro",
      target: short_path(path),
      full: List.wrap(path),
      mono?: true,
      write?: true,
      file: file(path),
      adds: lines,
      dels: 0,
      clause: "created #{file(path) || "a file"}",
      many: "edited %n files"
    )
  end

  defp describe({:builtin, "apply_patch"}, input, _raw) do
    changes = changes(input)
    paths = changes |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
    {adds, dels} = Enum.reduce(changes, {0, 0}, fn {_p, a, d}, {x, y} -> {x + a, y + d} end)

    case paths do
      [] ->
        edit(nil, adds, dels)

      [one] ->
        edit(one, adds, dels)

      many ->
        n = length(many)

        base(:edit, :edit, "Edited #{n} files", "Editing #{n} files", "hero-pencil-square-micro",
          write?: true,
          adds: adds,
          dels: dels,
          files: n,
          paths: Enum.map(many, &short_path/1),
          full: many,
          clause: "edited #{n} files #{stat(adds, dels)}",
          many: "edited %n files"
        )
    end
  end

  defp describe({:builtin, "WebFetch"}, input, _raw) do
    base(:web, :web, "Read", "Reading", "hero-globe-alt-micro",
      target: short_url(text(input["url"]) || text(input["Url"]) || ""),
      clause: "read a web page",
      many: "checked the web %n times"
    )
  end

  defp describe({:builtin, "WebSearch"}, input, _raw) do
    base(:web, :web, "Searched the web", "Searching the web", "hero-globe-alt-micro",
      prep: "for",
      target: quote_query(text(input["query"]) || text(input["Query"])),
      clause: "searched the web",
      many: "checked the web %n times"
    )
  end

  defp describe({:builtin, name}, input, _raw) when name in ~w(Task Agent) do
    what = text(input["description"]) || text(input["prompt"]) || "a task"

    base(
      :agent,
      :agent,
      "Delegated: #{one_line(what)}",
      "Delegating: #{one_line(what)}",
      "hero-cpu-chip-micro",
      clause: "delegated a task",
      many: "delegated %n tasks"
    )
  end

  defp describe({:builtin, "TodoWrite"}, input, _raw) do
    steps = plan_steps(input)
    done = Enum.count(steps || [], &(&1.status == :done))

    base(:plan, :plan, "Updated the plan", "Updating the plan", "hero-queue-list-micro",
      plan: if(steps not in [nil, []], do: "#{done} of #{length(steps)} done"),
      plan_steps: steps,
      clause: "updated the plan",
      many: "updated the plan"
    )
  end

  # Codex's timer inside a turn.
  defp describe({:builtin, "sleep"}, input, _raw) do
    time = duration(input["duration_ms"]) || "a while"

    base(:wait, :wait, "Waited #{time}", "Waiting #{time}", Ontic.Icons.of(:queued),
      family: :other,
      clause: "waited #{time}",
      many: "waited %n times"
    )
  end

  defp describe({:builtin, name}, _input, _raw) do
    base({:other, name}, {:other, name}, "Used #{name}", "Using #{name}", "hero-wrench-micro",
      family: :other,
      clause: "used #{name}",
      many: "used #{name} %n times"
    )
  end

  ## Ontic's tools

  defp describe({:ontic, name}, _input, _raw) when name in @plumbing,
    do:
      base(:plumbing, name, "Read the look", "Reading the look", "hero-wrench-micro",
        plumbing?: true
      )

  defp describe({:ontic, "ontology.search"}, input, _raw),
    do: graph("Searched the graph", "Searching the graph", "for", quote_query(query(input)))

  defp describe({:ontic, "ontology.get"}, input, _raw),
    do:
      graph(
        "Looked up",
        "Looking up",
        nil,
        subject(input) || text(input["id"]) || text(input["ref"])
      )

  defp describe({:ontic, "ontology.neighbors"}, input, _raw),
    do:
      graph("Read the links of", "Reading links", nil, subject(input) || text(input["node"]),
        idle?: true
      )

  defp describe({:ontic, "ontology.facts"}, input, _raw),
    do: graph("Read facts", "Reading facts", "about", subject(input), idle?: true)

  defp describe({:ontic, "ontology.accounts"}, _input, _raw),
    do: graph("Listed the project's accounts", "Listing the project's accounts", nil, nil)

  defp describe({:ontic, "ontology.explain"}, input, _raw),
    do: graph("Traced", "Tracing", nil, text(input["fact"]) || text(input["ref"]), mono?: true)

  defp describe({:ontic, "ontology.assert"}, input, _raw) do
    ontic_write("ontology.assert", "Recorded a fact", "Recording a fact", "hero-share-micro",
      prep: "about",
      target: subject(input),
      idle?: true,
      clause: "recorded a fact",
      many: "recorded %n facts"
    )
  end

  defp describe({:ontic, "ontology.replace"}, input, _raw) do
    ontic_write("ontology.replace", "Replaced", "Replacing", "hero-share-micro",
      target: text(input["fact"]),
      mono?: true,
      clause: "replaced a fact",
      many: "replaced %n facts"
    )
  end

  defp describe({:ontic, "ontology.link_artifact"}, input, _raw) do
    name = text(input["name"]) || text(input["title"]) || file(text(input["path"]))

    ontic_write("ontology.link_artifact", "Linked", "Linking", "hero-share-micro",
      target: name,
      clause: "linked #{name || "an artifact"}",
      many: "linked %n artifacts"
    )
  end

  defp describe({:ontic, kind}, input, _raw)
       when kind in ~w(ontology.propose_kind ontology.propose_link_kind) do
    what = if kind == "ontology.propose_kind", do: "the kind", else: "the link kind"
    key = text(input["key"]) || text(input["name"])

    ontic_write(kind, "Proposed #{what}", "Proposing", "hero-share-micro",
      target: key,
      mono?: true,
      hint: "Waits on you",
      clause: "proposed #{what} #{key}",
      many: "proposed %n kinds"
    )
  end

  defp describe({:ontic, "ontology.report"}, _input, _raw) do
    ontic_write(
      "ontology.report",
      "Reported this turn's facts to you",
      "Reporting",
      "hero-share-micro",
      clause: "reported this turn's facts to you",
      many: "reported this turn's facts to you"
    )
  end

  defp describe({:ontic, "outbox.draft"}, input, _raw) do
    to = recipient(input)
    label = draft_label(input)

    ontic_write(
      "outbox.draft",
      "Drafted a #{label}",
      "Drafting a message",
      "hero-paper-airplane-micro",
      prep: "to",
      target: to,
      clause: "drafted a #{label}" <> if(to, do: " to #{to}", else: ""),
      many: "drafted %n messages",
      ask: "#{label} to #{to || "someone"}"
    )
  end

  defp describe({:ontic, "outbox.withdraw"}, input, _raw) do
    hold = text(input["hold"])

    ontic_write("outbox.withdraw", "Withdrew", "Withdrawing", "hero-paper-airplane-micro",
      target: hold,
      mono?: true,
      clause: "withdrew #{hold || "a draft"}",
      many: "withdrew %n drafts"
    )
  end

  defp describe({:ontic, "status." <> what}, input, _raw) do
    {done, doing, target} =
      case what do
        "waiting" -> {"Checked what waits on you", "Checking what waits on you", nil}
        "agents" -> {"Listed agents", "Listing agents", nil}
        "workers" -> {"Listed workers", "Listing workers", nil}
        "sessions" -> {"Listed sessions", "Listing sessions", nil}
        "since" -> {"Read changes since", "Reading changes since", hhmm(input["since"])}
        "project" -> {"Checked", "Checking", text(input["project"]) || text(input["slug"])}
        "instances" -> {"Listed fleet instances", "Listing fleet instances", nil}
        other -> {"Checked #{other}", "Checking #{other}", nil}
      end

    base(:status, :status, done, doing, "hero-queue-list-micro",
      target: target,
      noun: if(what == "since", do: "changes", else: "items"),
      clause: "checked status",
      many: "checked status %n times"
    )
  end

  defp describe({:ontic, "workers.status"}, _input, _raw) do
    base(:status, :status, "Checked workers", "Checking workers", "hero-queue-list-micro",
      noun: "workers",
      clause: "checked status",
      many: "checked status %n times"
    )
  end

  defp describe({:ontic, "workers." <> what = tool}, input, _raw) do
    ticket = text(input["ticket"]) || text(input["ticket_ref"])
    worker = text(input["worker"]) || ticket

    {done, doing, prep, target, clause, many} =
      case what do
        "start" ->
          {"Started a worker", "Starting a worker", "on", ticket, "started a worker on #{ticket}",
           "started %n workers"}

        "stop" ->
          {"Stopped", "Stopping", nil, worker, "stopped #{worker}", "stopped %n workers"}

        _ ->
          {"Messaged", "Messaging", nil, worker, "messaged #{worker}", "messaged %n workers"}
      end

    ontic_write(tool, done, doing, "hero-queue-list-micro",
      prep: prep,
      target: target,
      noun: "workers",
      clause: clause,
      many: many
    )
  end

  defp describe({:ontic, "helpers.council"}, input, _raw) do
    ontic_write("helpers.council", "Asked a council", "Asking a council", "hero-user-group-micro",
      prep: "on",
      target: text(input["topic"]),
      clause: "asked a council",
      many: "asked %n councils"
    )
  end

  defp describe({:ontic, "watches.list"}, _input, _raw) do
    base(:status, :status, "Checked watches", "Checking watches", Ontic.Icons.of(:wakes),
      noun: "watches",
      clause: "checked status",
      many: "checked status %n times"
    )
  end

  defp describe({:ontic, "watches.create"}, input, _raw) do
    ontic_write("watches.create", "Set a watch", "Setting a watch", Ontic.Icons.of(:wakes),
      prep: "on",
      target: text(input["label"]),
      clause: "set a watch",
      many: "set %n watches"
    )
  end

  defp describe({:ontic, "watches.cancel"}, _input, _raw) do
    ontic_write(
      "watches.cancel",
      "Cancelled a watch",
      "Cancelling a watch",
      Ontic.Icons.of(:wakes),
      clause: "cancelled a watch",
      many: "cancelled %n watches"
    )
  end

  defp describe({:ontic, "events.list"}, _input, _raw) do
    base(
      :status,
      :status,
      "Checked subscriptions",
      "Checking subscriptions",
      Ontic.Icons.of(:wakes),
      noun: "subscriptions",
      clause: "checked status",
      many: "checked status %n times"
    )
  end

  defp describe({:ontic, "events.subscribe"}, input, _raw) do
    ontic_write(
      "events.subscribe",
      "Set a subscription",
      "Setting a subscription",
      Ontic.Icons.of(:wakes),
      prep: "for",
      target: text(input["provider"]),
      clause: "set a subscription",
      many: "set %n subscriptions"
    )
  end

  defp describe({:ontic, "events.recent"}, _input, _raw) do
    base(
      :status,
      :status,
      "Checked subscriptions",
      "Checking subscriptions",
      Ontic.Icons.of(:wakes),
      noun: "subscriptions",
      clause: "checked status",
      many: "checked status %n times"
    )
  end

  defp describe({:ontic, "events.update"}, _input, _raw) do
    ontic_write(
      "events.update",
      "Changed a subscription",
      "Changing a subscription",
      Ontic.Icons.of(:wakes),
      clause: "changed a subscription",
      many: "changed %n subscriptions"
    )
  end

  defp describe({:ontic, "events.unsubscribe"}, _input, _raw) do
    ontic_write(
      "events.unsubscribe",
      "Cancelled a subscription",
      "Cancelling a subscription",
      Ontic.Icons.of(:wakes),
      clause: "cancelled a subscription",
      many: "cancelled %n subscriptions"
    )
  end

  defp describe({:ontic, "pr.status"}, _input, _raw) do
    base(:status, :status, "Checked PRs", "Checking PRs", "hero-eye-micro",
      noun: "PRs",
      clause: "checked status",
      many: "checked status %n times"
    )
  end

  defp describe({:ontic, "terminal." <> act}, input, _raw)
       when act in ~w(list open run read send close) do
    command = text(input["command"])

    {verb, running, target, clause} =
      case act do
        "list" ->
          {"Looked at the terminals", "Looking at the terminals", nil, "looked at the terminals"}

        "open" ->
          {"Opened a terminal", "Opening a terminal", text(input["title"]), "opened a terminal"}

        "run" ->
          {"Used a terminal", "Using a terminal", command && one_line(command), "used a terminal"}

        "read" ->
          {"Read a terminal", "Reading a terminal", nil, "read a terminal"}

        "send" ->
          {"Pressed keys in a terminal", "Pressing keys in a terminal", nil,
           "pressed keys in a terminal"}

        "close" ->
          {"Ended a terminal", "Ending a terminal", nil, "ended a terminal"}
      end

    base(:terminal, "terminal." <> act, verb, running, "hero-command-line-micro",
      write?: act not in ~w(list read),
      prep: target && "for",
      target: target,
      mono?: act == "run",
      clause: clause,
      many: clause <> " %n times"
    )
  end

  defp describe({:ontic, "pr.watch"}, input, _raw) do
    ontic_write("pr.watch", "Watched a PR", "Watching a PR", "hero-eye-micro",
      prep: "on",
      target: pr_name(input),
      clause: "watched a PR",
      many: "watched %n PRs"
    )
  end

  defp describe({:ontic, "pr.unwatch"}, input, _raw) do
    ontic_write(
      "pr.unwatch",
      "Stopped watching a PR",
      "Stopping a PR watch",
      "hero-eye-slash-micro",
      prep: "on",
      target: pr_name(input),
      clause: "stopped watching a PR",
      many: "stopped watching %n PRs"
    )
  end

  defp describe({:ontic, "decisions.ask"}, input, _raw) do
    topic = text(input["topic"])

    ontic_write(
      "decisions.ask",
      "Asked for a decision",
      "Asking for a decision",
      "hero-scale-micro",
      prep: "on",
      target: topic,
      hint: "Waits on you",
      clause: "asked for a decision" <> if(topic, do: " on #{topic}", else: ""),
      many: "asked for %n decisions"
    )
  end

  defp describe({:ontic, "decisions.withdraw"}, input, _raw) do
    hold = text(input["hold"])

    ontic_write("decisions.withdraw", "Withdrew", "Withdrawing", "hero-scale-micro",
      target: hold,
      mono?: true,
      clause: "withdrew #{hold || "a question"}",
      many: "withdrew %n questions"
    )
  end

  defp describe({:ontic, "commitments.track"}, input, _raw) do
    summary = text(input["summary"])

    ontic_write(
      "commitments.track",
      "Tracked a commitment",
      "Tracking a commitment",
      "hero-bookmark-micro",
      target: summary,
      clause: "tracked a commitment",
      many: "tracked %n commitments"
    )
  end

  defp describe({:ontic, "commitments.resolve"}, input, _raw) do
    status = text(input["status"]) || "done"

    ontic_write(
      "commitments.resolve",
      "Marked a commitment #{status}",
      "Updating a commitment",
      "hero-check-circle-micro",
      clause: "resolved a commitment",
      many: "resolved %n commitments"
    )
  end

  defp describe({:ontic, "routines.propose"}, input, _raw) do
    name = text(input["name"])

    ontic_write(
      "routines.propose",
      "Proposed a routine",
      "Proposing a routine",
      Ontic.Icons.of(:wakes),
      target: name,
      hint: "Waits on you",
      clause: "proposed a routine" <> if(name, do: " #{name}", else: ""),
      many: "proposed %n routines"
    )
  end

  defp describe({:ontic, "routines.propose_command"}, input, _raw) do
    name = text(input["name"])

    ontic_write(
      "routines.propose_command",
      "Proposed a command",
      "Proposing a command",
      "hero-command-line-micro",
      target: name,
      hint: "Waits on you",
      clause: "proposed a command" <> if(name, do: " #{name}", else: ""),
      many: "proposed %n commands"
    )
  end

  defp describe({:ontic, "routines.list"}, _input, _raw) do
    base(:status, :status, "Listed routines", "Listing routines", Ontic.Icons.of(:wakes),
      noun: "routines",
      clause: "checked status",
      many: "checked status %n times"
    )
  end

  defp describe({:ontic, "routines.read"}, input, _raw) do
    what = if text(input["run_id"]), do: "a run", else: "a routine"

    base(:status, :status, "Read #{what}", "Reading #{what}", "hero-command-line-micro",
      noun: "runs",
      clause: "checked status",
      many: "checked status %n times"
    )
  end

  defp describe({:ontic, "routines.control"}, input, _raw) do
    {done, doing} =
      case text(input["action"]) do
        "stop" -> {"Stopped", "Stopping"}
        "pause" -> {"Paused", "Pausing"}
        "resume" -> {"Resumed", "Resuming"}
        _run -> {"Started", "Starting"}
      end

    ontic_write(
      "routines.control",
      "#{done} a routine",
      "#{doing} a routine",
      "hero-command-line-micro",
      clause: "#{String.downcase(done)} a routine",
      many: "changed %n routines"
    )
  end

  defp describe({:ontic, "bw.list"}, input, _raw) do
    base(:board, :board, "Listed tickets", "Listing tickets", "hero-ticket-micro",
      prep: "on",
      target: text(input["board"]) || text(input["project"]),
      noun: "tickets",
      clause: "checked the board",
      many: "checked the board %n times"
    )
  end

  defp describe({:ontic, "bw.show"}, input, _raw) do
    id = text(input["id"]) || text(input["ref"])

    base(:board, :board, "Read", "Reading", "hero-ticket-micro",
      target: id,
      mono?: true,
      clause: "checked the board",
      many: "checked the board %n times"
    )
  end

  defp describe({:ontic, "bw.history"}, input, _raw) do
    base(:board, :board, "Read ticket history", "Reading ticket history", "hero-ticket-micro",
      prep: "for",
      target: text(input["id"]),
      mono?: true,
      noun: "changes",
      clause: "read ticket history",
      many: "read ticket history %n times"
    )
  end

  defp describe({:ontic, "bw." <> what = tool}, input, _raw) do
    id = text(input["id"]) || text(input["blocked"]) || text(input["ref"])

    {done, doing, clause, many} =
      case what do
        "create" ->
          {"Filed", "Filing a ticket", "filed a ticket", "filed %n tickets"}

        "label" ->
          {"Labeled", "Labeling", "labeled #{id}", "updated %n tickets"}

        "comment" ->
          {"Commented on", "Commenting on", "commented on #{id}", "wrote %n comments"}

        "close" ->
          {"Closed", "Closing", "closed #{id}", "closed %n tickets"}

        "reopen" ->
          {"Reopened", "Reopening", "reopened #{id}", "reopened %n tickets"}

        "dep" ->
          {"Changed a dependency", "Changing a dependency", "changed a dependency for #{id}",
           "changed %n dependencies"}

        _ ->
          {"Updated", "Updating", "updated #{id}", "updated %n tickets"}
      end

    ontic_write(tool, done, doing, "hero-ticket-micro",
      target: if(what == "create", do: text(input["title"]), else: id),
      clause: clause,
      many: many
    )
  end

  defp describe({:ontic, "conversations.read"}, _input, _raw) do
    base(
      :archive,
      :archive,
      "Read a past session",
      "Reading a past session",
      "hero-archive-box-micro",
      noun: "messages",
      clause: "read a past session",
      many: "read past sessions %n times"
    )
  end

  defp describe({:ontic, "archive.search"}, input, _raw) do
    base(
      :archive,
      :archive,
      "Searched the archive",
      "Searching the archive",
      "hero-archive-box-micro",
      prep: "for",
      target: quote_query(query(input)),
      noun: "records",
      clause: "read the archive",
      many: "read the archive %n times"
    )
  end

  defp describe({:ontic, "archive.read_chunk"}, input, _raw) do
    n = input["chunk"] || input["n"] || input["id"]

    base(
      :archive,
      :archive,
      "Read archive chunk #{n}",
      "Reading archive chunk #{n}",
      "hero-archive-box-micro",
      noun: "records",
      clause: "read the archive",
      many: "read the archive %n times"
    )
  end

  defp describe({:ontic, "sources.read"}, input, _raw) do
    source = text(input["source"]) || text(input["name"]) || text(input["id"])

    base(:source, :source, "Read", "Reading", "hero-document-text-micro",
      target: source,
      clause: "read a source",
      many: "read %n sources"
    )
  end

  defp describe({:ontic, "sources.search"}, input, _raw) do
    base(:source, :source, "Searched Slack", "Searching Slack", "hero-document-text-micro",
      prep: "for",
      target: quote_query(query(input)),
      noun: "matches",
      clause: "searched Slack",
      many: "searched Slack %n times"
    )
  end

  defp describe({:ontic, "sources.refresh"}, input, _raw) do
    project = text(input["project"])

    ontic_write(
      "sources.refresh",
      "Refreshed #{if project, do: project <> "'s", else: "the"} sources",
      "Refreshing sources",
      "hero-document-text-micro",
      noun: "new",
      clause: "refreshed sources",
      many: "refreshed sources"
    )
  end

  defp describe({:ontic, "sources.propose_list"}, _input, _raw) do
    ontic_write(
      "sources.propose_list",
      "Proposed a source list",
      "Proposing sources",
      "hero-document-text-micro",
      hint: "Waits on you",
      clause: "proposed sources",
      many: "proposed sources"
    )
  end

  # The files a call showed the owner (`shown`, from its result) stand in the
  # thread as their own block; the call line counts them.
  defp describe({:ontic, "shared.write"}, input, _raw) do
    name = text(input["name"])
    target = name && "shared/" <> name

    ontic_write("shared.write", "Wrote", "Writing", "hero-document-text-micro",
      target: target,
      mono?: true,
      clause: "wrote #{target || "a shared file"}",
      many: "wrote %n shared files"
    )
  end

  defp describe({:ontic, "thread.show_file"}, input, _raw) do
    paths =
      for item <- List.wrap(input["files"]),
          path = if(is_map(item), do: text(item["path"]), else: text(item)),
          do: path

    {target, clause} =
      case paths do
        [one] -> {short_path(one), "showed you #{file(one)}"}
        _ -> {"#{length(paths)} files", "showed you #{length(paths)} files"}
      end

    base(:shown, "thread.show_file", "Showed you", "Showing you", "hero-document-text-micro",
      target: target,
      mono?: length(paths) == 1,
      caption: text(input["caption"]),
      clause: clause,
      many: "showed you files %n times"
    )
  end

  defp describe({:ontic, "machine.switches"}, input, _raw) do
    machine = text(input["instance"])

    if Enum.any?(~w(terminals allow_terminals), &is_boolean(input[&1])) do
      ontic_write(
        "machine.switches",
        "Set the switches",
        "Setting the switches",
        "hero-queue-list-micro",
        prep: "of",
        target: machine,
        clause: "set the switches of a machine",
        many: "set the switches of a machine %n times"
      )
    else
      base(:status, :status, "Read the switches", "Reading the switches", "hero-queue-list-micro",
        prep: "of",
        target: machine,
        clause: "checked status",
        many: "checked status %n times"
      )
    end
  end

  defp describe({:ontic, "look.set_tokens"}, input, _raw) do
    n = input |> Map.get("tokens", %{}) |> then(&if(is_map(&1), do: map_size(&1), else: 0))

    ontic_write("look.set_tokens", "Changed the look", "Changing the look", "hero-swatch-micro",
      hint: if(n > 0, do: "#{n} #{plural(n, "token")}"),
      clause: "changed the look",
      many: "changed the look %n times"
    )
  end

  defp describe({:ontic, "candidates.standing"}, input, _raw),
    do:
      graph("Read a slot", "Reading a slot", "for", text(input["subject"]),
        hint: text(input["predicate"]),
        idle?: true
      )

  defp describe({:ontic, "candidates.propose"}, input, _raw) do
    n = length(List.wrap(input["candidates"]))

    ontic_write(
      "candidates.propose",
      "Proposed #{n} candidates",
      "Proposing candidates",
      "hero-share-micro",
      clause: "proposed #{n} candidates",
      many: "proposed %n candidates"
    )
  end

  defp describe({:ontic, family_tool}, input, _raw) do
    case String.split(family_tool, ".", parts: 2) do
      [family, action] when family in ["projects", "agents"] ->
        name =
          text(input["name"]) || text(input["slug"]) || text(input["agent"]) ||
            text(input["project"])

        {done, doing} =
          cond do
            String.starts_with?(action, "create") -> {"Created", "Creating"}
            String.starts_with?(action, "restore") -> {"Restored", "Restoring"}
            true -> {"Changed", "Changing"}
          end

        # A restore names the version it went back to: "Triage PM to v5".
        target =
          case {done, version(input["version"])} do
            {"Restored", n} when is_integer(n) ->
              Enum.join(Enum.reject([name, "to v#{n}"], &is_nil/1), " ")

            _ ->
              name
          end

        ontic_write(family_tool, done, doing, "hero-cog-6-tooth-micro",
          target: target,
          clause: Enum.join(Enum.reject([String.downcase(done), target], &is_nil/1), " "),
          many: "changed %n #{family}"
        )

      [family, action] ->
        {verb, doing, kind} = verb_of(action)
        words = action |> String.split("_") |> Enum.drop(1) |> Enum.join(" ")
        done = Enum.join(Enum.reject([verb, words], &(&1 == "")), " ")
        running = Enum.join(Enum.reject([doing, words], &(&1 == "")), " ")

        if kind == :write do
          ontic_write(family_tool, done, running, "hero-wrench-micro",
            clause: "used #{family_tool}",
            many: "used #{family_tool} %n times"
          )
        else
          fam = family_of(family)
          {clause, many} = family_clause(fam)
          base(fam, fam, done, running, icon_of(fam), clause: clause, many: many)
        end

      _ ->
        describe({:builtin, family_tool}, input, family_tool)
    end
  end

  ## Foreign MCP tools

  defp describe({:mcp, server, tool}, input, _raw) do
    {service, words} = service_words(server, tool)

    case words do
      [verb | object] when is_map_key(@service_verbs, verb) ->
        {done, doing, kind} = Map.fetch!(@service_verbs, verb)
        target = foreign_target(input)
        tool_words = Enum.join([verb | object], " ")
        object = object |> drop_object(target) |> Enum.join(" ")
        prep = if kind == :search and target, do: "for"
        verb_words = Enum.join(Enum.reject([done, service, object], &(&1 == "")), " ")
        running = Enum.join(Enum.reject([doing, service, object], &(&1 == "")), " ")

        if kind == :write do
          base(:service_write, :service_write, verb_words, running, "hero-puzzle-piece-micro",
            prep: prep,
            target: target,
            write?: true,
            service: service,
            clause: "used #{service}",
            many: "used %s",
            ask: "#{service} #{tool_words}"
          )
        else
          base(:service, :service, verb_words, running, "hero-puzzle-piece-micro",
            prep: prep,
            target: if(kind == :search, do: quote_query(target), else: target),
            mono?: false,
            service: service,
            clause: "checked #{service}",
            many: "checked %s",
            ask: "#{service} #{tool_words}"
          )
        end

      words ->
        plain = "#{service}: #{Enum.join(words, " ")}"

        base(:service_write, :service_write, plain, plain, "hero-puzzle-piece-micro",
          write?: true,
          service: service,
          clause: "used #{service}",
          many: "used %s",
          ask: "#{service} #{Enum.join(words, " ")}"
        )
    end
  end

  ## Helpers for describe

  defp base(family, key, verb, running, icon, extra) do
    Map.merge(
      %{
        family: family,
        key: key,
        verb: verb,
        running: running,
        icon: icon,
        write?: false,
        plumbing?: false,
        shell?: false,
        prep: nil,
        target: nil,
        mono?: false,
        head: nil,
        clause: String.downcase(verb),
        many: String.downcase(verb)
      },
      Map.new(extra)
    )
  end

  defp ontic_write(tool, verb, running, icon, extra),
    do: base(:ontic_write, tool, verb, running, icon, [{:write?, true} | extra])

  defp graph(verb, running, prep, target, extra \\ []) do
    base(
      :graph,
      :graph,
      verb,
      running,
      "hero-share-micro",
      [
        prep: prep,
        target: target,
        clause: "searched the graph",
        many: "searched the graph %n times"
      ] ++
        extra
    )
  end

  defp edit(path, adds, dels) do
    base(:edit, :edit, "Edited", "Editing", "hero-pencil-square-micro",
      target: short_path(path),
      full: List.wrap(path),
      mono?: true,
      write?: true,
      file: file(path),
      adds: adds,
      dels: dels,
      clause: "edited #{file(path) || "a file"} #{stat(adds, dels)}",
      many: "edited %n files"
    )
  end

  defp shell(command, description) do
    head = command_head(command)
    # A description that reads as JSON is no sentence: the command speaks.
    description =
      if is_binary(description) and json_text?(description), do: nil, else: description

    {verb, running} =
      case description do
        nil -> {"Ran #{head}", "Running #{head}"}
        said -> {sentence(said, &past/1), sentence(said, &ing/1)}
      end

    base(:shell, :shell, verb, running, "hero-command-line-micro",
      shell?: true,
      head: head,
      target: if(description, do: head),
      mono?: true,
      said: description && one_line(description),
      tests: if(Ontic.Activity.Tests.command?(command), do: :unread),
      clause: "ran a command",
      many: "ran %n commands",
      ask: shell_ask(head)
    )
  end

  # The words a shell call's ask shows: the program and its subcommand.
  defp shell_ask(head), do: head |> String.split(" ") |> Enum.take(2) |> Enum.join(" ")

  # Codex reads a file or searches with a shell command it labels.
  defp codex_action(%{"commandActions" => [%{"type" => "read"} = action]}) do
    path = text(action["path"]) || text(action["name"])

    base(:file, :file, "Read", "Reading", "hero-document-text-micro",
      shell?: true,
      target: short_path(path),
      mono?: true,
      file: file(path),
      clause: "read #{file(path) || "a file"}",
      many: "read %n files"
    )
  end

  defp codex_action(%{"commandActions" => [%{"type" => type} = action]})
       when type in ["search", "listFiles"] do
    {verb, running} =
      if type == "search", do: {"Searched for", "Searching for"}, else: {"Listed", "Listing"}

    base(:code, :code, verb, running, "hero-magnifying-glass-micro",
      shell?: true,
      target: text(action["query"]) || short_path(text(action["path"])),
      mono?: true,
      clause: "searched the code",
      many: "searched the code %n times"
    )
  end

  defp codex_action(_input), do: nil

  defp sentence(said, fun) do
    said = one_line(said)

    case String.split(said, " ", parts: 2) do
      [first | rest] -> Enum.join([fun.(first) | rest], " ")
      _ -> said
    end
  end

  defp family_of(family) when family in ["ontology"], do: :graph
  defp family_of("status"), do: :status
  defp family_of("bw"), do: :board
  defp family_of(family) when family in ["archive", "conversations"], do: :archive
  defp family_of("sources"), do: :source
  defp family_of(_family), do: :status

  defp family_clause(:graph), do: {"searched the graph", "searched the graph %n times"}
  defp family_clause(:board), do: {"checked the board", "checked the board %n times"}
  defp family_clause(:archive), do: {"read the archive", "read the archive %n times"}
  defp family_clause(:source), do: {"read a source", "read %n sources"}
  defp family_clause(_family), do: {"checked status", "checked status %n times"}

  defp icon_of(:graph), do: "hero-share-micro"
  defp icon_of(:board), do: "hero-ticket-micro"
  defp icon_of(:archive), do: "hero-archive-box-micro"
  defp icon_of(:source), do: "hero-document-text-micro"
  defp icon_of(_family), do: "hero-queue-list-micro"

  defp verb_of(action) do
    first = action |> String.split("_") |> hd()

    case Map.get(@service_verbs, first) do
      {done, doing, kind} -> {done, doing, kind}
      nil -> {"Used", "Using", :write}
    end
  end

  # The words an ask shows: a shell call's program and subcommand, an MCP
  # call's service and tool words, a built-in tool's name.
  defp ask_words(%{ask: ask}) when is_binary(ask), do: ask
  defp ask_words(%{tool: tool}) when is_binary(tool), do: tool
  defp ask_words(%{verb: verb}), do: verb

  @doc """
  An ask's title after the agent's name: "wants to push the backoff branch"
  from the call's description, else "wants to run git push" for a shell
  call, "wants to use Slack: post message" for an MCP call, "wants to use
  Edit" for a built-in tool.
  """
  @spec ask_title(String.t(), map() | nil) :: String.t()
  def ask_title(name, input) do
    call = call(name, input || %{})
    description = is_map(input) && text(input["description"])

    cond do
      # A description that reads as JSON is no sentence.
      is_binary(description) and not json_text?(description) ->
        "wants to " <> (description |> one_line() |> lower_first() |> String.trim_trailing("."))

      call.shell? and is_binary(call[:head]) ->
        "wants to run " <> call.head

      is_binary(call[:service]) ->
        words = call.ask |> String.replace_prefix(call.service, "") |> String.trim()
        "wants to use #{call.service}" <> if(words == "", do: "", else: ": " <> words)

      true ->
        "wants to use " <> call.ask
    end
  end

  defp lower_first(<<first::utf8, rest::binary>> = text) do
    if String.upcase(rest) == rest and byte_size(rest) > 1,
      do: text,
      else: String.downcase(<<first::utf8>>) <> rest
  end

  defp lower_first(text), do: text

  ## Service names

  @doc """
  A foreign MCP server's or tool word's service name: "jira" reads "Jira",
  "claude_ai_Google_Calendar" reads "Google Calendar" and
  "plugin_playwright_playwright" reads "Playwright".
  """
  @spec service(String.t()) :: String.t()
  def service(word) do
    key = word |> String.replace_prefix("claude_ai_", "") |> String.replace_prefix("plugin_", "")
    services = services()

    case Map.get(services, String.downcase(key)) do
      nil ->
        key
        |> String.split(["_", "-"], trim: true)
        |> Enum.dedup_by(&String.downcase/1)
        |> Enum.map_join(" ", fn w ->
          Map.get(services, String.downcase(w), String.capitalize(w))
        end)

      name ->
        name
    end
  end

  # The host's own services, then the ones every host knows.
  defp services, do: Map.merge(Ontic.Compat.HostDefaults.services(), @services)

  # {service, tool words}: an aggregator's or a known service's first tool
  # word names the service, else the server does.
  defp service_words(server, tool) do
    words = tool |> String.split(["_", "-", "."], trim: true) |> Enum.map(&String.downcase/1)
    services = services()

    case words do
      [first | rest] when server in @aggregators or is_map_key(services, first) ->
        two = Enum.take(words, 2) |> Enum.join("_")

        if is_map_key(services, two) and length(words) > 2,
          do: {service(two), Enum.drop(words, 2)},
          else: {service(first), rest}

      _ ->
        {service(server), words}
    end
  end

  @target_keys ~w(issue_key key id query q channel url path name title)

  defp foreign_target(input) do
    Enum.find_value(@target_keys, fn key ->
      case text(input[key]) do
        nil -> nil
        "http" <> _ = url -> short_url(url)
        value -> one_line(value)
      end
    end)
  end

  # "get_issue" drops "issue" when the target is an issue key.
  defp drop_object(["issue"], target) when is_binary(target) do
    if Regex.match?(~r/^[A-Z][A-Z0-9]+-\d+$/, target), do: [], else: ["issue"]
  end

  defp drop_object(object, _target), do: object

  ## Inputs

  defp path(input) do
    Enum.find_value(
      ~w(file_path notebook_path path AbsolutePath TargetFile File FilePath DirectoryPath),
      &text(input[&1])
    )
  end

  defp query(input), do: text(input["query"]) || text(input["q"]) || text(input["Query"])

  defp subject(input) do
    text(input["subject_name"]) ||
      (is_map(input["subject"]) && text(input["subject"]["name"])) ||
      text(input["subject"]) || text(input["name"])
  end

  defp recipient(input) do
    case input["to"] do
      %{} = to -> text(input["to_label"]) || text(to["name"]) || text(to["channel"])
      _ -> text(input["to_label"]) || text(input["to"])
    end
  end

  @drafts %{
    "slack_reply" => "Slack reply",
    "slack_message" => "Slack message",
    "jira_comment" => "Jira comment",
    "selftest" => "selftest echo",
    "slack" => "Slack message",
    "jira" => "Jira comment"
  }

  defp draft_label(input) do
    kind = text(input["kind"]) || (is_map(input["to"]) && text(input["to"]["kind"]))
    Map.get(@drafts, kind || "", "message")
  end

  defp hhmm(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _} -> Ontic.Stamp.clock(at)
      _ -> value
    end
  end

  defp hhmm(_value), do: nil

  defp diffstat(%{"old_string" => old, "new_string" => new})
       when is_binary(old) and is_binary(new),
       do: {count_lines(new), count_lines(old)}

  defp diffstat(%{"edits" => edits}) when is_list(edits) do
    Enum.reduce(edits, {0, 0}, fn edit, {a, d} ->
      {x, y} = diffstat(edit)
      {a + x, d + y}
    end)
  end

  defp diffstat(%{"ReplacementContent" => new, "TargetContent" => old}),
    do: diffstat(%{"old_string" => old, "new_string" => new})

  defp diffstat(_input), do: {0, 0}

  # Codex's changes: a list of %{path, diff} or a map of path => change.
  defp changes(%{"changes" => changes}) when is_list(changes) do
    for %{"path" => path} = change <- changes, do: {path, adds(change), dels(change)}
  end

  defp changes(%{"changes" => changes}) when is_map(changes) do
    for {path, change} <- changes, do: {path, adds(change), dels(change)}
  end

  defp changes(%{"command" => patch}) when is_binary(patch) do
    for [_, path] <- Regex.scan(~r/^\*\*\* (?:Update|Add|Delete) File: (.+)$/m, patch),
        do: {path, diff_count(patch, "+"), diff_count(patch, "-")}
  end

  defp changes(_input), do: []

  defp adds(%{"diff" => diff}) when is_binary(diff), do: diff_count(diff, "+")
  defp adds(%{"unified_diff" => diff}) when is_binary(diff), do: diff_count(diff, "+")
  defp adds(%{"content" => content}) when is_binary(content), do: count_lines(content)
  defp adds(_change), do: 0

  defp dels(%{"diff" => diff}) when is_binary(diff), do: diff_count(diff, "-")
  defp dels(%{"unified_diff" => diff}) when is_binary(diff), do: diff_count(diff, "-")
  defp dels(_change), do: 0

  defp diff_count(diff, sign) do
    diff
    |> String.split("\n")
    |> Enum.count(
      &(String.starts_with?(&1, sign) and not String.starts_with?(&1, sign <> sign <> sign))
    )
  end

  defp count_lines(text) when is_binary(text) and text != "",
    do: text |> String.trim_trailing("\n") |> String.split("\n") |> length()

  defp count_lines(_text), do: 0

  defp stat(adds, dels), do: "+#{adds || 0} −#{dels || 0}"

  ## Command heads

  @doc """
  A shell command's head: the program and up to three words after it, a
  path cut to its last segment. A leading "cd <path> &&", "git -C <path>",
  environment assignments and sudo go, and only what comes before the
  first |, && or ; counts. Flags before the first word are skipped with
  their values; a flag after one ends the head.

      iex> Ontic.Activity.command_head("gh pr view 1842 --repo a/b --json number")
      "gh pr view 1842"
  """
  @spec command_head(String.t() | nil) :: String.t()
  def command_head(nil), do: ""

  def command_head(command) do
    command
    |> String.trim()
    |> String.replace(~r/^\s*cd\s+\S+\s*&&\s*/, "")
    |> String.split(~r/\s*(\|\||\||&&|;)\s*/, parts: 2)
    |> hd()
    |> shell_words()
    |> Enum.drop_while(
      &(Regex.match?(~r/^[A-Za-z_][A-Za-z0-9_]*=/, &1) or &1 in ["sudo", "env", "time", "exec"])
    )
    |> case do
      [] -> ""
      [program | rest] -> Enum.join([Path.basename(program) | head_words(rest, [])], " ")
    end
  end

  defp head_words(_tokens, acc) when length(acc) == 3, do: Enum.reverse(acc)
  defp head_words([], acc), do: Enum.reverse(acc)
  defp head_words(["--" | _], acc), do: Enum.reverse(acc)

  defp head_words(["-" <> _ = flag | rest], []) do
    if flag in @value_flags and not String.contains?(flag, "="),
      do: head_words(Enum.drop(rest, 1), []),
      else: head_words(rest, [])
  end

  defp head_words(["-" <> _ | _], acc), do: Enum.reverse(acc)
  defp head_words([word | rest], acc), do: head_words(rest, [segment(word) | acc])

  # A word that reads as a file path keeps its last segment.
  defp segment(word) do
    slashes = word |> String.graphemes() |> Enum.count(&(&1 == "/"))
    last = word |> String.trim_trailing("/") |> Path.basename()

    path? =
      String.starts_with?(word, ["/", "./", "../", "~"]) or slashes >= 2 or
        (slashes == 1 and Regex.match?(~r/\.[A-Za-z0-9]{1,6}$/, last))

    if path? and last != "", do: last, else: word
  end

  # Shell words with quotes kept together, quotes removed.
  defp shell_words(text) do
    ~r/"([^"]*)"|'([^']*)'|(\S+)/
    |> Regex.scan(text)
    |> Enum.map(fn match -> match |> tl() |> Enum.find("", &(&1 != "")) end)
  end

  ## Verbs

  @doc """
  A verb in the past tense from the verb table ("Run" reads "Ran"); any
  other word, open, test, set and close included, reads as written.
  """
  @spec past(String.t()) :: String.t()
  def past(word), do: inflect(word, 0)

  @doc "A verb's -ing form from the verb table (\"run\" reads \"running\"); any other word reads as written."
  @spec ing(String.t()) :: String.t()
  def ing(word), do: inflect(word, 1)

  defp inflect(word, i) do
    case Map.get(@verbs, String.downcase(word)) do
      nil -> word
      forms -> forms |> elem(i) |> same_case(word)
    end
  end

  defp same_case(form, <<first::utf8, _::binary>> = word) when first in ?A..?Z do
    if String.upcase(word) == word and String.length(word) > 1,
      do: String.upcase(form),
      else: String.capitalize(form)
  end

  defp same_case(form, _word), do: form

  ## Results

  @doc """
  What a call's result reads, from the call (`call/2`), its input, its
  raw output (capped at 64 KB) and the status the harness gave:
  `status` (a grep or rg that found nothing is :completed), `hint`,
  `error` (the error sentence of a failed call), `tests` (what a test
  command's own summary says, `Ontic.Activity.Tests`), `refs` (the facts a
  write recorded), `detail_refs` (known facts needed to show a write),
  `detail_incomplete?` (a result that cannot prove visibility in narrowed focus),
  `hold_ref` (the hold a draft opened), `asked_ref` (the question a
  `decisions.ask` opened, which stands on its own in the thread) and, when the
  input named a node by id only, the `target` the output names.
  `truncated?: true` says the output was cut, so a count reads "40+ lines".
  """
  @spec result(call(), map() | nil, String.t() | nil, atom(), keyword()) :: map()
  def result(call, input, output, status, opts \\ []) do
    input = if is_map(input), do: input, else: %{}
    output = normalize_output(output)
    json = decode(output)
    status = settle(call, output, status)
    cut = Map.put(call, :cut?, Keyword.get(opts, :truncated?, false))
    written = if status == :completed, do: refs(call, json), else: []

    %{
      status: status,
      hint: if(status == :failed, do: nil, else: hint(cut, input, output, json)),
      tests: if(call[:tests], do: Ontic.Activity.Tests.verdict(output, status)),
      error: if(status == :failed, do: error_line(output, json)),
      refs: written,
      hold_ref: hold_ref(call, json),
      asked_ref: asked_ref(call, json),
      part_ref: part_ref(call, json, status),
      target: late_target(call, json),
      created?: created?(call, output)
    }
    |> Map.merge(write_detail(cut, input, json, status, written, output))
    |> Map.merge(shown(call, json))
    |> clean()
  end

  # What thread.show_file showed: each file's real path, how it reads to
  # the owner and the lines shown (`shown`), and a line per file it could not
  # show (`missed`). Of terminal.open, the terminal (`opened`).
  defp shown(%{tool: "thread.show_file"}, %{} = json) do
    files =
      for %{"path" => "/" <> _ = path, "name" => name, "lines" => lines}
          when is_binary(name) <- List.wrap(json["files"]),
          {from, to} <- List.wrap(span(lines)),
          do: %{path: path, name: name, from: from, to: to}

    %{shown: files, missed: Enum.filter(List.wrap(json["errors"]), &is_binary/1)}
  end

  defp shown(%{tool: "terminal.open"}, %{"terminal" => %{"id" => id, "title" => title}})
       when is_binary(id) and is_binary(title),
       do: %{opened: %{id: id, title: title}}

  defp shown(_call, _json), do: %{}

  # "1-100" as {1, 100}, or nil.
  defp span(lines) when is_binary(lines) do
    with [from, to] <- String.split(lines, "-"),
         {from, ""} <- Integer.parse(from),
         {to, ""} <- Integer.parse(to),
         true <- from >= 1 and to >= from do
      {from, to}
    else
      _ -> nil
    end
  end

  defp span(_lines), do: nil

  # Codex prints "completed" for a call with no output.
  defp normalize_output(output) when is_binary(output) do
    if String.trim(output) == "completed", do: "", else: output
  end

  defp normalize_output(_output), do: ""

  defp settle(%{shell?: true, head: head}, output, :failed) when is_binary(head) do
    if grep?(head) and no_match?(output), do: :completed, else: :failed
  end

  defp settle(_call, _output, status), do: status

  defp grep?(head),
    do: Regex.match?(~r/^(rg|grep|egrep|fgrep|git grep)\b/, head)

  # What a grep that found nothing leaves: no output, or its exit 1.
  defp no_match?(output), do: String.trim(output) in ["", "Error", "Exit code 1"]

  defp created?(%{verb: "Wrote"}, output),
    do: String.contains?(String.downcase(output), "created")

  defp created?(_call, _output), do: nil

  # Grok starts these and tells nothing of what goes on after the call.
  @unseen ~w(workflow spawn_subagent scheduler_create monitor)

  defp hint(%{hint: hint}, _input, _output, _json) when is_binary(hint), do: hint

  defp hint(%{tool: tool}, _input, _output, _json) when tool in @unseen,
    do: "Ontic cannot see inside"

  defp hint(%{shell?: true}, %{"is_background" => true}, _output, _json),
    do: "Ontic cannot see inside"

  defp hint(%{tool: "thread.show_file"}, _input, _output, %{} = json) do
    n =
      for %{"lines" => lines} <- List.wrap(json["files"]),
          {from, to} <- List.wrap(span(lines)),
          reduce: 0,
          do: (acc -> acc + to - from + 1)

    if n == 0, do: "Nothing shown", else: "#{n} #{plural(n, "line")}"
  end

  # Ahead of the shell clause: a file Codex read with a shell command
  # counts lines, JSON or not.
  defp hint(%{family: :file, tool: "NotebookRead"}, _input, _output, _json), do: nil

  defp hint(%{family: :file} = call, _input, output, _json),
    do: lines_hint(call, output, "No output")

  defp hint(%{shell?: true, head: head} = call, _input, output, json) when is_binary(head) do
    if grep?(head) and no_match?(output),
      do: "No matches",
      else: text_hint(call, output, json, "results", "No output")
  end

  defp hint(%{tool: "Grep", grep: mode} = call, _input, output, _json) do
    n = output |> lines() |> Enum.reject(&String.starts_with?(&1, "Found ")) |> length()

    cond do
      n == 0 or String.starts_with?(String.trim(output), "No ") -> "No matches"
      mode == "content" -> count(n, "match", "matches", call[:cut?])
      true -> count(n, "file", "files", call[:cut?])
    end
  end

  defp hint(%{tool: "Glob"} = call, _input, output, _json) do
    case length(lines(output)) do
      0 -> "No files"
      n -> count(n, "file", "files", call[:cut?])
    end
  end

  defp hint(%{tool: "LS"} = call, _input, output, _json),
    do: count(length(lines(output)), "entry", "entries", call[:cut?])

  # A write's hint is the lines it wrote.
  defp hint(%{tool: "Write", adds: n}, _input, _output, _json), do: "#{n} #{plural(n, "line")}"

  defp hint(%{family: :edit, adds: adds, dels: dels}, _input, _output, _json),
    do: stat(adds, dels)

  defp hint(%{tool: "WebFetch"} = call, _input, output, _json), do: lines_hint(call, output, nil)

  defp hint(%{tool: "WebSearch"} = call, _input, output, json) do
    case json_hint(json, "results", call[:cut?]) do
      nil ->
        n = ~r/"url"\s*:/ |> Regex.scan(output) |> length()
        if n > 0, do: count(n, "result", "results", call[:cut?])

      hint ->
        hint
    end
  end

  defp hint(%{family: :agent}, _input, _output, _json), do: nil
  defp hint(%{family: :plan} = call, _input, _output, _json), do: call[:plan]
  defp hint(%{family: :plumbing}, _input, _output, _json), do: nil
  defp hint(%{family: :script}, _input, _output, _json), do: nil

  defp hint(%{tool: "outbox.draft"}, _input, _output, json) do
    case hold_of(json) do
      nil -> nil
      _ref -> "Held for your sign-off"
    end
  end

  defp hint(%{tool: tool}, _input, _output, _json)
       when tool in ["ontology.assert", "ontology.replace"],
       do: "1 fact"

  defp hint(%{tool: tool}, _input, _output, _json)
       when tool in [
              "ontology.get",
              "ontology.link_artifact",
              "outbox.withdraw",
              "decisions.withdraw"
            ],
       do: nil

  defp hint(%{tool: "bw.history"}, _input, _output, %{"history" => entries})
       when is_list(entries),
       do: count(length(entries), "change", "changes", false)

  defp hint(%{tool: "bw.close"}, _input, _output, %{"unblocked" => [_ | _] = tickets}),
    do: "#{length(tickets)} unblocked"

  defp hint(%{tool: "bw." <> what}, _input, _output, _json)
       when what in ~w(create update label comment close reopen dep),
       do: nil

  defp hint(%{family: family, tool: tool} = call, _input, output, json)
       when family in [:graph, :status, :board, :archive, :source, :ontic_write] do
    noun =
      call[:noun] ||
        case tool do
          "ontology.search" -> "hits"
          "ontology.neighbors" -> "links"
          "ontology.facts" -> "facts"
          "ontology.accounts" -> "accounts"
          "ontology.explain" -> "sources"
          "ontology.report" -> "facts"
          "projects." <> _ -> "version"
          "agents." <> _ -> "version"
          _ -> "results"
        end

    if noun == "version" do
      case json && find_key(json, ["version", "n"]) do
        n when is_integer(n) -> "v#{n}"
        _ -> nil
      end
    else
      text_hint(call, output, json, noun, nil)
    end
  end

  defp hint(%{family: family, service: service} = call, _input, output, json)
       when family in [:service, :service_write] do
    if service == "Jira" and is_map(json) and not collection?(json),
      do: "1 issue",
      else: text_hint(call, output, json, "results", nil)
  end

  defp hint(call, _input, output, json), do: text_hint(call, output, json, "results", nil)

  defp text_hint(call, output, json, noun, empty) do
    case json_hint(json, noun, call[:cut?]) do
      nil -> lines_hint(call, output, empty)
      hint -> hint
    end
  end

  defp json_hint(nil, _noun, _cut?), do: nil

  defp json_hint(json, noun, cut?) do
    case json_digest(json) do
      %{count: n} -> count(n, singular(noun), noun, cut?)
      %{rows: _} -> "1 #{if noun == "results", do: "item", else: singular(noun)}"
      nil -> nil
    end
  end

  defp lines_hint(call, output, empty) do
    case length(lines(output)) do
      0 -> empty
      n -> count(n, "line", "lines", call[:cut?])
    end
  end

  # A count of a cut output reads "n+": there was more.
  defp count(n, one, many, cut?) do
    more = if cut? == true, do: "+", else: ""
    "#{n}#{more} #{if n == 1 and more == "", do: one, else: many}"
  end

  defp singular("matches"), do: "match"
  defp singular("entries"), do: "entry"
  defp singular("changes"), do: "change"
  defp singular("new"), do: "new"
  defp singular(noun), do: String.trim_trailing(noun, "s")

  defp lines(output), do: output |> String.split("\n") |> Enum.reject(&(String.trim(&1) == ""))

  @related_facts ~w(replaced previous replaces superseded conflict_with)

  # A cut result cannot erase the input facts that still constrain the detail.
  defp write_detail(%{tool: tool} = call, input, json, status, written, output)
       when tool in @fact_writes do
    inputs = List.wrap(call[:detail_refs] || input_refs(tool, input))

    {refs, incomplete?} =
      case status do
        :completed ->
          {written ++ related_refs(json) ++ inputs, call.cut? or written == []}

        failed when failed in [:failed, :error] ->
          {inputs ++ error_refs(json, output), call.cut?}

        _ ->
          {inputs, false}
      end

    cond do
      incomplete? -> %{detail_refs: Enum.uniq(refs), detail_incomplete?: true}
      refs != [] -> %{detail_refs: Enum.uniq(refs)}
      true -> %{}
    end
  end

  defp write_detail(_, _, _, _, _, _), do: %{}

  # A qualifier conflict can name a fact absent from the input.
  @error_ref ~r/\b(?:f-(?:[a-z0-9]{7})|[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12})\b/i
  defp error_refs(json, output) do
    text = if json, do: Jason.encode!(json), else: output
    for [ref] <- Regex.scan(@error_ref, text), do: String.downcase(ref)
  end

  defp input_refs(tool, input) when tool in @fact_writes do
    prior = if tool == "ontology.replace", do: input["fact"], else: input["replaces"]
    refs = fact_refs(prior) ++ fact_refs(input["derived_from"])
    if refs != [], do: Enum.uniq(refs)
  end

  defp input_refs(_, _), do: nil

  defp related_refs(map) when is_map(map) do
    Enum.flat_map(map, fn
      {key, value} when key in @related_facts -> fact_refs(value)
      {key, value} when key in ["fact", "facts"] -> related_refs(value)
      _ -> []
    end)
  end

  defp related_refs(list) when is_list(list), do: Enum.flat_map(list, &related_refs/1)
  defp related_refs(_), do: []

  defp fact_refs(value) when is_binary(value) do
    case String.trim(value) do
      "f-" <> _ = ref -> [ref]
      value -> for {:ok, id} <- [Ontic.UUID.cast_text(value)], do: id
    end
  end

  defp fact_refs(%{} = map), do: collect_refs(map) ++ related_refs(map)
  defp fact_refs(list) when is_list(list), do: Enum.flat_map(list, &fact_refs/1)
  defp fact_refs(_), do: []

  # Refs of the facts a write recorded.
  defp refs(%{tool: tool}, json)
       when tool in @fact_writes do
    json
    |> collect_refs()
    |> Enum.uniq()
  end

  defp refs(_call, _json), do: []

  defp collect_refs(%{"fact" => %{"ref" => ref}} = map) when is_binary(ref),
    do: [ref | map |> Map.delete("fact") |> collect_refs()]

  defp collect_refs(%{"facts" => facts} = map) when is_list(facts),
    do:
      Enum.flat_map(facts, &collect_refs(%{"fact" => &1})) ++
        collect_refs(Map.delete(map, "facts"))

  defp collect_refs(%{"ref" => "f-" <> _ = ref}), do: [ref]
  defp collect_refs(_json), do: []

  defp part_ref(%{tool: tool}, %{"part_ref" => "p-" <> id} = json, :completed)
       when tool in ["thread.show_part", "ontic__thread_show_part", "ontic__thread.show_part"] and
              byte_size(id) == 16 do
    if String.match?(id, ~r/\A[0-9a-f]+\z/) do
      source =
        case json["source"] do
          %{"path" => "/" <> _ = path, "sha256" => sha} when is_binary(sha) ->
            %{path: path, sha256: sha}

          _ ->
            nil
        end

      %{id: "p-" <> id, source: source}
    end
  end

  defp part_ref(_call, _json, _status), do: nil

  defp hold_ref(%{tool: "outbox.draft"}, json), do: hold_of(json)
  defp hold_ref(_call, _json), do: nil

  defp asked_ref(%{tool: "decisions.ask"}, json), do: hold_of(json)
  defp asked_ref(_call, _json), do: nil

  defp hold_of(%{"hold" => "h-" <> _ = ref}), do: ref
  defp hold_of(%{"hold" => %{"ref" => ref}}) when is_binary(ref), do: ref
  defp hold_of(_json), do: nil

  # A target the input named by id only, from the output.
  defp late_target(%{target: nil, idle?: true}, %{} = json) do
    case json["subject"] do
      %{"name" => name} when is_binary(name) -> name
      name when is_binary(name) -> name
      _ -> get_in(json, ["fact", "subject"]) |> then(&if(is_binary(&1), do: &1))
    end
  end

  defp late_target(_call, _json), do: nil

  defp find_key(map, keys) when is_map(map), do: Enum.find_value(keys, &map[&1])
  defp find_key(_json, _keys), do: nil

  ## Errors

  @log_prefix ~r/^[EWIF]\d{4}\s+\d{2}:\d{2}:\d{2}\.\d+\s+\d+\s+\S+:\d+\]\s*/

  @doc """
  A failed call's error sentence: the first non-blank line, with a leading
  "error:", "Error:", "fatal:" or log prefix and a closing parenthetical
  removed, the first letter capitalized and a closing period. A JSON error
  reads its "message" or "error". Nothing left reads "Failed with no
  message."
  """
  @spec error_line(String.t() | nil, term()) :: String.t()
  def error_line(output, json \\ :none)
  def error_line(nil, _json), do: "Failed with no message."

  def error_line(output, :none), do: error_line(output, decode(output))

  def error_line(output, json) do
    line =
      case json do
        %{"message" => message} when is_binary(message) -> message
        %{"error" => %{"message" => message}} when is_binary(message) -> message
        %{"error" => error} when is_binary(error) -> error
        _ -> output |> lines() |> List.first()
      end

    case line && tidy_error(line) do
      nil -> "Failed with no message."
      "" -> "Failed with no message."
      sentence -> sentence
    end
  end

  # A trailing "(...)" with the spaces before it. The match starts only where
  # a run of spaces starts and no part of it backtracks, so a line of
  # spaces costs one pass (ontic.web.threads.req.linear_scanners).
  @trailing_aside ~r/(?<!\s)\s*+\([^()]*+\)\s*+$/

  defp tidy_error(line) do
    line
    |> String.trim()
    |> String.replace(@log_prefix, "")
    |> String.replace(~r/^(error|fatal|Error|ERROR|Fatal)\s*:\s*/, "")
    |> String.replace(@trailing_aside, "")
    |> String.trim()
    |> then(fn
      "" -> ""
      s -> if(json_text?(s), do: "", else: s)
    end)
    |> capitalize_first()
    |> then(fn
      "" -> ""
      s -> if String.ends_with?(s, [".", "!", "?"]), do: s, else: s <> "."
    end)
  end

  defp capitalize_first(""), do: ""

  defp capitalize_first(text) do
    {first, rest} = String.split_at(text, 1)
    String.upcase(first) <> rest
  end

  ## JSON

  @collections ~w(results data items matches issues messages facts hits links nodes workers tickets records events)

  @doc """
  A JSON output's digest, or nil for text that is not a JSON object or
  array: `%{count: n, items: first_items}` for a collection (a known
  collection key two levels down at most, else an array of objects at the
  top), `%{rows: rows}` for one object (up to 6 of its scalar leaves).
  """
  @spec json_digest(String.t() | term()) :: map() | nil
  def json_digest(text) when is_binary(text), do: text |> decode() |> json_digest()
  def json_digest(list) when is_list(list), do: %{count: length(list), items: Enum.take(list, 3)}

  def json_digest(map) when is_map(map) do
    case collection(map) do
      nil -> %{rows: object_rows(map)}
      list -> %{count: length(list), items: Enum.take(list, 3)}
    end
  end

  def json_digest(_other), do: nil

  defp collection?(map), do: collection(map) != nil

  defp collection(map) do
    known(map, 2) ||
      Enum.find_value(map, fn
        {_key, [%{} | _] = list} -> list
        _ -> nil
      end)
  end

  defp known(map, depth) when is_map(map) and depth > 0 do
    Enum.find_value(@collections, fn key ->
      case map[key] do
        list when is_list(list) -> list
        _ -> nil
      end
    end) ||
      Enum.find_value(map, fn
        {_key, %{} = inner} -> known(inner, depth - 1)
        _ -> nil
      end)
  end

  defp known(_map, _depth), do: nil

  @prefer ~w(key id title summary name status state url)

  defp object_rows(map) do
    leaves = leaves(map, "", 2)

    {preferred, rest} =
      Enum.split_with(leaves, fn {k, _v} -> (k |> String.split(".") |> List.last()) in @prefer end)

    preferred
    |> Enum.sort_by(fn {k, _} ->
      Enum.find_index(@prefer, &(&1 == k |> String.split(".") |> List.last()))
    end)
    |> Kernel.++(rest)
    |> Enum.take(6)
  end

  defp leaves(map, prefix, depth) do
    Enum.flat_map(map, fn
      {k, %{} = v} when depth > 1 -> leaves(v, prefix <> k <> ".", depth - 1)
      {_k, v} when is_map(v) or is_list(v) -> []
      {k, v} -> [{prefix <> k, scalar(v)}]
    end)
  end

  @doc "The first strings a collection's items read, for the detail's preview lines."
  @spec preview([term()]) :: [String.t()]
  def preview(items) do
    Enum.map(items, fn item ->
      time = item |> find_deep(~w(timestamp ts created at)) |> clock_of()
      line = find_deep(item, ~w(message text title summary name value body)) || preview_line(item)
      Enum.join(Enum.reject([time, one_line(to_string(line))], &is_nil/1), " ")
    end)
  end

  # An item with none of the named keys reads as its first values, never
  # as Elixir terms.
  defp preview_line(%{} = item) do
    case leaves(item, "", 2) do
      [] -> items_text([item])
      rows -> rows |> Enum.take(3) |> Enum.map_join(", ", fn {k, v} -> "#{k}: #{v}" end)
    end
  end

  defp preview_line(list) when is_list(list), do: items_text(list)
  defp preview_line(value), do: scalar(value)

  defp find_deep(%{} = map, keys) do
    Enum.find_value(keys, fn k -> is_binary(map[k]) && map[k] end) ||
      Enum.find_value(map, fn
        {_k, %{} = v} -> find_deep(v, keys)
        _ -> nil
      end)
  end

  defp find_deep(_item, _keys), do: nil

  defp clock_of(nil), do: nil

  defp clock_of(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _} -> Ontic.Stamp.clock(at)
      _ -> nil
    end
  end

  defp decode(text) when is_binary(text) do
    trimmed = String.trim(text)

    with true <- json_text?(trimmed),
         {:ok, term} when is_map(term) or is_list(term) <- Jason.decode(trimmed) do
      term
    else
      _ -> nil
    end
  end

  defp decode(_text), do: nil

  defp json_text?(text), do: String.starts_with?(String.trim_leading(text), ["{", "["])

  ## Rows

  @doc """
  An input as rows, never JSON: `{key, value, mono?}`, one per key, maps
  flattened to dotted keys and arrays of scalars joined with ", ". By
  default maps flatten two levels and deeper values or arrays of maps read
  "n items" with the first item's name; `full: true` flattens every level
  of maps and lists with nothing cut, a list's items keyed by their index,
  as an ask or an approval card shows what it will send. A list at the top
  keys its items by index; one of scalars is a single row with key "".
  """
  @spec rows(term(), keyword()) :: [{String.t(), String.t(), boolean()}]
  def rows(input, opts \\ [])

  def rows(input, opts) when is_map(input) do
    pairs =
      if opts[:full],
        do: input |> Enum.sort_by(&elem(&1, 0)) |> Enum.flat_map(fn {k, v} -> deep(k, v) end),
        else: flatten(input, "", 2)

    Enum.map(pairs, fn {k, v} -> {k, v, mono?(k, v)} end)
  end

  def rows(input, opts) when is_list(input) do
    pairs =
      cond do
        Enum.all?(input, &scalar?/1) -> [{"", Enum.map_join(input, ", ", &scalar/1)}]
        opts[:full] -> input |> Enum.with_index() |> Enum.flat_map(fn {v, i} -> deep(i, v) end)
        true -> [{"", items_text(input)}]
      end

    Enum.map(pairs, fn {k, v} -> {k, v, mono?(k, v)} end)
  end

  def rows(input, _opts) when is_binary(input), do: [{"input", input, false}]
  def rows(_input, _opts), do: []

  # Every level, nothing cut: maps by key, lists of anything but scalars by
  # index, an empty map or list as "none".
  defp deep(key, %{} = map) when map_size(map) == 0, do: [{to_string(key), "none"}]

  defp deep(key, %{} = map),
    do:
      map
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.flat_map(fn {k, v} -> deep("#{key}.#{k}", v) end)

  defp deep(key, []), do: [{to_string(key), "none"}]

  defp deep(key, list) when is_list(list) do
    if Enum.all?(list, &scalar?/1),
      do: [{to_string(key), Enum.map_join(list, ", ", &scalar/1)}],
      else: list |> Enum.with_index() |> Enum.flat_map(fn {v, i} -> deep("#{key}.#{i}", v) end)
  end

  defp deep(key, value), do: [{to_string(key), scalar(value)}]

  defp flatten(map, prefix, depth) do
    map
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.flat_map(fn
      {k, %{} = v} when depth > 1 and map_size(v) > 0 ->
        flatten(v, prefix <> to_string(k) <> ".", depth - 1)

      {k, list} when is_list(list) ->
        if Enum.all?(list, &scalar?/1),
          do: [{prefix <> to_string(k), Enum.map_join(list, ", ", &scalar/1)}],
          else: [{prefix <> to_string(k), items_text(list)}]

      {k, %{} = v} ->
        [{prefix <> to_string(k), if(map_size(v) == 0, do: "none", else: items_text([v]))}]

      {k, v} ->
        [{prefix <> to_string(k), scalar(v)}]
    end)
  end

  defp items_text([first | _] = list) do
    name = find_deep(first, ~w(name title key id ref path)) || ""
    n = length(list)
    String.trim("#{n} #{plural(n, "item")} #{name}")
  end

  defp items_text([]), do: "none"

  defp scalar?(v), do: not is_map(v) and not is_list(v)

  defp scalar(nil), do: "none"
  defp scalar(v) when is_binary(v), do: v
  defp scalar(v) when is_boolean(v) or is_number(v) or is_atom(v), do: to_string(v)
  defp scalar(v), do: inspect(v)

  defp mono?(key, value) do
    last = key |> String.split(".") |> List.last()

    last in ~w(command path file_path pattern query q url glob cwd) or
      String.starts_with?(value, ["/", "~", "http://", "https://"])
  end

  ## Runs

  @doc """
  A run's clauses, in the order its line reads them: write clauses first in
  call order, then the rest by call count, most first, ties by the first
  call. Plumbing adds none, and a Code Mode script adds none when the calls
  it ran are in the run to name the work. Each is `{clause, calls}`.
  """
  @spec clauses([call()]) :: [{String.t(), pos_integer()}]
  def clauses(calls) do
    calls
    |> named()
    |> Enum.with_index()
    |> Enum.group_by(fn {c, _i} -> c.key end)
    |> Enum.map(fn {_key, [{first, i} | _] = group} ->
      members = Enum.map(group, &elem(&1, 0))
      {clause(first, members), length(members), first[:write?] == true, i}
    end)
    |> Enum.sort_by(fn {_c, n, write?, i} -> if write?, do: {0, i, 0}, else: {1, -n, i} end)
    |> Enum.map(fn {c, n, _w, _i} -> {c, n} end)
  end

  @doc """
  The calls that name a run's work: plumbing left out, and a Code Mode
  script left out while a call it ran is there to name it.
  """
  @spec named([map()]) :: [map()]
  def named(calls) do
    calls = Enum.reject(calls, & &1[:plumbing?])

    case Enum.reject(calls, & &1[:script?]) do
      [] -> calls
      inner -> inner
    end
  end

  @doc """
  The files the completed edit calls among `calls` touched, each once however
  many calls edit it, with the lines those calls carry, or nil when none did.
  Every count of a turn's edited files comes from here.
  """
  @spec edited([map()]) ::
          %{
            adds: non_neg_integer(),
            dels: non_neg_integer(),
            files: [String.t()],
            count: pos_integer()
          }
          | nil
  def edited(calls) do
    edits = for %{family: :edit, status: :completed} = call <- calls, do: call

    files =
      edits
      |> Enum.flat_map(&(&1[:paths] || [&1[:target] || &1[:file]]))
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Enum.uniq()

    adds = edits |> Enum.map(&(&1[:adds] || 0)) |> Enum.sum()
    dels = edits |> Enum.map(&(&1[:dels] || 0)) |> Enum.sum()

    if files != [] or adds > 0 or dels > 0,
      do: %{adds: adds, dels: dels, files: files, count: max(length(files), 1)}
  end

  @doc """
  The whole path of each file that `edited/1` counts, as the harness named it, since `files` there
  is cut to two parts and says no longer where a file is. Nil when a call does not say one.
  """
  @spec edited_paths([map()]) :: [String.t()] | nil
  def edited_paths(calls) do
    edits = for %{family: :edit, status: :completed} = call <- calls, do: call[:full] || []
    if [] not in edits, do: edits |> Enum.concat() |> Enum.uniq()
  end

  defp clause(first, [_one]), do: first.clause

  defp clause(%{family: :edit} = first, members) do
    case edited(members) do
      nil ->
        first.clause

      %{count: 1} = one ->
        "edited #{file(List.first(one.files)) || "a file"} #{stat(one.adds, one.dels)}"

      many ->
        "edited #{many.count} files #{stat(many.adds, many.dels)}"
    end
  end

  defp clause(%{many: many} = first, members) do
    if String.contains?(many, "%s") do
      services = members |> Enum.map(& &1[:service]) |> Enum.uniq()

      if length(services) == 1,
        do: first.clause,
        else: String.replace(many, "%s", and_list(services))
    else
      String.replace(many, "%n", to_string(length(members)))
    end
  end

  defp and_list([one]), do: one
  defp and_list(list), do: Enum.join(Enum.drop(list, -1), ", ") <> " and " <> List.last(list)

  @doc """
  A done run's line from its folded calls: two clauses, then "and N more
  steps" for the calls left out, joined with ", " and capitalized. A
  failed call counts on the line's meta, not in its clauses, unless only
  failed calls ran. A call that waits, is held or was denied did not run, so
  it is no clause either. A Code Mode script that ran calls leaves the line to
  them, whether they failed or not (`named/1`).
  """
  @spec run_text([map()]) :: String.t()
  def run_text(calls) do
    calls = named(calls)
    {ran, not_run} = Enum.split_with(calls, &ran?/1)
    ok = Enum.reject(ran, &(&1[:status] == :failed))

    cond do
      ok != [] -> clauses_text(ok)
      ran != [] -> clauses_text(ran)
      true -> not_run_text(not_run)
    end
  end

  defp not_run_text([]), do: ""
  defp not_run_text([call]), do: words(call)

  defp not_run_text(calls) do
    if Enum.all?(calls, &(&1[:status] in [:waiting, :held])),
      do: "#{length(calls)} steps wait on you",
      else: "#{length(calls)} steps did not run"
  end

  defp clauses_text(calls) do
    clauses = clauses(calls)
    {shown, rest} = Enum.split(clauses, 2)
    more = rest |> Enum.map(&elem(&1, 1)) |> Enum.sum()

    tail =
      case more do
        0 -> []
        1 -> ["and 1 more step"]
        n -> ["and #{n} more steps"]
      end

    (Enum.map(shown, &elem(&1, 0)) ++ tail)
    |> Enum.join(", ")
    |> capitalize_first()
  end

  @doc """
  An open run's line: `%{text: words, call: the oldest running call or
  nil, running: n, done: n}`. The oldest running call reads in its running
  form, and the desk adds its target, so a parallel batch's later starts
  never swap the line; with none running it reads "Thinking".
  """
  @spec live_text([map()]) :: map()
  def live_text(calls) do
    calls = Enum.reject(calls, & &1[:plumbing?])
    running = Enum.filter(calls, &(&1[:status] == :running))
    done = length(calls) - length(running)

    case List.first(running) do
      nil -> %{text: "Thinking", call: nil, running: 0, done: done}
      call -> %{text: call.running, call: call, running: length(running), done: done}
    end
  end

  @doc """
  Whether a call has run. One that waits on the owner, is held, was denied or
  was called off before they answered has not, unless the call itself made what they decide on (`made?`), as a
  draft or a proposal does.
  """
  @spec ran?(map()) :: boolean()
  def ran?(%{made?: true}), do: true
  def ran?(%{called_off?: true}), do: false
  def ran?(call), do: call[:status] not in [:waiting, :held, :denied]

  @doc """
  A call's verb as its state has it: "Sent", "Sending" while it runs, "Wants to
  send" while it waits on the owner, and "Did not send" once they denied it.
  """
  @spec verb(map()) :: String.t()
  def verb(%{status: :running} = call), do: call.running

  def verb(call) do
    waits? = call[:status] in [:waiting, :held]

    cond do
      ran?(call) -> call.verb
      waits? -> "Wants to " <> lower_first(call[:said] || to_come(call.verb))
      call[:said] -> "Did not run: " <> call.said
      true -> "Did not " <> to_come(call.verb)
    end
  end

  # "Sent" to "send", "Searched the web" to "search the web".
  defp to_come(verb) do
    Regex.replace(~r/^\w+/u, verb, fn first ->
      base = String.downcase(first)
      Map.get(@bases, base, base)
    end)
  end

  @doc "A call's words with its target: \"Searched Datadog logs for service:...\"."
  @spec words(map(), :done | :running | :said) :: String.t()
  def words(call, form \\ :done) do
    lead =
      case form do
        :running -> call.running
        :said -> call[:said] || verb(call)
        :done -> verb(call)
      end

    target = if form == :said and call[:said], do: nil, else: call[:target]
    Enum.join(Enum.reject([lead, target && call[:prep], target], &(&1 in [nil, ""])), " ")
  end

  @doc """
  What an agent does now, from the bare name of its latest tool: words that
  stand alone, with no input to name a target. Nil for a tool Ontic does not
  know, never its wire name.
  """
  @spec doing(String.t()) :: String.t() | nil
  def doing(tool) do
    case call(tool, %{}) do
      %{plumbing?: true} -> nil
      %{family: :other} -> nil
      %{shell?: true} -> "Running a command"
      %{family: :code} -> "Searching the code"
      %{family: :agent} -> "Delegating"
      %{running: running} -> String.trim(running)
    end
  end

  @doc ~s(A duration in the clock's format: "2.1s", "21s", "1:42", "12 min", "3 h", "2 h 59 min".)
  @spec duration(integer() | nil) :: String.t() | nil
  def duration(nil), do: nil

  def duration(ms) when ms < 10_000,
    do: "#{:erlang.float_to_binary(max(ms, 0) / 1000, decimals: 1)}s"

  def duration(ms) when ms < 60_000, do: "#{div(ms, 1000)}s"

  def duration(ms) when ms < 600_000 do
    s = div(ms, 1000)
    "#{div(s, 60)}:#{String.pad_leading(to_string(rem(s, 60)), 2, "0")}"
  end

  def duration(ms) do
    minutes = round(ms / 60_000)

    case {div(minutes, 60), rem(minutes, 60)} do
      {0, minutes} -> "#{minutes} min"
      {hours, 0} -> "#{hours} h"
      {hours, minutes} -> "#{hours} h #{minutes} min"
    end
  end

  ## Text

  @doc """
  A URL as a line shows it: no scheme or "www."; past 60 characters no
  query; still past 60 the host, the first path segment, "…" and the last
  two segments, then the host, "…" and the last segment.
  """
  @spec short_url(String.t()) :: String.t()
  def short_url(url) do
    bare =
      url
      |> String.trim()
      |> String.replace(~r/^[a-z]+:\/\//i, "")
      |> String.replace(~r/^www\./, "")

    cond do
      String.length(bare) <= 60 ->
        bare

      true ->
        bare = bare |> String.split(["?", "#"], parts: 2) |> hd()
        [host | segments] = String.split(bare, "/")
        segments = Enum.reject(segments, &(&1 == ""))

        cond do
          String.length(bare) <= 60 ->
            bare

          length(segments) <= 3 ->
            bare

          true ->
            first = hd(segments)
            long = Enum.join([host, first, "…" | Enum.take(segments, -2)], "/")

            if String.length(long) <= 60,
              do: long,
              else: Enum.join([host, "…", List.last(segments)], "/")
        end
    end
  end

  # The last two segments of a path.
  defp short_path(nil), do: nil

  defp short_path(path) do
    case path |> String.trim() |> String.trim_trailing("/") |> Path.split() |> Enum.take(-2) do
      [] -> path
      ["/", one] -> "/" <> one
      segments -> Path.join(segments)
    end
  end

  defp file(nil), do: nil
  defp file(path), do: path |> String.trim_trailing("/") |> Path.basename()

  # Queries in curly quotes, cut at 60 characters; search syntax whose terms
  # all name a field goes unquoted.
  defp quote_query(nil), do: nil

  defp quote_query(query) do
    query = one_line(query)
    terms = String.split(query, " ", trim: true)

    if terms != [] and Enum.all?(terms, &Regex.match?(~r/^[@\w.\-]+:\S+$/, &1)) do
      query
    else
      cut = if String.length(query) > 60, do: String.slice(query, 0, 59) <> "…", else: query
      "“" <> cut <> "”"
    end
  end

  # Text from a prompt or a description, on one line and cut to the label
  # length. Only the head is read, so a long prompt costs no more than a
  # short one.
  @label_max 120

  defp one_line(text) do
    text
    |> String.slice(0, @label_max * 4)
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
    |> then(fn line ->
      if String.length(line) > @label_max,
        do: String.slice(line, 0, @label_max - 1) <> "…",
        else: line
    end)
  end

  defp text(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp text(_value), do: nil

  # The PR a pr tool names, from its number or its URL.
  defp pr_name(input) do
    case input["number"] || input["repo"] do
      n when is_integer(n) -> "PR ##{n}"
      other -> with t when is_binary(t) <- text(other), do: "PR " <> t
    end
  end

  defp version(n) when is_integer(n), do: n

  defp version(n) when is_binary(n) do
    case Integer.parse(String.trim(n)) do
      {v, ""} -> v
      _ -> nil
    end
  end

  defp version(_n), do: nil

  defp plural(1, word), do: word
  defp plural(_n, word), do: word <> "s"

  @doc """
  The steps of a whole plan list a program sent, however its wire names them: a
  tool call's input or the params of a plan notification. An empty list is an
  empty plan, and nil means there is no list to read, so the last one stands.
  """
  @spec plan_steps(term()) :: [plan_step()] | nil
  def plan_steps(%{} = params) do
    case Enum.find_value(~w(todos plan steps entries), &params[&1]) do
      [] ->
        []

      [_ | _] = items ->
        steps = for %{} = item <- items, step = plan_step(item), do: step
        if steps != [], do: steps

      _none ->
        nil
    end
  end

  def plan_steps(_params), do: nil

  defp plan_step(item) do
    if content = Enum.find_value(~w(content title step), &text(item[&1])),
      do: %{content: one_line(content), status: step_status(item["status"])}
  end

  defp step_status(status) when status in ~w(completed complete done finished), do: :done

  defp step_status(status) when status in ~w(in_progress inProgress running active),
    do: :in_progress

  defp step_status(status) when status in ~w(skipped cancelled), do: :skipped
  defp step_status("failed"), do: :failed
  defp step_status(_unknown), do: :pending

  # Drops nil values and any text that would show JSON, and cuts long
  # words, so an event that carries them stays small.
  defp clean(map) do
    for {k, v} <- map,
        v != nil,
        not (k in [:target, :hint, :error, :said] and is_binary(v) and json_text?(v)),
        into: %{},
        do: {k, cut(v)}
  end

  defp cut(text) when is_binary(text) do
    if String.length(text) > 240, do: String.slice(text, 0, 239) <> "…", else: text
  end

  defp cut(value), do: value
end
