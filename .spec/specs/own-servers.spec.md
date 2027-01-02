# A program's own MCP servers

The owner asked on 2026-12-28 for the MCP servers a program has set up itself, as a setting in Ontic that they can switch on any session, agent or worker. Until then Ontic kept every such server out.

A program that starts its own servers can send mail or change records with the owner's logins. So the switch is off at first, and each call that does more than read asks the owner first.

The owner ruled on 2026-12-28 how often: "Once per thread. Note: once per thread unless runs free is set, then never." That holds for the servers of their own config. The connectors of an account reach mail, chat and calendars, so they ask each time.

What it cannot do: an agent with a shell can use a login straight from the program's files, a server says itself which of its tools only read, and a hook that an agent writes while its session runs is not looked for. An agent that controls the screen can click what the owner can, Allow and Approve included. A local server can reach the same service as a connector, and Ontic goes by where it was set up, not by what it reaches.

What the hook checks for Antigravity guarantee: they guard against mistakes, not against an agent that means to get around them. An agent with a shell on the same account can start the same programs without Antigravity. So the gate on shell commands is the real boundary. In Ask me, deleting the hook is itself a shell command that asks.

```spec-meta
id: ontic.runtime.own_servers
kind: module
status: draft
summary: "Ontic.OwnServers keeps the owner's picks in own_server_picks: the setting, and one for each agent, thread, worker or helper. Ontic.OwnServers.Claude, Ontic.OwnServers.Codex and Ontic.OwnServers.Antigravity say what a session leaves out. The gate runs a tool its server marks as reading. It holds every other call, but for a local server in Run free or one the owner allowed in the thread. Ontic.OwnServers.Allowances keeps what they allowed in own_server_allowances. OnticWeb.OwnServersSwitch is the switch."
surface:
  - lib/ontic/own_servers.ex
  - lib/ontic/own_servers/pick.ex
  - lib/ontic/own_servers/allowance.ex
  - lib/ontic/own_servers/allowances.ex
  - lib/ontic/own_servers/digest.ex
  - lib/ontic/own_servers/settings_file.ex
  - lib/ontic/own_servers/toml.ex
  - lib/ontic/own_servers/claude.ex
  - lib/ontic/own_servers/codex.ex
  - lib/ontic/own_servers/antigravity.ex
  - lib/ontic/harness/claude.ex
  - lib/ontic/harness/codex.ex
  - lib/ontic/harness/acp.ex
  - lib/ontic/harness/antigravity.ex
  - lib/ontic/harness/antigravity/hook.ex
  - lib/ontic/runtime/hook_plan.ex
  - lib/ontic/runtime/gate.ex
  - lib/ontic/runtime/session.ex
  - lib/ontic/runtime/session/core.ex
  - lib/ontic/runtime/gate/normalize.ex
  - lib/ontic/runtime/gate/rows.ex
  - lib/ontic_web/components/own_servers_switch.ex
decisions:
  - ontic.decision.test_tiers
```

