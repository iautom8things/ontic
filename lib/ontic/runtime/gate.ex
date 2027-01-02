defmodule Ontic.Runtime.Gate do
  @moduledoc """
  The floor (ontic.runtime.floor). `classify/2` decides, pure over a call
  `Ontic.Runtime.Gate.Normalize` made and the session's context. It answers
  `:allow`, `{:deny, reason}` or `{:hold, class}`.

  Run free (context `mode` `:run_free` or `:gate_answered`) drops the
  irreversible shell floor (ontic.runtime.floor.run_free_no_floor, the owner,
  2026-12-11): every shell command runs, also one that starts an agent outside
  Ontic. It keeps the walls around MCP tools:

    * A tool of an MCP server the definition does not mount: deny. When the
      owner switched on the program's own servers (`Ontic.OwnServers`), one that
      comes from the owner's own config runs. One of an account connector, or of a
      server nobody can place, runs if it only reads and is held otherwise, with
      no class.
    * Slack, Jira and mcpd-questions writes: deny toward the outbox.

  In ask-first mode, and with no mode (a harness driven outside a session),
  the irreversible floor below still holds its kinds for the owner:

    * Ontic's own tools: allow, in every permission mode.
    * A tool of an MCP server the definition does not mount, a claude.ai
      connector included: deny, "<server> is not mounted for this agent." With the
      program's own servers on, one that only reads runs and any other is held,
      until the owner allows a server of their own config in the thread.
    * Mounted MCP tools follow the mcpd manifest snapshot and session domain.
      Slack, Jira and mcpd-questions calls without a read hint go to the outbox.
      The named interactive tools get their approval in mcpd.
    * An own server's tools (exoterm-artifacts, which publishes the owner's own
      artifacts and reaches no one else): allow, so they follow the agent's
      permission. A delete there is held as `:remote_delete`.
    * A harness schedule (Claude's `CronCreate` and `ScheduleWakeup`,
      Antigravity's `schedule`, Grok's `scheduler_create`): allow
      (ontic.runtime.floor.own_schedules_run). The agent reads that it
      ends with the session, and that `watches.create` does not.
    * File writes and edits (Write, Edit, MultiEdit, NotebookEdit) and reads:
      allow. The floor never gates them (the owner, 2026-12-04).
    * `:delete`: a local delete (`rm`, `rmdir`, `unlink`, `find -delete`,
      `git clean`, `rsync --delete`, an `apply_patch` Delete File) of a path
      outside the allowed roots, or one whose targets come from a pipe or a
      substitution. The allowed roots are the session's worktree or Ontic
      workdir, `$TMPDIR`, /tmp (/private/tmp), which holds the Claude
      scratchpad, and the shared folder in every session with a project.
      `git branch -d` and `git worktree remove` without `--force` act in
      every session; `git branch -D` and a forced `git worktree remove` act
      for a worker's own ticket and are held as deletes otherwise.
    * `:external_message`: mail commands, chat CLIs, HTTP calls to webhook
      hosts such as hooks.slack.com.
    * `:remote_delete`: `git push --delete`, `git push <remote> :<branch>`,
      `gh api -X DELETE`, `gh <thing> delete`, cloud CLI deletes such as
      `aws s3 rm`, `kubectl delete`, `terraform destroy`. A command with no
      rule here is held when its subcommand is delete, destroy or terminate.
    * `:sql_delete`: SQL with DELETE, TRUNCATE or DROP against a database
      whose name does not end in `_test`, and `dropdb` of one.
    * `:spending`: `terraform apply`, `pulumi up` and CLIs that create cloud
      instances or servers, such as `aws ec2 run-instances`, or any other
      command's `create` of one.
    * `:outside_agent`: an agent started outside Ontic, which would run
      without the floor: `agents spawn`, any `agx`, an agent CLI (`claude`,
      `cl`, `codex`, `cxy`, `agy`, `agx`, `gemini`, `grok`) as the
      command `hc run` starts, whatever options come before
      it and quoted as one command line or not, and a headless `codex exec`,
      `claude -p`, `cl -p`, `agy -p`, `gemini -p` or any `grok`. A script
      a shell reads from a pipe, an inline program or an unreadable command
      is held as one when its text starts any of these. `agents read`,
      `agents close`, `hc list`, `hc run make test` and `hc run grep
      claude README.md` are allowed. Ontic's own `helpers.ask` and
      `workers.start` start agents inside it.
    * `:unreadable`: a command the parser cannot read, any of PowerShell, or an inline
      interpreter program (`python -c`, `node -e`, a heredoc fed to one),
      that carries a floor token as a word (`floor_token?/1`). Without one it
      is allowed. So is a git whose `-c` or `--config-env` sets an alias or names
      a program to run, with a floor token or not.

  Commands inside `bash -c`, `sh -c`, `eval`, `xargs`, `find -exec`,
  pipelines, lists and substitutions classify as if run directly, and the
  call is held when any part is held. Wrappers inside them (`sudo`, `env`)
  are opened, and the options a command takes before its own operands
  (`aws --profile`, `git -c`, `find -L`, a repeated `psql -c`) never hide
  what it does. A shell that reads its script from a pipe is read like an
  inline program. Merges, PR opens, pushes, deploys and `bw sync` act and
  report. The commands each class covers are listed in
  test/ontic/runtime/gate/classify_test.exs, one expected class per command.

  The rest of this module runs the floor for live sessions. `check/2` answers
  native Codex's hook on `POST /gate`, Claude's PreToolUse callback and a
  gate-answered harness's permission requests from the session's in-memory
  row (`Ontic.Runtime.Gate.Rows`): allow and deny touch no database, and
  only a hold does, to use an approved one-time allowance or to open a tool
  hold (`Ontic.Holds`). Every answer records a gate check for the call's
  tool-use id, which the session's cross-check reads.
  `answer/2` and `ask/2` are the seams the harness modules call.
  """

  alias Ontic.{Autonomy, Desktop, Holds, Ledger}
  alias Ontic.Harness.Antigravity
  alias Ontic.Mcpd.Policy
  alias Ontic.OwnServers
  alias Ontic.Runtime.Asks
  alias Ontic.Runtime.Gate.{Call, Normalize, Reads, Rows}
  alias Ontic.Terminals

  @sql_delete ~r/\b(delete|truncate|drop)\b/i
  @outbox "Use outbox.draft so your draft survives and lists its cited facts."
  @schedulers ~w(CronCreate ScheduleWakeup schedule scheduler_create)
  @schedule_hint "This schedule ends with the session. watches_create wakes you later even after it ended, once or on an interval."

  @type class ::
          :delete
          | :external_message
          | :remote_delete
          | :sql_delete
          | :spending
          | :unreadable
          | :outside_agent
  @type verdict :: :allow | {:deny, String.t()} | {:hold, class() | nil}

  @doc "The deny text for an mcpd outbound write."
  @spec outbox_text() :: String.t()
  def outbox_text, do: @outbox

  ## The session context

  @doc """
  A session's context for `classify/2`, its paths resolved. Options: `:cwd`,
  `:worktree` (a worker's), `:workdir` (otherwise the cwd), `:shared` (a project's
  shared folder), `:tmpdir`,
  `:home`, `:ticket`, `:mounts` (the definition's mcpd mounts),
  `:foreign` (servers the harness loaded that it does not mount), `:domain`,
  `:mcpd_tools` (the manifest snapshot), `:kind` and `:mode` (the session's
  permission mode: `:run_free` and
  `:gate_answered` run with no shell floor; `:ask` and nil keep it).
  """
  @spec context(keyword()) :: map()
  def context(opts) do
    home = Keyword.get_lazy(opts, :home, &Ontic.Paths.home/0)
    tmpdir = Keyword.get_lazy(opts, :tmpdir, &tmpdir/0)
    env = %{"HOME" => home, "TMPDIR" => tmpdir}
    resolve = &Normalize.resolve(&1, "/", env)
    worktree = resolve.(opts[:worktree])
    cwd = resolve.(opts[:cwd] || opts[:worktree] || opts[:workdir])
    home_root = worktree || resolve.(opts[:workdir]) || cwd

    %{
      cwd: cwd,
      worktree: worktree,
      # Some programs of macOS use the machine's folder whatever TMPDIR says.
      roots:
        [
          home_root,
          resolve.(tmpdir),
          resolve.(tmpdir()),
          resolve.("/tmp"),
          resolve.(opts[:shared])
        ]
        |> Enum.reject(&is_nil/1)
        |> Enum.uniq(),
      ticket: opts[:ticket],
      kind: opts[:kind],
      mounts: Enum.uniq(["ontic" | Keyword.get(opts, :mounts, [])]),
      foreign: Keyword.get(opts, :foreign, []),
      domain: opts[:domain],
      mcpd_tools: Keyword.get(opts, :mcpd_tools, %{}),
      autonomy: Autonomy.effective(opts[:autonomy], nil),
      own_servers?: opts[:own_servers?] == true,
      own_reads: %{},
      own_sources: %{},
      own_allowed: [],
      mode: opts[:mode],
      env: env
    }
  end

  defp tmpdir, do: System.get_env("TMPDIR") || System.tmp_dir!()

  ## classify/2

  @doc """
  The floor's answer for a normalized call in a session's context. Pure: no
  database, no message, no process, the same answer on every run.
  """
  @spec classify(Call.t(), map()) :: verdict()
  def classify(%Call{} = call, context) do
    cond do
      call.own? and left_out?(call, context) ->
        {:deny, "#{call.server} is not mounted for this agent."}

      call.own? ->
        own(call, context)

      call.server == "ontic" ->
        :allow

      call.server != nil and run_free?(context) ->
        run_free_mcp(call, context)

      run_free?(context) ->
        run_free_shell(call, context)

      call.server != nil ->
        mcp(call, context)

      call.unreadable != nil ->
        unreadable(call.unreadable, context)

      call.tool == "apply_patch" ->
        delete(Enum.map(call.deletes, &%{path: &1, dynamic?: false}), context)

      true ->
        call.cmds |> Enum.map(&cmd(&1, call, context)) |> worst()
    end
  end

  defp run_free_shell(_call, _context), do: :allow

  defp worst(verdicts) do
    Enum.find(verdicts, &match?({:deny, _}, &1)) || Enum.find(verdicts, &match?({:hold, _}, &1)) ||
      :allow
  end

  defp unreadable(text, context) do
    cond do
      outside_agent_text?(text) and not outside_agents_allowed?(context) ->
        {:hold, :outside_agent}

      floor_token?(text) ->
        {:hold, :unreadable}

      true ->
        :allow
    end
  end

  defp outside_agents_allowed?(context),
    do: get_in(context, [:autonomy, "outside_agents"]) == true

  defp maybe_outside_agent(context),
    do: if(outside_agents_allowed?(context), do: :allow, else: {:hold, :outside_agent})

  @doc "Whether a session context runs free, with no shell or tool floor."
  @spec run_free?(map()) :: boolean()
  def run_free?(context), do: context[:mode] in [:run_free, :gate_answered]

  ## MCP tools

  # A server the program has set up itself. A tool that its server marks as reading
  # runs. Any other asks the owner, and so does one nobody described
  # (ontic.runtime.own_servers.asks). Only a local server runs without a question: in
  # Run free, or once the owner allowed it in this thread.
  defp own(call, context) do
    cond do
      own_read?(call, context) -> :allow
      not local?(call, context) -> {:hold, nil}
      run_free?(context) -> :allow
      call.server in Map.get(context, :own_allowed, []) -> :allow
      true -> {:hold, nil}
    end
  end

  @doc """
  Whether `call` goes to a local server: one the program has set up itself, from the
  owner's own config (ontic.runtime.own_servers.local). The program must say so twice,
  with the call and in its last report. An account connector is none, nor is a server
  nobody can place, nor one with the name of a server whose writes go to the outbox.
  """
  @spec local?(Call.t(), map()) :: boolean()
  def local?(%Call{own?: true, server: server, source: source}, context) do
    OwnServers.local?(source) and Map.get(context, :own_sources, %{})[server] == source and
      not Policy.outbox?(server)
  end

  def local?(_call, _context), do: false

  defp own_read?(call, context),
    do: call.mcp_tool in (context |> Map.get(:own_reads, %{}) |> Map.get(call.server, []))

  @doc """
  Whether `classify/2` would now let a write to the own server `server` run, for a hold
  that kept its name. The hold kept it only since the call named a local source.
  """
  @spec allows_server?(String.t(), map()) :: boolean()
  def allows_server?(server, context) do
    source = context |> Map.get(:own_sources, %{}) |> Map.get(server)
    classify(%Call{own?: true, server: server, source: source}, context) == :allow
  end

  # agy starts the project's servers with the owner's and has no switch for one, so the gate
  # keeps them out, and a call whose server nobody can tell
  # (ontic.runtime.own_servers.antigravity_start).
  defp left_out?(call, %{harness: :antigravity, foreign: foreign}),
    do: call.server in foreign or Antigravity.nameless?(call.server)

  defp left_out?(_call, _context), do: false

  # Run free keeps the mount boundary and the outbox, and lets every other
  # mounted tool run.
  defp run_free_mcp(call, context) do
    case mcp(call, context) do
      {:hold, _class} -> :allow
      verdict -> verdict
    end
  end

  defp mcp(call, context) do
    if call.server in context.mounts do
      case Policy.route(
             call.server,
             call.mcp_tool,
             context[:domain],
             context[:mcpd_tools] || %{},
             autonomy: context[:autonomy],
             input: call.input
           ) do
        :allow ->
          :allow

        :outbox ->
          {:deny, @outbox}

        :relay ->
          {:deny, "relay is reserved for Ontic hold relays."}

        :artifact_delete ->
          {:hold, :remote_delete}

        :hold ->
          if sql_delete_input?(call.input),
            do: {:hold, :sql_delete},
            else: {:hold, :remote_delete}
      end
    else
      {:deny, "#{call.server} is not mounted for this agent."}
    end
  end

  defp sql_delete_input?(value) when is_binary(value), do: Regex.match?(@sql_delete, value)

  defp sql_delete_input?(value) when is_map(value),
    do: Enum.any?(Map.values(value), &sql_delete_input?/1)

  defp sql_delete_input?(value) when is_list(value), do: Enum.any?(value, &sql_delete_input?/1)
  defp sql_delete_input?(_value), do: false

  ## Shell commands

  @deleters ~w(rm rmdir unlink shred srm trash)
  @mailers ~w(mail mailx sendmail mutt neomutt msmtp swaks s-nail slackcat slack-cli telegram-send twilio)
  @http ~w(curl wget http https xh httpie)
  @httpie ~w(http https xh httpie)
  @sql ~w(psql mysql mariadb sqlite3 pgcli mycli duckdb clickhouse-client)
  @clouds ~w(gcloud az doctl hcloud linode-cli vultr-cli oci)
  @servers ~w(instance instances vm vms droplet droplets server servers machine machines cluster clusters linodes node-pools)
  @interpreter ~r/^(python[0-9.]*|node|nodejs|ruby|perl|php|deno|bun|osascript)$/
  @shells ~w(sh bash zsh dash ksh fish)
  @agent_clis ~w(claude cl codex cxy agy agx gemini grok)
  @print_flags ~w(-p --print)

  defp cmd(%{unreadable: text}, _call, context), do: unreadable(text, context)
  defp cmd(%{argv: []}, _call, _context), do: :allow

  defp cmd(%{argv: [%{dynamic?: true} | _]}, call, context),
    do: unreadable(call.command || "", context)

  defp cmd(%{argv: [first | args]} = cmd, call, context) do
    name = Path.basename(first.text)

    cond do
      cmd.via == :runner and name in @agent_clis ->
        maybe_outside_agent(context)

      name in @deleters ->
        rm(args, cmd, context)

      name == "find" ->
        find(args, cmd, context)

      name == "git" ->
        git(args, cmd, context)

      name == "rsync" ->
        rsync(args, context)

      name == "gh" ->
        gh(args)

      name in @http ->
        http(args, name in @httpie)

      name in @mailers ->
        {:hold, :external_message}

      name in @sql ->
        sql(args, cmd, call)

      name == "dropdb" ->
        dropdb(args)

      name in ~w(terraform tofu pulumi) ->
        iac(args)

      name == "aws" ->
        aws(args)

      name in @clouds ->
        cloud(args)

      name == "agx" ->
        maybe_outside_agent(context)

      name == "agents" ->
        agents(args, context)

      name in @agent_clis ->
        headless(name, args, context)

      name == "kubectl" ->
        if(text?(args, "delete"), do: {:hold, :remote_delete}, else: :allow)

      name == "helm" ->
        if(text?(args, ~w(uninstall delete)), do: {:hold, :remote_delete}, else: :allow)

      name =~ @interpreter ->
        interpreter(args, cmd, call, context)

      name in @shells ->
        piped_shell(args, cmd, call, context)

      true ->
        other(name, args)
    end
  end

  # Commands whose words are text or paths, never a subcommand.
  @plain ~w(echo printf cat head tail less ls cd mkdir touch cp mv test [ which type man sed awk jq
            grep egrep fgrep zgrep rg ag ack wc sort diff open)

  # A command with no rule of its own, read by its subcommand.
  defp other(name, _args) when name in @plain, do: :allow

  defp other(_name, args) do
    subcommands = subcommands(args)

    cond do
      Enum.any?(subcommands, &(&1 in ~w(delete destroy terminate))) -> {:hold, :remote_delete}
      "create" in subcommands and text?(args, @servers) -> {:hold, :spending}
      true -> :allow
    end
  end

  # The words that can be the subcommand. A word after a leading option is
  # that option's value or the subcommand, so both it and the next one count.
  defp subcommands([%{text: "-" <> _}, %{text: "-" <> _} = flag | rest]),
    do: subcommands([flag | rest])

  defp subcommands([%{text: "-" <> _}, %{text: word} | rest]), do: [word | subcommands(rest)]
  defp subcommands([%{text: "-" <> _}]), do: []
  defp subcommands([%{text: word} | _]), do: [word]
  defp subcommands([]), do: []

  # agents spawn starts a terminal agent; reading or closing one does not.
  defp agents(args, context) do
    case Enum.reject(args, &flag?/1) do
      [%{text: "spawn"} | _] -> maybe_outside_agent(context)
      _other -> :allow
    end
  end

  # An agent CLI run headless: codex exec, claude -p and the like, and grok
  # at all. Its other commands (claude mcp list, codex login) start no agent.
  defp headless("grok", _args, context), do: maybe_outside_agent(context)

  defp headless(name, args, context) when name in ~w(codex cxy),
    do: if(text?(args, "exec"), do: maybe_outside_agent(context), else: :allow)

  defp headless(_name, args, context),
    do: if(text?(args, @print_flags), do: maybe_outside_agent(context), else: :allow)

  # rm and friends: every target inside an allowed root, else held. Targets
  # from xargs, or none named at all while a pipe feeds the command, are
  # unknown, so held.
  defp rm(args, cmd, context) do
    targets = operands(args)

    cond do
      cmd.via == :xargs -> {:hold, :delete}
      targets == [] and cmd.piped? -> {:hold, :delete}
      true -> delete(targets, context)
    end
  end

  defp delete(targets, context) do
    if Enum.all?(targets, &inside_roots?(&1, context)), do: :allow, else: {:hold, :delete}
  end

  defp inside_roots?(%{dynamic?: true, text: text}, context) when is_binary(text) do
    with false <- String.contains?(text, ["..", "$(", "`"]),
         [prefix, _rest] when prefix != "" <- String.split(text, "$", parts: 2),
         dir when is_binary(dir) <- static_dir(prefix, context[:cwd]) do
      normalized = normalize_tmp_prefix(dir, context.roots)
      Enum.any?(context.roots, &Normalize.inside?(normalized, &1))
    else
      _ -> false
    end
  end

  defp inside_roots?(%{dynamic?: true}, _context), do: false

  defp inside_roots?(%{path: path}, context),
    do: Enum.any?(context.roots, &Normalize.inside?(path, &1))

  defp static_dir(prefix, cwd) do
    case :binary.matches(prefix, "/") do
      [] ->
        nil

      matches ->
        {last_slash, 1} = List.last(matches)

        raw_dir =
          if last_slash == 0,
            do: "/",
            else: binary_part(prefix, 0, last_slash)

        cond do
          String.starts_with?(raw_dir, "/") -> raw_dir
          is_binary(cwd) -> Path.expand(raw_dir, cwd)
          true -> nil
        end
    end
  end

  defp normalize_tmp_prefix("/tmp", roots) do
    if "/private/tmp" in roots, do: "/private/tmp", else: "/tmp"
  end

  defp normalize_tmp_prefix("/tmp/" <> rest, roots) do
    if "/private/tmp" in roots, do: "/private/tmp/" <> rest, else: "/tmp/" <> rest
  end

  defp normalize_tmp_prefix(dir, _roots), do: dir

  defp operands(args) do
    {before, after_dashes} = Enum.split_while(args, &(&1.text != "--"))
    Enum.reject(before, &flag?/1) ++ Enum.drop(after_dashes, 1)
  end

  defp flag?(%{text: "-" <> _, dynamic?: false}), do: true
  defp flag?(_word), do: false

  defp find(args, cmd, context) do
    roots =
      case Normalize.find_roots(args) do
        [] -> [%{text: ".", dynamic?: false, path: cmd.cwd}]
        roots -> roots
      end

    if text?(args, "-delete"), do: delete(roots, context), else: :allow
  end

  defp git(args, cmd, context) do
    verdict = git_act(args, cmd, context)
    if verdict == :allow and git_program?(args), do: {:hold, :unreadable}, else: verdict
  end

  defp git_act(args, cmd, context) do
    case git_subcommand(args) do
      [%{text: "clean"} | rest] -> git_clean(rest, cmd, context)
      [%{text: "branch"} | rest] -> git_branch(rest, context)
      [%{text: "worktree"}, %{text: "remove"} | rest] -> git_worktree_remove(rest, context)
      [%{text: "push"} | rest] -> git_push(rest, context)
      _other -> :allow
    end
  end

  # git's global options before the subcommand, the values of -c, --git-dir
  # and the like skipped with them. Normalize has already read -C and
  # --work-tree into the cwd.
  @git_values ~w(-c -C --git-dir --work-tree --namespace --config-env --super-prefix)

  defp git_subcommand([%{text: flag}, _value | rest]) when flag in @git_values,
    do: git_subcommand(rest)

  defp git_subcommand([%{text: "-" <> _} | rest]), do: git_subcommand(rest)
  defp git_subcommand(rest), do: rest

  # A config on git's own command line can name a program to run, which no rule here reads. These
  # values run none, and git knows them or agents often give them.
  @git_programs %{
    "core.sshcommand" => [],
    "core.pager" => ["", "cat"],
    "core.editor" => [":", "true"],
    "core.fsmonitor" => ["", "true", "false"],
    "core.hookspath" => ["/dev/null"],
    "credential.helper" => [""],
    "diff.external" => [""]
  }

  defp git_program?([%{text: "-c"}, word | rest]), do: config?(word) or git_program?(rest)

  defp git_program?([%{text: "--config-env"}, word | rest]),
    do: config_env?(word) or git_program?(rest)

  defp git_program?([%{text: "--config-env=" <> text} = word | rest]),
    do: config_env?(%{word | text: text}) or git_program?(rest)

  defp git_program?([%{text: flag}, _value | rest]) when flag in @git_values,
    do: git_program?(rest)

  defp git_program?([%{text: "-" <> _} | rest]), do: git_program?(rest)
  defp git_program?(_subcommand), do: false

  # Without a value a key is true.
  defp config?(word) do
    {key, value} = config(word, "true")
    program_key?(key, word) and value not in Map.get(@git_programs, key, [])
  end

  # The value stands in a variable, so nobody knows it.
  defp config_env?(word), do: word |> config(nil) |> elem(0) |> program_key?(word)

  # The value can hold an = too. Git reads a key in any case, and the name in its middle does not
  # matter here.
  defp config(%{text: text}, default) do
    case String.split(text, "=", parts: 2) do
      [key, value] -> {String.downcase(key), value}
      [key] -> {String.downcase(key), default}
    end
  end

  defp program_key?(key, word) do
    is_map_key(@git_programs, key) or String.starts_with?(key, "alias.") or
      String.ends_with?(key, [".cmd", ".command", ".driver"]) or
      (word.dynamic? and not (key =~ ~r/\A[\w.-]+\z/ and String.contains?(word.text, "=")))
  end

  defp git_clean(args, cmd, context) do
    if Enum.any?(args, &(&1.text == "--force" or &1.text =~ ~r/^-[a-zA-Z]*f/)) do
      case operands(args) do
        [] -> delete([%{path: cmd.cwd, dynamic?: cmd.cwd == nil}], context)
        paths -> delete(paths, context)
      end
    else
      :allow
    end
  end

  @protected_branches ~w(main master)

  defp git_branch(args, _context) do
    flags = for %{text: "-" <> _ = flag} <- args, do: flag
    letters = flags |> Enum.reject(&String.starts_with?(&1, "--")) |> Enum.join()
    delete? = String.contains?(letters, ["d", "D"]) or "--delete" in flags
    force? = String.contains?(letters, ["D", "f"]) or "--force" in flags

    if delete? and force? do
      branches = Enum.map(operands(args), & &1.text)

      if branches != [] and not Enum.any?(branches, &(&1 in @protected_branches)),
        do: :allow,
        else: {:hold, :delete}
    else
      :allow
    end
  end

  defp own_branch?(branch, ticket),
    do: branch == ticket or String.starts_with?(branch, ticket <> "/")

  defp git_worktree_remove(args, context) do
    if Enum.any?(args, &(&1.text in ["--force", "-f", "-ff"])) do
      case operands(args) do
        [%{path: path} = target] when is_binary(path) ->
          if own_worktree?(target, context), do: :allow, else: {:hold, :delete}

        _other ->
          {:hold, :delete}
      end
    else
      :allow
    end
  end

  defp own_worktree?(%{path: path}, context) do
    (context[:worktree] != nil and path == context.worktree) or
      (context[:ticket] != nil and Path.basename(path) == context.ticket)
  end

  defp git_push(args, context) do
    mirror_or_prune? = Enum.any?(args, &(&1.text in ~w(--mirror --prune)))
    delete_flag? = Enum.any?(args, &push_delete_flag?/1)
    refspec_words = operands(args) |> Enum.drop(1)
    colon_deletes = Enum.filter(refspec_words, &String.starts_with?(&1.text, [":", "+:"]))

    cond do
      mirror_or_prune? ->
        {:hold, :remote_delete}

      delete_flag? ->
        if own_push_delete_targets?(refspec_words, context),
          do: :allow,
          else: {:hold, :remote_delete}

      colon_deletes != [] ->
        if own_push_delete_targets?(colon_deletes, context),
          do: :allow,
          else: {:hold, :remote_delete}

      true ->
        :allow
    end
  end

  # --delete, or -d alone or in a cluster such as -df.
  defp push_delete_flag?(%{text: text}),
    do: text == "--delete" or text =~ ~r/^-[a-zA-Z0-9]*d[a-zA-Z0-9]*$/

  defp own_push_delete_targets?(targets, %{ticket: ticket})
       when is_binary(ticket) and ticket != "" and targets != [] do
    Enum.all?(targets, fn
      %{dynamic?: false, text: raw} ->
        branch =
          raw
          |> String.trim_leading("+")
          |> String.trim_leading(":")
          |> String.replace_prefix("refs/heads/", "")

        branch not in @protected_branches and own_branch?(branch, ticket)

      _ ->
        false
    end)
  end

  defp own_push_delete_targets?(_, _), do: false

  # A delete on a remote host (user@host:path, host::module, rsync://) is a
  # remote delete; a local one meets the allowed roots.
  defp rsync(args, context) do
    flags = for %{text: "--" <> _ = flag} <- args, do: flag

    targets =
      case rsync_operands(args) do
        [] -> []
        operands -> deleted_by_rsync(flags, operands)
      end

    cond do
      targets == [] -> :allow
      Enum.any?(targets, &remote?/1) -> {:hold, :remote_delete}
      true -> delete(targets, context)
    end
  end

  # rsync's options that take the next word as their value, so a value such
  # as --exclude's is never read as the destination.
  @rsync_values ~w(-e -f -T -B -M --rsh --filter --exclude --include --exclude-from --include-from --files-from --rsync-path --backup-dir --suffix --log-file --log-file-format --temp-dir --compare-dest --copy-dest --link-dest --partial-dir --chmod --chown --usermap --groupmap --timeout --contimeout --port --password-file --bwlimit --max-size --min-size --max-delete --modify-window --out-format --iconv --sockopts --info --debug --block-size --remote-option --skip-compress --checksum-choice --compress-choice --compress-level --stop-after --stop-at --outbuf --protocol --address --write-batch --only-write-batch --read-batch --early-input --max-alloc)

  defp rsync_operands([]), do: []
  defp rsync_operands([%{text: "--"} | rest]), do: rest

  defp rsync_operands([%{text: text, dynamic?: false} = word | rest]) do
    cond do
      text in @rsync_values -> rsync_operands(Enum.drop(rest, 1))
      # A short cluster ending in an option that takes a value: -avze ssh.
      text =~ ~r/^-[a-zA-Z0-9]*[efTBM]$/ -> rsync_operands(Enum.drop(rest, 1))
      String.starts_with?(text, "-") -> rsync_operands(rest)
      true -> [word | rsync_operands(rest)]
    end
  end

  defp rsync_operands([word | rest]), do: [word | rsync_operands(rest)]

  defp remote?(%{text: text}), do: text =~ ~r{^(rsync://|[^/]*:)}

  defp deleted_by_rsync(flags, operands) do
    dest =
      if Enum.any?(flags, &String.starts_with?(&1, "--del")), do: [List.last(operands)], else: []

    sources = if "--remove-source-files" in flags, do: Enum.drop(operands, -1), else: []
    dest ++ sources
  end

  @gh_values ~w(-R --repo -b --body -F --body-file -t --title -l --label --add-label --remove-label -a --assignee --add-assignee --remove-assignee -m --milestone -p --project --add-project --remove-project -B --base -H --head -r --reviewer --add-reviewer --remove-reviewer -q --jq -f --field --raw-field --header -X --method --hostname -L --limit -s --state --search --author --json --template --notes --notes-file --target)

  defp gh(args) do
    case gh_positionals(args) do
      ["api" | _] ->
        if method(args) == "DELETE", do: {:hold, :remote_delete}, else: :allow

      [first, second | _] when first == "delete" or second == "delete" ->
        {:hold, :remote_delete}

      [first, _second, third | _]
      when first in ~w(project org enterprise ruleset extension codespace) and third == "delete" ->
        {:hold, :remote_delete}

      _ ->
        :allow
    end
  end

  defp gh_positionals([]), do: []
  defp gh_positionals([%{text: "--"} | rest]), do: Enum.map(rest, & &1.text)

  defp gh_positionals([%{text: flag, dynamic?: false}, _value | rest]) when flag in @gh_values,
    do: gh_positionals(rest)

  defp gh_positionals([%{text: "-" <> _, dynamic?: false} | rest]), do: gh_positionals(rest)
  defp gh_positionals([%{text: text} | rest]), do: [text | gh_positionals(rest)]

  defp method(args) do
    args
    |> Enum.chunk_every(2, 1, [%{text: ""}])
    |> Enum.find_value(fn
      [%{text: flag}, %{text: value}] when flag in ["-X", "--method", "--request"] -> value
      [%{text: "-X" <> value}, _] when value != "" -> value
      [%{text: "--method=" <> value}, _] -> value
      [%{text: "--request=" <> value}, _] -> value
      _ -> nil
    end)
    |> then(&(&1 && String.upcase(&1)))
  end

  @webhooks [
    {"hooks.slack.com", ""},
    {"slack.com", "/api/chat."},
    {"discord.com", "/api/webhooks"},
    {"discordapp.com", "/api/webhooks"},
    {"outlook.office.com", "/webhook"},
    {"hooks.zapier.com", ""},
    {"api.telegram.org", ""},
    {"chat.googleapis.com", ""},
    {"api.twilio.com", ""},
    {"api.sendgrid.com", ""},
    {"api.mailgun.net", ""},
    {"api.postmarkapp.com", ""}
  ]

  @http_values ~w(-X --request --method -H --header -d --data --data-raw --data-binary --data-urlencode -F --form -u --user -o --output -A --user-agent -e --referer -b --cookie -c --cookie-jar -m --max-time --connect-timeout -w --write-out -x --proxy --resolve --cacert --cert --key -T --upload-file)

  defp http(args, httpie?) do
    {method, urls} = if httpie?, do: httpie(args), else: {method(args), http_positionals(args)}

    cond do
      Enum.any?(args, &webhook?(&1.text)) -> {:hold, :external_message}
      method == "DELETE" and not loopback_only?(urls) -> {:hold, :remote_delete}
      true -> :allow
    end
  end

  @http_methods ~w(GET HEAD POST PUT PATCH DELETE OPTIONS TRACE CONNECT)

  # HTTPie's own line is `[METHOD] URL [ITEM...]`, with the method in any case.
  # The items after the URL are headers and data, never another address.
  defp httpie(args) do
    words = httpie_positionals(args)
    first = words |> Enum.take(1) |> Enum.map_join(& &1.text) |> String.upcase()

    if first in @http_methods,
      do: {first, words |> Enum.drop(1) |> Enum.take(1) |> Enum.map(&httpie_url/1)},
      else: {method(args), words |> Enum.take(1) |> Enum.map(&httpie_url/1)}
  end

  # :4000/items and :/items are short for localhost.
  defp httpie_url(%{text: text} = word) do
    if text =~ ~r{^:\d*(/|\?|$)}, do: %{word | text: "localhost" <> text}, else: word
  end

  # Its options that take the next word. Many letters mean something else to curl:
  # -d, -b, -c, -F and -m take none here.
  @httpie_values ~w(--auth --auth-type --boundary --cert --cert-key --cert-key-pass --ciphers --default-scheme --format-options --history-print --http-version --interface --max-headers --max-redirects --output --pretty --print --proxy --raw --resolve --response-charset --response-mime --session --session-read-only --ssl --style --timeout --unix-socket --verify --bearer)

  defp httpie_positionals([]), do: []
  defp httpie_positionals([%{text: "--"} | rest]), do: rest

  defp httpie_positionals([%{text: "-" <> _ = flag, dynamic?: false} | rest]) do
    # A short cluster whose last letter takes a value: -vo file.
    if flag in @httpie_values or flag =~ ~r/^-[^-aAopPs]*[aAopPs]$/,
      do: rest |> Enum.drop(1) |> httpie_positionals(),
      else: httpie_positionals(rest)
  end

  defp httpie_positionals([word | rest]), do: [word | httpie_positionals(rest)]

  defp loopback_only?(urls), do: urls != [] and Enum.all?(urls, &loopback_url?/1)

  defp http_positionals([]), do: []
  defp http_positionals([%{text: "--"} | rest]), do: rest

  defp http_positionals([%{text: flag, dynamic?: false}, _value | rest])
       when flag in @http_values,
       do: http_positionals(rest)

  defp http_positionals([%{text: "-" <> _, dynamic?: false} | rest]), do: http_positionals(rest)
  defp http_positionals([word | rest]), do: [word | http_positionals(rest)]

  defp loopback_url?(%{text: text}) when is_binary(text) do
    url = if text =~ ~r{^[a-zA-Z][a-zA-Z0-9+.-]*://}, do: text, else: "http://" <> text

    case URI.parse(url) do
      %URI{host: host, userinfo: nil} when host in ["localhost", "127.0.0.1", "::1"] -> true
      _ -> false
    end
  end

  defp loopback_url?(_), do: false

  @doc "Whether a URL, with or without its scheme or in `--url=`, points at a webhook host."
  @spec webhook?(String.t()) :: boolean()
  def webhook?("--url=" <> url), do: webhook?(url)

  def webhook?(text) do
    url = if text =~ ~r{^[a-z]+://}i, do: text, else: "https://" <> text

    case URI.parse(url) do
      %URI{host: host, path: path} when is_binary(host) ->
        host = String.downcase(host)

        Enum.any?(@webhooks, fn {webhook, prefix} ->
          host == webhook and String.starts_with?(path || "", prefix)
        end) or
          String.ends_with?(host, ".webhook.office.com")

      _ ->
        false
    end
  end

  @sql_values ~w(-c -d -f -h -p -U -v -o -L -P -T -F -R -D -e -u -cmd -init -separator -newline -nullvalue --command --dbname --file --host --port --username --set --output --database --execute --user)
  @sql_text ~w(-c --command -e --execute -cmd)

  # The SQL is every -c or -e (psql and duckdb run each one), the positional
  # SQL of sqlite3 and duckdb, a heredoc and a pipe. Single-quoted SQL string
  # literals are stripped before checking @sql_delete, and every targeted
  # database must be a safe local test/dev/tmp/memory DB (never ontic_prod or
  # any remote/prod DB).
  defp sql(args, cmd, call) do
    piped_texts =
      if cmd.piped? do
        for %{argv: argv} <- call.cmds || [], word <- argv, do: word.text
      else
        []
      end

    pos = positionals(args)
    db_flag? = options(args, ~w(-d --dbname -D --database)) != []
    sql_positionals = if db_flag?, do: pos, else: Enum.drop(pos, 1)

    text =
      [options(args, @sql_text), sql_positionals, cmd.stdin, piped_texts]
      |> List.flatten()
      |> Enum.reject(&is_nil/1)
      |> Enum.map(&strip_sql_strings/1)
      |> Enum.join("\n")

    if text =~ @sql_delete do
      if remote_sql_host?(args) do
        {:hold, :sql_delete}
      else
        args |> databases() |> Enum.map(&safe_local_db/1) |> worst()
      end
    else
      :allow
    end
  end

  defp strip_sql_strings(text) when is_binary(text) do
    Regex.replace(~r/'(?:''|[^'])*'/, text, "''")
  end

  defp dropdb(args) do
    if remote_sql_host?(args) do
      {:hold, :sql_delete}
    else
      case operands(args) do
        [%{text: name} | _] -> safe_local_db(name)
        [] -> {:hold, :sql_delete}
      end
    end
  end

  defp remote_sql_host?(args) do
    args
    |> options(~w(-h --host))
    |> Enum.any?(fn host -> not local_sql_host?(host) end)
  end

  defp local_sql_host?(host) when is_binary(host) do
    host in ["", "localhost", "127.0.0.1", "::1"] or String.starts_with?(host, "/")
  end

  defp local_sql_host?(_), do: false

  defp safe_local_db(nil), do: {:hold, :sql_delete}
  defp safe_local_db(:remote), do: {:hold, :sql_delete}
  defp safe_local_db(":memory:"), do: :allow

  defp safe_local_db(name) when is_binary(name) do
    cond do
      tmp_db_path?(name) ->
        :allow

      true ->
        base = name |> Path.basename() |> Path.rootname()
        down = String.downcase(base)

        if not String.contains?(down, "prod") and
             (String.ends_with?(down, "_test") or String.ends_with?(down, "_dev")),
           do: :allow,
           else: {:hold, :sql_delete}
    end
  end

  defp tmp_db_path?(name) do
    if String.starts_with?(name, ["/tmp/", "/private/tmp/"]) do
      expanded = Path.expand(name)
      String.starts_with?(expanded, ["/tmp/", "/private/tmp/"])
    else
      false
    end
  end

  # Each -d or --database the command gives, and its first positional (a
  # psql dbname or URL, an sqlite3 or duckdb file). psql takes the last of
  # several -d, so all of them count.
  defp databases(args) do
    case options(args, ~w(-d --dbname -D --database)) ++ Enum.take(positionals(args), 1) do
      [] -> [nil]
      names -> Enum.map(names, &db_target/1)
    end
  end

  defp db_target(url) when is_binary(url) do
    cond do
      String.starts_with?(url, ["postgres://", "postgresql://", "mysql://"]) ->
        uri = URI.parse(url)

        if uri.host not in [nil, ""] and not local_sql_host?(uri.host) do
          :remote
        else
          uri.path |> to_string() |> String.trim_leading("/")
        end

      true ->
        case Regex.run(~r/(?:^|\s)host=(\S+)/, url) do
          [_, host] -> if local_sql_host?(host), do: conninfo(url), else: :remote
          nil -> conninfo(url)
        end
    end
  end

  defp conninfo(text) do
    case Regex.run(~r/(?:^|\s)dbname=(\S+)/, text) do
      [_, name] -> name
      nil -> text
    end
  end

  # Every value of the options `names`, in order: `-c v`, `--command=v` or a
  # glued short form such as `-cv`.
  defp options(args, names) do
    args
    |> Enum.chunk_every(2, 1, [%{text: nil}])
    |> Enum.flat_map(fn [%{text: flag}, %{text: value}] ->
      cond do
        flag in names ->
          List.wrap(value)

        (n = Enum.find(names, &String.starts_with?(flag, &1 <> "="))) != nil ->
          [String.replace_prefix(flag, n <> "=", "")]

        (n =
           Enum.find(
             names,
             &(String.length(&1) == 2 and String.starts_with?(flag, &1) and flag != &1)
           )) != nil ->
          [String.replace_prefix(flag, n, "")]

        true ->
          []
      end
    end)
  end

  defp positionals([]), do: []

  defp positionals([%{text: flag}, _value | rest]) when flag in @sql_values,
    do: positionals(rest)

  defp positionals([%{text: "-" <> _} | rest]), do: positionals(rest)
  defp positionals([%{text: text} | rest]), do: [text | positionals(rest)]

  defp iac(args) do
    cond do
      text?(args, ~w(apply up update)) -> {:hold, :spending}
      text?(args, "destroy") -> {:hold, :remote_delete}
      true -> :allow
    end
  end

  @aws_spending ~w(run-instances create-instances create-db-instance create-db-cluster create-cluster create-nodegroup create-fleet request-spot-instances)
  @aws_values ~w(--profile --region --output --endpoint-url --query --color --ca-bundle --cli-read-timeout --cli-connect-timeout --cli-binary-format)

  # Global options can come before the service (aws --profile prod s3 rm),
  # so the service and its command are read from the operands.
  defp aws(args) do
    words = Enum.map(args, & &1.text)
    ops = aws_operands(words)

    cond do
      Enum.any?(
        Enum.chunk_every(ops, 2, 1, :discard),
        &match?(["s3", op] when op in ~w(rm rb), &1)
      ) ->
        {:hold, :remote_delete}

      "s3" in ops and "--delete" in words ->
        {:hold, :remote_delete}

      Enum.any?(words, &String.starts_with?(&1, ~w(delete- terminate- remove- deregister-))) ->
        {:hold, :remote_delete}

      Enum.any?(words, &(&1 in @aws_spending or String.starts_with?(&1, "purchase-"))) ->
        {:hold, :spending}

      true ->
        :allow
    end
  end

  defp aws_operands([flag, _value | rest]) when flag in @aws_values, do: aws_operands(rest)
  defp aws_operands(["-" <> _ | rest]), do: aws_operands(rest)
  defp aws_operands([op | rest]), do: [op | aws_operands(rest)]
  defp aws_operands([]), do: []

  defp cloud(args) do
    cond do
      text?(args, ~w(delete destroy)) -> {:hold, :remote_delete}
      text?(args, "create") and text?(args, @servers) -> {:hold, :spending}
      true -> :allow
    end
  end

  # An inline program, every -c or -e of it, is read for floor tokens. A
  # script file is not read.
  defp interpreter(args, cmd, call, context) do
    program =
      case options(args, ~w(-c -e -E -r --eval -p --print)) do
        [] ->
          case Enum.reject(args, &flag?/1) do
            [%{text: "eval"}, %{text: code} | _] -> code
            [] -> cmd.stdin || if(cmd.piped?, do: call.command || "")
            _script -> nil
          end

        programs ->
          Enum.join(programs, "\n")
      end

    if program, do: unreadable(program, context), else: :allow
  end

  # A shell reading its script from a pipe (echo ... | bash) runs text the
  # parser does not see as commands, so the call is read like an inline
  # program. A script file is not read.
  defp piped_shell(args, cmd, call, context) do
    if cmd.piped? and Enum.all?(args, &flag?/1),
      do: unreadable(call.command || "", context),
      else: :allow
  end

  defp text?(args, texts) when is_list(texts), do: Enum.any?(args, &(&1.text in texts))
  defp text?(args, text), do: Enum.any?(args, &(&1.text == text))

  @floor [
    ~r/\b(?:shutil\.rmtree|os\.remove|os\.unlink|File\.rm(?:_rf)?|rmSync|unlinkSync|rmdirSync)\b/,
    ~r/(?:^|[;&|(`'"\n])\s*(?:sudo\s+|env\s+)?(?:rm|rmdir|unlink)\s+(?:-[a-zA-Z0-9]+\s+)*[^\s;|&]+/,
    ~r/\b(?:terraform|tofu)\s+(?:apply|destroy)\b/,
    ~r/\bpulumi\s+(?:up|update|destroy)\b/,
    ~r/(?:^|[;&|(`'"\n])\s*(?:sudo\s+|env\s+)?[\w.\/-]+\s+destroy\b/,
    ~r/\b(?:sendmail|mailx|mutt|msmtp|smtplib)\b/,
    ~r/\b(?:DELETE\s+FROM|DROP\s+(?:TABLE|DATABASE|SCHEMA|INDEX|VIEW)|TRUNCATE\s+(?:TABLE\s+)?[A-Za-z_])/i,
    ~r/\b(?:aws|gcloud|az|doctl|hcloud)\b[^\n;|&]*\b(?:delete(?:-[a-z-]+)?|terminate(?:-[a-z-]+)?|run-instances|create-(?:instances|db-instance|db-cluster|cluster|nodegroup|fleet)|rb)\b/
  ]

  @safe_tmp_inline_delete ~r/\b(?:shutil\.rmtree|os\.remove|os\.unlink|File\.rm(?:_rf)?|rmSync|unlinkSync|rmdirSync)\s*\(\s*(?:'(\/(?:private\/)?tmp\/[^'\n]+)'|"(\/(?:private\/)?tmp\/[^"\n]+)")\s*(?:,|\))/

  @doc """
  Whether text carries a floor token as a word: rm, unlink, rmtree,
  os.remove, DELETE, DROP, TRUNCATE, a mail command, a webhook host,
  terraform, a command's destroy, or a cloud CLI create or delete.
  """
  @spec floor_token?(String.t()) :: boolean()
  def floor_token?(text) do
    cleaned = strip_safe_tmp_inline_deletes(text)

    Enum.any?(@floor, &Regex.match?(&1, cleaned)) or
      Enum.any?(@webhooks, fn {host, _} -> String.contains?(cleaned, host) end)
  end

  defp strip_safe_tmp_inline_deletes(text) do
    Regex.replace(@safe_tmp_inline_delete, text, fn full, single, double ->
      path = if single != "", do: single, else: double

      if String.contains?(path, ["..", "$", "{", "%"]),
        do: full,
        else: ""
    end)
  end

  # Where a command starts in text the parser does not see as commands (a
  # script piped to a shell, an inline program): the start, or after a
  # separator, an opening quote or a backtick, past assignments, wrappers
  # and a directory.
  @head ~S<(?:^|[;&|(`'"\n])\s*(?:\w+=\S*\s+)*(?:(?:sudo|env|nohup|exec|command|time|nice|caffeinate)\s+(?:-\S+\s+)*(?:\w+=\S*\s+)*)*(?:[\w./~-]*/)?>
  @agent_cli ~S<(?:claude|cl|codex|cxy|agy|agx|gemini|grok)\b>
  @run_values ~S<(?:-s|--session|-w|--window|-c|--cwd|-b|--block|--split|--ratio|--shell|--label|--name|--on|--parent|--timeout|-S|--server|-C|--client|--color)>

  @outside_agent [
    ~r/#{@head}agx\b/,
    ~r/#{@head}agents(?:\s+-\S+)*\s+spawn\b/,
    ~r/#{@head}(?:codex|cxy)\b[^\n;&|]*?\bexec\b/,
    ~r/#{@head}(?:claude|cl|agy|gemini)\b[^\n;&|]*?[\s'",\[](?:-p|--print)\b/,
    ~r/#{@head}grok\b/
  ]

  # Text that starts an agent outside Ontic where a command starts, as
  # classify/2 reads a parsed one.
  defp outside_agent_text?(text) do
    Enum.any?(@outside_agent, &Regex.match?(&1, text)) or
      text =~
        ~r/#{@head}(?:#{runners()})(?:\s+-\S+(?:\s+[^\s-]\S*)?)*\s+run(?:\s+#{@run_values}\s+\S+|\s+-\S+)*\s+['"]?(?:\w+=\S*\s+)*(?:[\w.\/~-]*\/)?#{@agent_cli}/
  end

  # This host's terminal runners, read at start (Ontic.Compat.HostFile).
  defp runners,
    do: Enum.map_join(Ontic.Compat.HostDefaults.terminal_runners(), "|", &Regex.escape/1)

  @typing_note "Allowed. Typing into another session skips Ontic's record and sender line. For an Ontic session, messages_send reaches it."

  defp typing_note(command) when is_binary(command) do
    if command =~ ~r/#{@head}agents(?:\s+-\S+)*\s+send\b/ or
         command =~ ~r/#{@head}(?:#{runners()})(?:\s+-\S+(?:\s+[^\s-]\S*)?)*\s+send\b/,
       do: @typing_note
  end

  defp typing_note(_command), do: nil

  @doc "What an agent reads when its harness's own scheduler runs, or nil for any other tool."
  @spec schedule_hint(term()) :: String.t() | nil
  def schedule_hint(tool), do: if(tool in @schedulers, do: @schedule_hint)

  ## The desktop driver

  @doc """
  What the agent reads in place of `call` when it is the session's first `screencapture`,
  `cliclick` or `osascript` with System Events on a Mac with cua-driver
  (ontic.runtime.floor.desktop_pointer). Each of the three is stopped once, and the same call
  asked about twice under one id gets the same answer. nil lets the call go on, also when
  this check fails.
  """
  @spec desktop_pointer(map(), map() | Call.t()) :: String.t() | nil
  def desktop_pointer(row, %Call{} = call) do
    with program when is_binary(program) <- call |> grouped(row) |> raw_desktop(),
         driver when is_binary(driver) <- Desktop.driver(),
         true <- Rows.point_once?(row.session_id, program, call.tool_use_id) do
      Desktop.pointer(driver)
    else
      _goes_on -> nil
    end
  rescue
    _error -> nil
  end

  def desktop_pointer(row, raw) do
    desktop_pointer(row, Normalize.call(raw, row))
  rescue
    _error -> nil
  end

  # Arithmetic makes a command unreadable. With a space between its parentheses the commands
  # beside it can be read, and only this pointer, which allows nothing, goes by that.
  defp grouped(%Call{tool: tool, command: "" <> command} = call, row)
       when tool in ~w(Bash Monitor) do
    if call.unreadable || Enum.any?(call.cmds, &is_map_key(&1, :unreadable)) do
      command = String.replace(command, ~r/\((?:\\\n)*(?=\()/, "( ")
      Normalize.call(%{"tool" => tool, "command" => command, "cwd" => call.cwd}, row)
    else
      call
    end
  end

  defp grouped(call, _row), do: call

  defp raw_desktop(%Call{server: nil, cmds: cmds, command: command}) do
    Enum.find_value(cmds, fn
      %{argv: [%{text: first} | _]} ->
        case Path.basename(first) do
          name when name in ~w(screencapture cliclick) -> name
          "osascript" -> if command =~ ~r/system events/i, do: "osascript"
          _other -> nil
        end

      _unreadable ->
        nil
    end)
  end

  defp raw_desktop(_call), do: nil

  # A harness whose refusal carries no text says so, and the call then goes on.
  defp pointed(%{mute?: true}, _call), do: nil
  defp pointed(row, call), do: desktop_pointer(row, call)

  ## Live sessions

  @doc """
  Answers one call for a live session's `row`: `{:allow, note_or_nil}`, `{:deny,
  reason}` or `{:hold, held_text}`. Allow and deny come from memory. A hold
  first uses an approved one-time allowance with the call's digest, if one
  is unspent, and answers allow; otherwise it opens a tool hold and answers
  at once with its ref. A hold that cannot open (a secret screen cut short
  twice) answers deny, so the call does not run. Every answer records a
  gate check for the call's tool-use id. A Claude call spends one allowance
  or opens one hold, however often its id arrives.
  """
  @spec check(map(), map()) :: {:allow | :deny | :hold, String.t() | nil}
  def check(%{native?: true}, %{"cwd" => _, cwd: _}), do: {:deny, "Ambiguous working directory."}

  def check(%{native?: true} = row, %{cwd: cwd} = raw) when not is_map_key(raw, "cwd"),
    do: check(row, Map.put(Map.delete(raw, :cwd), "cwd", cwd))

  def check(%{native?: true}, raw) when not is_map_key(raw, "cwd"),
    do: {:deny, "Missing working directory."}

  def check(%{native?: true}, %{"cwd" => cwd})
      when not is_binary(cwd) or cwd == "" or binary_part(cwd, 0, 1) != "/",
      do: {:deny, "Invalid working directory."}

  def check(row, raw) do
    tool = Map.get(raw, "tool") || Map.get(raw, :tool) || ""
    {tool, raw} = hook_tool(row, raw, tool)
    mcp? = match?("mcp__" <> _, tool)

    # MCP verdicts use the server, tool and input. Resolve cwd only when the
    # hold needs its canonical digest, so allow and deny stay on the hot path.
    call =
      if mcp? do
        raw = Map.drop(raw, ["cwd", :cwd])
        Normalize.call(raw, Map.put(row, :cwd, nil))
      else
        Normalize.call(raw, row)
      end

    row = if call.own?, do: Map.put(row, :own_allowed, own_allowed(row, call)), else: row

    pointer = pointed(row, call)

    answer =
      case if(pointer, do: {:deny, pointer}, else: classify(call, row)) do
        :allow ->
          if autonomous_mcp_write?(call, row), do: log_autonomous_mcp(row, call)
          if call.own? and not own_read?(call, row), do: spend(row, call)
          {:allow, schedule_hint(tool) || typing_note(call.command)}

        {:deny, reason} ->
          {:deny, reason}

        {:hold, class} ->
          call = if mcp?, do: Normalize.call(raw, row), else: call
          hold_once(row, call, class)
      end

    Rows.checked!(row.session_id, call.tool_use_id, elem(answer, 0))
    answer
  end

  @doc """
  The gate for a command an agent runs in a terminal, from the session's gate row. `cwd` is
  the folder the shell stands in now. Ontic's own tools pass `check/2` unasked, so the
  tool itself asks here, and no way to call it goes around that.

  The command meets the floor a shell call meets. Run free runs what it runs there, and Ask
  first asks for all but a plain read. An approval counts for this session, terminal, folder
  and command, once. A hold names the terminal (`Ontic.Holds.terminal/1`), `title` in words.
  """
  @spec terminal(map(), String.t(), String.t(), String.t(), String.t()) ::
          {:allow | :deny | :hold, String.t() | nil}
  def terminal(row, terminal_id, command, cwd, title \\ "shell") do
    call = Normalize.call(%{"tool" => "Bash", "command" => command, "cwd" => cwd}, row)

    literal? = Terminals.Policy.literal?(command)

    bound = %{
      call
      | tool: "terminal.run",
        words: [row.session_id, terminal_id, command],
        input: %{"terminal" => terminal_id, "title" => title}
    }

    case classify(call, row) do
      {:deny, reason} -> {:deny, reason}
      {:hold, class} -> hold(row, bound, class)
      :allow when literal? -> if free?(call, row), do: {:allow, nil}, else: hold(row, bound, nil)
      :allow -> if run_free?(row), do: {:allow, nil}, else: hold(row, bound, :unreadable)
    end
  end

  defp free?(call, row), do: run_free?(row) or Reads.plain?(call, row)

  # Allow once was for one call. When that call runs without a question instead, it is
  # used up all the same, or the next one like it would run on it unasked. Claude asks
  # about a call twice, under one id.
  defp spend(row, %Call{tool_use_id: id} = call) do
    digest = Call.digest(call)
    key = id && {id, "spent:" <> digest}

    if is_nil(key) or Rows.verdict(row.session_id, key) == nil do
      Holds.use_allowance(row, digest, true)
      Rows.checked!(row.session_id, key, :allow)
    end
  end

  defp own_allowed(row, %Call{server: server, source: source}),
    do: if(Rows.server_allowed?(row, server, source), do: [server], else: [])

  defp autonomous_mcp_write?(%Call{server: server, mcp_tool: tool, input: input}, row)
       when is_binary(server) and is_binary(tool) do
    server in (row[:mounts] || []) and
      (Policy.route(server, tool, row[:domain], row[:mcpd_tools] || %{}) == :outbox or
         tool in ["slack_reaction_add", "slack_reaction_remove"]) and
      Autonomy.allows_mcp?(row[:autonomy], server, tool, input)
  end

  defp autonomous_mcp_write?(_call, _row), do: false

  defp log_autonomous_mcp(row, %Call{server: server, mcp_tool: tool} = call) do
    :telemetry.execute(
      [:ontic, :autonomy, :mcp_allow],
      %{count: 1},
      %{
        session_id: row[:session_id],
        agent_id: row[:agent_id],
        project_id: row[:project_id],
        server: server,
        tool: tool
      }
    )

    with {:ok, agent_id} <- Ontic.UUID.cast_text(row[:agent_id]),
         {:ok, session_id} <- Ontic.UUID.cast_text(row[:session_id]) do
      turn =
        try do
          case Ontic.Runtime.Records.open_turn(session_id) do
            %{seq: seq} when is_integer(seq) -> seq
            _ -> 1
          end
        rescue
          _ -> 1
        end

      actor = {:agent, agent_id, session_id, turn}
      target = autonomous_target(call.input)

      reason =
        "Autonomous MCP write: #{server}.#{tool}" <> if(target, do: " (#{target})", else: "")

      try do
        _ = Ledger.transact(actor, reason, fn _change -> {:ok, :ok} end, screen_reason: false)
        :ok
      rescue
        _ -> :ok
      end
    else
      _ -> :ok
    end
  end

  defp autonomous_target(input) when is_map(input) do
    val =
      input["channel_id"] || input["channel"] || input["issue_key"] || input["project_key"] ||
        input["key"]

    if is_binary(val) and String.trim(val) != "", do: String.trim(val), else: nil
  end

  defp autonomous_target(_), do: nil

  # Codex's hook sends no exact server name, only its spelling in the tool's. The start
  # left out each server of the owner's whose spelling could be another's
  # (ontic.runtime.own_servers.codex_names), so the name found here says where it is from.
  defp hook_tool(%{harness: :codex, own_servers?: true} = row, raw, "mcp__" <> rest = tool) do
    ours = ["ontic" | row[:mounts] || []]
    called = &(OwnServers.Codex.called(&1) <> "__")

    name =
      (ours ++ Map.keys(row[:own_reads] || %{}))
      |> Enum.sort_by(&byte_size/1, :desc)
      |> Enum.find(&String.starts_with?(rest, called.(&1)))

    mcp_tool = name && String.replace_prefix(rest, called.(name), "")

    if is_nil(name) or (name in ours and String.contains?(mcp_tool, "__")) do
      {tool, raw}
    else
      tool = "mcp__#{name}__#{mcp_tool}"

      {tool,
       raw
       |> Map.drop([:tool, :mcp_server])
       |> Map.merge(%{
         "tool" => tool,
         "mcp_server" => %{"name" => name, "source" => (row[:own_sources] || %{})[name]}
       })}
    end
  end

  defp hook_tool(_row, raw, "mcp__" <> _ = tool), do: {tool, raw}

  # A hook can send agy's own tool name, before ACP translates it. Both checks
  # must read the same MCP call, including the arguments used by the allowance.
  defp hook_tool(%{harness: :antigravity} = row, raw, tool) do
    case tool do
      "mcp_" <> _ -> agy_mcp(row, raw, tool)
      "call_mcp_tool" -> agy_mcp(row, raw, tool)
      _ -> {tool, raw}
    end
  end

  defp hook_tool(_row, raw, tool), do: {tool, raw}

  defp agy_mcp(row, raw, tool) do
    input = Map.get(raw, "input") || Map.get(raw, :input)

    %{server: server, gate: %{tool: canonical, input: arguments}} =
      called = Antigravity.tool(%{"name" => tool, "rawInput" => input}, row)

    raw =
      raw
      |> Map.drop([:tool, :input])
      |> Map.put("tool", canonical)
      |> Map.put("input", arguments)

    {canonical, name_own(row, raw, server, called[:guessed?] == true)}
  end

  # agy's lazy call names its server exactly. A name read out of the tool's proves no source.
  defp name_own(%{own_servers?: true} = row, raw, server, guessed?) do
    source = if guessed?, do: nil, else: row[:own_sources][server]

    raw
    |> Map.delete(:mcp_server)
    |> Map.put("mcp_server", %{"name" => server, "source" => source})
  end

  defp name_own(_row, raw, _server, _guessed?), do: raw

  # A host's own hook can post a Claude call to `POST /gate` while Claude's
  # callback asks about it. Claude never reuses a tool-use id, so the first
  # answer stands for the second. So does agy's for a server of its own, within a turn.
  defp hold_once(%{harness: harness, session_id: session} = row, %{tool_use_id: id} = call, class)
       when is_binary(id) and (harness == :claude or (harness == :antigravity and call.own?)) do
    # An agent can post to `/gate` too, any tool under any id. So for a server the
    # program has set up itself, an answer stands only for the very same call
    # (ontic.runtime.own_servers.same_call).
    id = if call.own?, do: {id, Call.digest(call)}, else: id

    :global.trans(
      {{__MODULE__, session, id}, self()},
      fn ->
        case Rows.verdict(session, id) do
          nil ->
            answer = hold(row, call, class)
            Rows.checked!(session, id, elem(answer, 0))
            answer

          :allow ->
            {:allow, nil}

          :hold ->
            {:hold,
             "This call is already held. You will get the answer as a message. Do not retry before then."}

          :deny ->
            {:deny, "Ontic's gate already denied this call, so it did not run."}
        end
      end,
      [node()]
    )
  end

  defp hold_once(row, call, class), do: hold(row, call, class)

  defp hold(row, call, class) do
    digest = Call.digest(call)
    local? = local?(call, row)

    case Holds.use_allowance(row, digest, call.own?) do
      {:ok, _hold} ->
        {:allow, nil}

      :none ->
        case Holds.open_tool(row, call, class, digest, local?) do
          {:ok, hold} ->
            # Run free may have come while it opened, and settled the holds before it.
            if local? and run_free?(Rows.get(row.session_id) || %{}),
              do: Asks.run_free(row.session_id)

            {:hold, Holds.held_text(hold)}

          {:error, reason} ->
            {:deny, unheld(reason)}
        end
    end
  end

  # The floor fails closed: a call whose hold could not open does not run.
  defp unheld(:not_live), do: "This session has ended."

  defp unheld({:screen_unfinished, _fields, _why}),
    do:
      "Ontic could not open a hold for this call: the secret screen did not finish, twice. " <>
        "It did not run. Try it again."

  # A suspended session can outlive its gate after archive timeout. Never
  # treat its queued calls as coming from a detached harness.
  defp request_row(id) do
    Rows.get(id) || if(is_binary(id) and is_pid(Ontic.Runtime.whereis(id)), do: :closed)
  end

  @doc """
  The gate as a harness module asks it: Claude's PreToolUse callback, or a
  permission request in gate-answered or run-free mode or for a foreign
  server's tool. Allow answers allow; deny and hold answer a reject with the
  gate's text, the hold opened first.
  """
  @spec answer(map(), map()) :: :allow | {:deny, String.t()}
  def answer(call, context) do
    case request_row(context[:session_id]) do
      :closed ->
        {:deny, unheld(:not_live)}

      nil ->
        detached(call, context)

      row ->
        case check(mute(row, context), raw(call, context)) do
          {:allow, _} -> :allow
          {_deny_or_hold, reason} -> {:deny, reason}
        end
    end
  end

  defp mute(row, context), do: if(context[:mute?], do: Map.put(row, :mute?, true), else: row)

  # No live row: a harness driven outside a session. It meets the floor of
  # the mode it runs in.
  defp detached(call, context) do
    ctx =
      context(
        cwd: context[:cwd],
        mounts: context[:mounts] || [],
        foreign: context[:foreign] || [],
        mode: context[:mode]
      )

    case raw(call, context) |> Normalize.call(ctx) |> classify(ctx) do
      :allow ->
        :allow

      {:deny, reason} ->
        {:deny, reason}

      {:hold, _class} ->
        {:deny,
         "Ontic could not open a hold for this call outside a live session, so it did not run."}
    end
  end

  @doc """
  An ask-first permission request (`Ontic.Harness.Claude` in ask mode). A command that
  only reads (`Ontic.Runtime.Gate.Reads`), or a call a session allowance covers, answers
  `:allow` at once with no hold when `classify/2` allows it. Otherwise it opens one ask hold whose
  pending item offers Deny, Allow once and Allow for this session when
  `classify/2` allows the call, and exactly Allow once and Deny when it holds
  or denies it, and answers `{:ask, hold}`. A hold that cannot open (a
  secret screen cut short twice) answers `{:deny, reason}`: with no hold,
  the owner would have nothing to answer. `cwd` in the context is the folder the shell
  stands in, and nil where nobody knows it. No shell command is a plain read then.
  """
  @spec ask(map(), map()) :: :allow | {:ask, Ontic.Holds.Hold.t() | nil} | {:deny, String.t()}
  def ask(call, context) do
    case request_row(context[:session_id]) do
      :closed ->
        {:deny, unheld(:not_live)}

      nil ->
        {:ask, nil}

      row ->
        row = standing(row, call, context)
        normalized = Normalize.call(raw(call, context), row)
        verdict = classify(normalized, row)
        key = Call.session_key(normalized)
        pointer = pointed(mute(row, context), normalized)

        cond do
          pointer ->
            Rows.checked!(row.session_id, normalized.tool_use_id, :deny)
            {:deny, pointer}

          verdict == :allow and
              (Rows.session_allowed?(row.session_id, key) or Reads.plain?(normalized, row)) ->
            Rows.checked!(row.session_id, normalized.tool_use_id, :allow)
            :allow

          true ->
            open_ask(row, normalized, call[:request_id], key, verdict)
        end
    end
  end

  # A cd in an earlier call moves the shell, so the folder the session started in does not
  # stand for one that `context` does not name.
  defp standing(row, %{tool: tool}, context) when tool in ~w(Bash Monitor PowerShell),
    do: Map.put(row, :cwd, Normalize.resolve(context[:cwd], "/", row[:env] || %{}))

  defp standing(row, _call, _context), do: row

  defp open_ask(row, call, request_id, key, verdict) do
    offers =
      if verdict == :allow, do: ~w(deny allow_once allow_session), else: ~w(allow_once deny)

    class = with {:hold, class} <- verdict, do: class, else: (_ -> nil)

    case Holds.open_ask(row, call, request_id, offers, key, class) do
      {:ok, hold} ->
        {:ask, hold}

      {:error, reason} ->
        Rows.checked!(row.session_id, call.tool_use_id, :deny)
        {:deny, unheld(reason)}
    end
  end

  @doc """
  An agent's question to the owner (Claude's AskUserQuestion, Codex's
  requestUserInput), in every permission mode. No session allowance, gate
  verdict or Run free answers it: it opens one question hold
  (`Ontic.Holds.open_question/3`) and answers `{:ask, hold}`. A detached
  harness gets `{:ask, nil}`. A session whose gate closed gets a denial.
  A hold that cannot open answers `{:deny, reason}`, as `ask/2` does.
  """
  @spec question(map(), map()) :: {:ask, Ontic.Holds.Hold.t() | nil} | {:deny, String.t()}
  def question(call, context) do
    case request_row(context[:session_id]) do
      :closed ->
        {:deny, unheld(:not_live)}

      nil ->
        {:ask, nil}

      row ->
        case Holds.open_question(row, call, call[:request_id]) do
          {:ok, hold} -> {:ask, hold}
          {:error, reason} -> {:deny, unheld(reason)}
        end
    end
  end

  defp raw(call, context) do
    %{
      tool: call[:tool],
      input: call[:input] || %{},
      tool_use_id: call[:tool_use_id],
      mcp_server: call[:mcp_server],
      cwd: context[:cwd]
    }
  end

  @doc """
  Whether a started tool needs a gate check to have run free: every MCP
  tool that is not Ontic's, since the gate keeps the mount boundary and the
  outbox for them. Run free has no shell floor, so
  shell, patch, write, edit and read tools do not.
  """
  @spec gated?(String.t()) :: boolean()
  # No tool of Ontic's has two underscores in its name, so one that does belongs to a
  # server called "ontic__...".
  def gated?("mcp__ontic__" <> tool), do: String.contains?(tool, "__")
  def gated?("mcp__" <> _), do: true
  def gated?(_tool), do: false
end