```spec-requirements
- id: ontic.runtime.own_servers.nearest_wins
  priority: must
  statement: "A program's own servers are what loads when the owner starts it by hand on the same login. The setting is off until the owner turns it on. A thread, an agent, a worker and a helper each have a pick: on, off or none. The nearest pick wins: a thread's, then its agent's, then the setting. A worker's or a helper's comes before its template's. None takes what its starter has. An eval, an extractor and a side chat never load them."
- id: ontic.runtime.own_servers.off_is_today
  priority: must
  statement: "With the switch off, Claude, Codex and Antigravity get the same start command, the same hooks and the same answers as before there was a switch, save a name another server took (ontic.runtime.own_servers.antigravity_names). A server the agent does not mount is reported and its tools are denied."
- id: ontic.runtime.own_servers.owner_only
  priority: must
  statement: "Only the owner picks, on this machine or a linked one. `Ontic.OwnServers.set/3` refuses every other actor, and no tool reaches it."
- id: ontic.runtime.own_servers.switch_live
  priority: must
  statement: "A pick that changes a live session says so in its thread. The program ends after the running turn and its background work, and the next message starts it again with the conversation kept. A chat starts again at once for messages that wait. A worker or a helper reads them first and then ends as an idle one does. A pick taken back before that changes nothing."
- id: ontic.runtime.own_servers.asks
  priority: must
  statement: "In every permission mode, a call to an own server runs when that server marks the tool as reading and not as destructive. Every other call, but for the two cases of `run_free` and `thread_allow`, is refused at once and held for the owner, also one with no mark, with marks that contradict each other, or from a server that has not reported yet or lost its connection. Every turn asks for the marks again. Allow once counts once, for the same server, tool and input. It is also used up when that call runs without a question, in Run free or by Allow in this thread. An Allow once for a local server that no call used ends when the owner presses Ask again for that server or puts the session back on Ask me. Those of other tools stay. For Allow once, nothing outlasts the session: only the session that asked can use it, and the same call from a later one asks again. The hold shows the tool, the server and each argument: whom it goes to, the subject, the text, then every other. A gate that fails denies the call."
- id: ontic.runtime.own_servers.local
  priority: must
  statement: "An own server is local when the program itself says it comes from the owner's own config, never by its name or an agent's words. For Claude the source must be user, local or project, both with the call and in Claude's last report. For Codex the owner's own config file must define the server Codex listed, and no other layer that counts may say anything about it. For Antigravity the owner's own settings file must define it, or a plugin in the owner's own folder, and only one of them may have the name. A plugin's server is local when a command starts it and it has no URL. It is also local when it has no command and each URL it gives is http or https, names no user and has the host 127.0.0.1, localhost or ::1 and a port from 1 to 65535. Ontic parses the URL for that and never searches its text. A URL on the port where mcpd answers, by Ontic's own config, is not local under any of these hosts, since mcpd passes calls on to outside accounts. While that config has no address Ontic can read, no URL of a plugin is local. An entry of either file that spells a key Ontic reads, such as command or url, in another way is not local, since Antigravity takes a key in any case and the last one counts. Ontic compares them folded by Unicode, and only the keys of the entry itself: in env and headers any spelling is a name. The other servers of the file stay as they are. A plugin's server with any other URL, with a command and a URL, or with neither, is not local, nor is one the plugin calls slack, jira or mcpd-questions. Every other server counts as a connector: one of a claude.ai account, a Claude plugin or the machine's administrator, and one whose source is missing or unknown. So does one called slack, jira or mcpd-questions, whose writes go to the outbox as a mount."
- id: ontic.runtime.own_servers.run_free
  priority: must
  statement: "In a thread, worker or helper that runs free, a local server's tools run without a question. A connector's still ask before each call that does more than read. So does a local server that changed since the session opened, or whose settings Ontic cannot read, until it is as it was or a new session opens. The other servers of the same file still run without a question. Ontic looks before each turn, each time the program reports its servers, when a timer or a background command wakes Antigravity within a turn, and when the owner picks Run free. With the switch off it looks at no file. Picking Run free also settles the calls of local servers that wait for the owner in that session, by the same rule of the gate. The receipt says that Run free let the call run, and the agent is told to go on. The calls of every other server stay with the owner. Back on Ask me, a local server that only ran under Run free asks again: having run free allows nothing. A server the owner allowed with Allow in this thread stays allowed through Run free and back, and Session info keeps listing it with Ask again."
- id: ontic.runtime.own_servers.thread_allow
  priority: must
  statement: "On Ask me, the hold of a local server's call offers Allow in this thread beside Allow once and Deny. That lets every tool of that one server run without a question until the owner takes it back in Session info, also after the session ended or Ontic started again. It belongs to one thread, agent's own chat, worker or helper. A new thread, a conversation that goes on in another one, a copy on a linked machine and another agent of the project start without it. Only the owner gives it and takes it back, here or from a linked machine, and no tool of an agent reaches either. Session info lists the servers allowed, with a session live or not, and takes each back with Ask again. It leaves no one-time allowance behind. A session that has ended takes no new one. A connector's hold never offers it, and the gate never honors it for one, also when a server that was local became one."
- id: ontic.runtime.own_servers.same_setup
  priority: must
  statement: "Allow in this thread holds while the server is set up as it was then. Ontic keeps a digest of where the server is from, its command, all its arguments, the folder it starts in, its address, the command that gives its headers, the name of the variable with its bearer token, and the names of its environment variables and headers. The values of those variables and headers, and what that command answers, never go into the digest, the database, a log or a notice. A hold keeps the source and the digest of its server from the moment it opened, and Allow in this thread is refused once either is another. Ontic compares the digest when a session opens, each time its program reports its servers, before each turn and when the owner picks Run free. With another digest, or when Ontic cannot read how the server is set up, the call asks. A report's sources and digests reach the gate in one write, so no call meets a new source with a yes for the old one. A call asks too to one of a project's .mcp.json whose approval in Claude the owner took back. A server that changed while a session runs cannot be allowed in the thread until a new session opens, since the program may still run the old one. The hold of its call offers no Allow in this thread. Codex says how its servers are set up at the start alone, so Ontic compares the owner's config.toml with what it said then. A change to what the file sets of one server counts for that one, whether a table, a dotted key or an inline table sets it, and a blank line in a text over several lines is a change. Another profile, servers set within a profile or a project, and any change to a file Ontic cannot read as TOML count for each of them. Any other, such as the model, a comment or a trusted folder, counts for none. A server that Claude keeps for one folder is found for each worktree of its repository, a bare one too."
- id: ontic.runtime.own_servers.changed_notice
  priority: must
  statement: "When a local server's settings changed since the session opened, or Ontic cannot read them, the thread says once in one line, also when a report leaves the server out for a while, which servers ask again, why, and that it ends when the settings are as they were or with a new session. Claude 2.1.358 and Codex 0.179.0 keep the address a server had when the session started, also over later turns, until they are told to connect again, which Ontic never does. So the server that answers can still be the one the owner knew, and asking is the safe side."
- id: ontic.runtime.own_servers.settled_files
  priority: must
  statement: "Claude writes its .claude.json again and again, so Ontic can meet a file that is half written. When a look at a settings file of Claude's or at Codex's config.toml finds one it cannot read, Ontic looks again up to three times within a quarter of a second, and only a file that stays unreadable makes its servers ask. A file it can read costs no wait, and a change in it counts at once. A JSON file that gives a key twice in one object, also spelled with an escape, counts as unreadable without a second look, since Ontic and the program could each take another of the two."
- id: ontic.runtime.own_servers.allowance_ends
  priority: must
  statement: "Ask again deletes what the owner allowed. So does a pick that leaves the own servers off for a thread, an agent's own chat, a worker or a helper, for each of them that it turns off, also when the pick was the agent's or the setting. The yes is written in the transaction of the owner's decision, which reads the switch under the lock a pick takes. So with the switch off by then, also for a hold from before, Allow in this thread is refused and the hold waits. Archiving the thread or the agent and stopping the worker or the helper delete it too. Settling a thread keeps it."
- id: ontic.runtime.own_servers.evidence
  priority: must
  statement: "Every call to an own server stands in the thread's evidence with its tool and input, also one that ran without a question."
- id: ontic.runtime.own_servers.same_call
  priority: must
  statement: "An answer the gate recorded for a tool-use id stands only for the same server, tool and input. An agent can post to the gate itself, so an allow it got for another tool under that id lets nothing through."
- id: ontic.runtime.own_servers.exact_name
  priority: must
  statement: "The gate goes by the exact server name and source Claude sends with a call. A server is Ontic's or a mount only when it came from the config Ontic gave Claude. So neither a server called `ontic__mail` nor one called `ontic` passes for Ontic's, and Ontic's own wins when both are there."
- id: ontic.runtime.own_servers.claude_start
  priority: must
  statement: "With the switch on, Claude starts without `--strict-mcp-config`. What it must leave out goes into `--settings`. The first turn says in one line what was left out."
- id: ontic.runtime.own_servers.project_servers
  priority: must
  statement: "A server of a project's .mcp.json loads only when the owner approved it in Claude. An approval in a file the repository brings does not count, nor one outside a git repository. The folder counts by where it lies, with links resolved. In a git worktree, the main checkout's approval counts for the same definition. A .mcp.json Ontic cannot read keeps all own servers off."
- id: ontic.runtime.own_servers.claude_hooks
  priority: must
  statement: "A Claude hook of type mcp_tool calls a server without asking Ontic. When a settings file, a plugin, a skill or a subagent has one, or one of them cannot be read, or a project's hook before a tool could change an MCP call, the session starts with `disableAllHooks`. Its thread says why and names the file. The owner's own `~/.claude` is not a project's, also when the session runs on another profile. When the machine's managed settings have one, the own servers stay off. Otherwise the owner's hooks run as always."
- id: ontic.runtime.own_servers.codex_start
  priority: must
  statement: "With the switch on, Ontic asks Codex which servers it would load, for the folder untrusted and trusted. A server that only the trusted list has, or has with other settings, comes from the project and is off for the session, since Codex trusts a folder by itself. The folder's own trust stays as it was, so its AGENTS.md is read. ChatGPT apps stay off. A server the agent mounts stays its mount, and when the project adds or changes one or Ontic's own, the own servers stay off. The thread says in one line what was left out. When Codex does not answer, the own servers stay off and the thread says why. The first prompt waits for Ontic's server alone, so an own server that hangs ends no session."
- id: ontic.runtime.own_servers.codex_hook
  priority: must
  statement: "Codex runs a reading tool, and one its settings approve, without a request. So Ontic's hook before a tool sees every MCP call of a session with the switch on, also one from a script or a subagent, and blocks the call when it fails. No thread starts before Codex says that it trusts and runs this hook, and a project's settings cannot turn it off. A hook that calls an MCP tool itself, or that can change or answer an MCP call, is off for the session, and its thread says so. The owner's other hooks run as always. Where the machine's administrator set such a hook, the own servers stay off."
- id: ontic.runtime.own_servers.codex_names
  priority: must
  statement: "Codex sends the hook no exact server name, only the tool's name with every other character as an underscore. A server whose name in that form is another's, starts or ends with an underscore or has two in a row stays out. So the server of each call is certain, and a server called `ontic__mail` never passes for Ontic's."
- id: ontic.runtime.own_servers.antigravity_start
  priority: must
  statement: "Antigravity starts the owner's servers and the project's, with no switch for one, so the gate tells them apart by the exact name of each call. Which of the owner's are local, their settings and plugins say (ontic.runtime.own_servers.local). The others, one whose name two of them have, and one that no file tells of have no source and count as connectors. A server of the project's folder or of a plugin in it, up to its repository, is denied and the thread names it: Antigravity starts it in any folder, trusted or not, and keeps no approval for it. When a settings file cannot be read, the own servers stay off and the thread says why. One that gives a key twice in one object, also spelled another way, counts as such, since Ontic and Antigravity could each take another of the two. Antigravity takes the key `mcpServers` in any case, so Ontic folds case by Unicode: a server of the project's counts under each spelling, and a file of the owner's with another spelling than `mcpServers` counts as one that cannot be read. Antigravity passes on no mark for a tool that only reads, so every tool counts as one that does more."
- id: ontic.runtime.own_servers.antigravity_hook
  priority: must
  statement: "Antigravity runs a call when Ontic's hook before it is gone, and reads its hooks at the start of each turn. So before each prompt of a session with the switch on, Ontic checks that the hook's folder holds exactly what it wrote, with the same rights and no link, and that no hooks file of the owner, the project or their plugins names the hook. When one of these fails, the own servers are off for that turn and the rest of the session, the hook is written again under a new name, and the thread shows a warning. When it cannot be written, the turn is not sent, the thread says why, the message waits and the session ends. A change made while a turn runs has no effect on its next calls and is found before the next prompt. Antigravity also reads its hooks again when a timer or a background command that ended wakes the agent within a prompt. It tells of both just before, so Ontic looks then too, and a changed hook stops the turn. For a loop it tells nothing (ontic.runtime.own_servers.unasked). Ontic removes a link in the hook's place without following it."
- id: ontic.runtime.own_servers.unasked
  priority: must
  statement: "In an Antigravity session with the switch on, a call to a server that is neither Ontic's nor a mount, by the agent or a subagent, must have asked by the time it completed. Ontic judges it only then, since Antigravity tells of a call's start before it asks. A call the gate let through by itself has asked. For one that did not, Ontic writes its hook again, turns the own servers off for the rest of the session, stops the turn as its own act and says why in the thread. The conversation and the session go on. Only a program that still runs such a call in a later turn has its session ended, with the conversation kept. This finds a call after it ran."
- id: ontic.runtime.own_servers.antigravity_names
  priority: must
  statement: "With the switch on or off, no other server gets the rights of Ontic's own or of a mount through its name. Antigravity gives a name to the owner's server first, then to the project's, then to Ontic's. A name counts under each spelling of the key `mcpServers` that differs only in case, also when a file has several. So a session does not start while the owner's or the project's settings have a server called `ontic`, and it runs without a mount whose name they have, whose calls are then denied. Ontic looks before each prompt, since Antigravity reads the project's servers only then, and a turn that finds one is not sent. Where Antigravity gives only a tool's name, one that two known servers could have is denied, and one read out of it has no source."
- id: ontic.runtime.own_servers.words
  priority: must
  statement: "Each switch has one line for each mode and one for the risk, in sight. On Ask me reading runs without a question and a tool that sends or changes something asks first, and in Antigravity every tool asks. In Run free the servers of the owner's own settings do not ask and an account's connectors, or a plugin's server with a web address in Antigravity, still do. The risk is that what is read can carry instructions, and that an agent that controls the screen can click Allow and Approve too. Show details opens what each program does with its servers, and that Ontic cannot see what a shell command does. It names how many own servers a live session runs. For a program that cannot have them it gives the reason instead of a switch."
- id: ontic.runtime.own_servers.linked
  priority: must
  statement: "A linked machine shows the switch of a thread, worker or helper there and saves the owner's pick through the thread's acts. The same goes for the servers allowed in the thread. A machine that sends no switch gets none drawn. A link for one domain that shows a project the owner opened to it offers Allow once and Deny alone, and Allow in this thread from there gets 403."
```

```spec-verification
- kind: tagged_tests
  covers:
    - ontic.runtime.own_servers.nearest_wins
    - ontic.runtime.own_servers.off_is_today
    - ontic.runtime.own_servers.owner_only
    - ontic.runtime.own_servers.switch_live
    - ontic.runtime.own_servers.asks
    - ontic.runtime.own_servers.local
    - ontic.runtime.own_servers.run_free
    - ontic.runtime.own_servers.thread_allow
    - ontic.runtime.own_servers.same_setup
    - ontic.runtime.own_servers.changed_notice
    - ontic.runtime.own_servers.settled_files
    - ontic.runtime.own_servers.allowance_ends
    - ontic.runtime.own_servers.evidence
    - ontic.runtime.own_servers.same_call
    - ontic.runtime.own_servers.exact_name
    - ontic.runtime.own_servers.claude_start
    - ontic.runtime.own_servers.project_servers
    - ontic.runtime.own_servers.claude_hooks
    - ontic.runtime.own_servers.codex_start
    - ontic.runtime.own_servers.codex_hook
    - ontic.runtime.own_servers.codex_names
    - ontic.runtime.own_servers.antigravity_start
    - ontic.runtime.own_servers.antigravity_hook
    - ontic.runtime.own_servers.unasked
    - ontic.runtime.own_servers.antigravity_names
    - ontic.runtime.own_servers.words
    - ontic.runtime.own_servers.linked
```
