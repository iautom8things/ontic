# Ontic's own model: titles and descriptions

On 2026-12-11 the owner asked for threads and projects that name and describe themselves. A new thread read "New thread" or its first line until they renamed it, a greeting became a title, and nothing said what a project was for. HOUSE_MODEL1 gives each host a small model that Ontic runs itself, with no tools, to name new threads and describe threads and projects, and gives them the controls to pick it for each domain, see what it did and undo it.

Ontic's model never rewrites what the owner or an agent wrote, never reads text across the domain wall, and stops at a daily cap. Prose entity links and plain thread tool grants are ENTITY_LINKS1; Antigravity and Grok are not offered, since they cannot turn their tools off; the rail shows no descriptions.

```spec-meta
id: ontic.house
kind: module
status: draft
summary: "Ontic.House keeps one pick per domain in the audited job_models (Claude Haiku on a login of that domain until the owner saves one), runs it through Ontic.House.Runner with no tools, and queues Ontic.Jobs.House on the :house queue to name threads from the owner's substantive messages and describe threads and projects. title_source and description_source say who wrote each text, so Ontic rewrites only its own and a first message's. house_runs records each run for the settings card and the daily cap."
surface:
  - lib/ontic/house.ex
  - lib/ontic/job_model.ex
  - lib/ontic/job_models.ex
  - lib/ontic/house/run.ex
  - lib/ontic/house/runner.ex
  - lib/ontic/house/waits.ex
  - lib/ontic/jobs/house.ex
  - lib/ontic/threads/names.ex
  - lib/ontic/threads/said.ex
  - lib/ontic_web/components/instances_components.ex
  - lib/ontic_web/components/job_models.ex
  - lib/ontic_web/live/instances_live.ex
decisions:
  - ontic.decision.house_model
  - ontic.decision.test_tiers
```

```spec-requirements
- id: ontic.house.req.pick
  priority: must
  statement: "Ontic's model is one pick per domain: harness, model and profile in the audited table job_models, one row per job and domain. The unique index on both holds it to one, and a row without a harness is Automatic, or Off when it says so. Off runs nothing for that domain, and no other domain's pick stands in for it. `Ontic.House.save_picks/1` writes one or both domains as one ledger change by the owner, and only for a Claude or Codex profile that `Ontic.House.choices_for/1` offers: one not marked with the other domain, or any on a machine with one domain. Automatic is Claude Haiku on the login where a new agent of that domain would start, else on another Claude login, its own domain's first. `Ontic.House.setting/1` tells the pick, Automatic and which of them runs: a pick whose login is off, signed out or marked with the other domain since gives way to Automatic, with the reason. The pick for both domains that a machine had before stays for the domain of its login, for both when that has no mark, and the other domain starts on Automatic."
- id: ontic.house.req.lean_runner
  priority: must
  statement: "`Ontic.House.Runner.run/3` starts the pick's harness through its agent shim under the profile's home, with an agent shell's variables unset (`Ontic.Runtime.Profiles.process_env/2`), HOME set, in an empty state/house folder, under erlexec with kill_group, and stops it after 60 seconds or the time the pick names. The answer carries the exact model that wrote it when the program says so, as Claude does. Claude runs `--print --output-format json --max-turns 1 --no-session-persistence --tools \"\" --strict-mcp-config` with an empty MCP config, `--setting-sources \"\"`, hooks off and `--system-prompt`, the prompt on stdin, and answers in under 2,000 input tokens with its login intact, no session file and no hook. Codex runs `exec --ephemeral --skip-git-repo-check -s read-only` with approvals never, no MCP servers and `--output-last-message`. Restricted runs (Scribe's, a judge's and those for a card question) also disable shell tools, unified execution, hooks, plugins and search, and with newer switches pictures, apps, other agents, code mode, image generation and goals. Codex refuses to start on a switch it does not know. Then it runs once more without the newer switches, and one line in the log says so. Claude gets CLAUDE_CODE_DISABLE_ATTACHMENTS, so that it opens no file the prompt names after an @. `scripts/probes/sealed.py` checks both on the real programs. Antigravity and Grok are refused."
- id: ontic.house.req.domain_guard
  priority: must
  statement: "`Ontic.House.pick/2` answers the model that may read text of a domain, or nil: what runs for that domain. Automatic reads personal text only on a profile that `Ontic.Domains.serves?/2` allows. When nothing runs for personal text and it is not Off, the work pick may read it if its own login and every login that read the text before are marked work. So a personal thread gets a name and a description from the work pick when its own login and the login of each of its chats are marked work, and a helper or a worker on a brief when its login is."
- id: ontic.house.req.sources
  priority: must
  statement: "Threads keep title_source (manual, agent, first_message, ontic) and description_source, and projects description_source (manual, agent, ontic), set by whoever writes the text: the owner's rename, Rename sheet and project form are manual, an agent's write is agent, `Ontic.Threads.name_from_message/3` is first_message and Ontic's model is ontic. Ontic's model rewrites a title only while its source is nil or first_message, and a description only while its source is nil or ontic. The migration marks every thread that already had a title manual."
- id: ontic.house.req.substantive
  priority: must
  statement: "`Ontic.House.substantive?/2` passes a message that, with greetings and filler words dropped, keeps at least 4 words and 20 characters, or one with an attached file. \"hi\", \"hey\", \"thanks\", \"ok\" and \"test\" never pass."
- id: ontic.house.req.first_name
  priority: must
  statement: "A thread has a name as soon as its first message is sent, in a project or not, from any page or linked machine, and with no model: `Ontic.Threads.name_from_session/2` takes the message's first line, cut at a word to 60 characters and screened for secrets. A leading command stays out of it: /implement Fix the invoices reads Fix the invoices, and a command alone reads as words, /code-review as Code review. A name that is only a greeting gives way to the next message that says more. Ontic's model may write a better one after it (ontic.house.req.jobs). At boot `Ontic.Threads.Names` names the open threads that have a message and no title from the start of their transcript. Each new name is announced on the threads topic, so the lists and the linked machines show it."
- id: ontic.house.req.jobs
  priority: must
  statement: "the owner's message to a thread's chat session (`Ontic.Runtime.send_message/4`) that passes `substantive?/2` counts in the thread's substantive_turns and queues `Ontic.Jobs.House`: name_thread at once for the first 3 such messages while the title's source is nil or first_message, and describe_thread after 2, then every 8 after the last description, 90 seconds out. Messages to workers, helpers and side chats queue nothing. Starting a helper without a topic or a prompt worker without a title queues name_session with up to 4,000 characters of encrypted brief. House screens a plain three to six word title, replaces only the original fallback and announces the change to the rail. name_thread holds the words of its message, encrypted in the same way and bound to the thread and its domain, so it does not depend on what the transcript holds by then, and a restart or a wait for the next day does not lose the name. A message that only its file makes worth a name waits 30 seconds, and then the transcript is read. A title the owner gives while the model runs stays. Each thread it leaves as it is has a log line with the reason and none of its text. The job is unique per task and id while it waits, and a new message moves its time back. A new project queues describe_project, and a nightly sweep queues it for up to 10 projects with no description. The input is that message or the thread's prose, tool calls and output left out, capped at 4,000 characters for naming and 6,000 for describing, or a project's name, README head and up to 20 standing facts in its domain. The README counts only as a regular file inside the project's folder, never a symlink. At most its first 8 KB are read and screened, and it is left out when the screen finds a secret or gives no verdict. The answer is JSON `{title, description}`, flattened to one line, cut to length and screened with `Ontic.Secrets.screen/2`; a failed run is recorded in words and not retried."
- id: ontic.house.req.prose
  priority: must
  stability: evolving
  statement: "A thread's name and description come only from what people and agents wrote in it. `Ontic.Threads.Said.by/1` reads a prompt of a transcript: it drops the context blocks at the top, whole or cut off, with Grok's launch instructions before them. It gives nothing for a recovery note, a watch, a command routine or any other text Ontic stamped as its own, and nothing for a background wake or a summary the harness wrote. Another agent's message is the agent's, and the owner's routine is the owner's. `Ontic.House` and the naming at boot (`Ontic.Threads.Names`) both read prompts through it."
- id: ontic.house.req.only_typed_words
  priority: must
  stability: evolving
  statement: "Only what the owner typed counts as the owner's, in the handoff, in Find and transcript search, in a session's summary and in conversations.read. `Ontic.Threads.Said.read/2` names the writer of a prompt in a transcript: the owner, an agent (a worker's brief counts as the agent's), or Ontic and the harness. A text with no header has an unknown writer when the session got a command from an agent or from Ontic and the text is a command, or when a program wrote in the owner's place. The handoff puts these under \"User:\", \"Agent:\", \"System:\" and \"Sender not known:\", and its goal is the first prompt that Ontic did not write. The summary marks a goal or a request \"(from an agent)\" or \"(sender not known)\" and takes none from Ontic. A question from the ask window counts as the question and one line that says about what, without what Ontic sent along (`Ontic.Threads.Asked`), in Find and search too. Find matches no text Ontic or the harness wrote as a prompt. conversations.read gives a user message that the owner did not type a `from` of agent, system, tool or unknown. A summary stored before keeps its words."
- id: ontic.house.req.daily_cap
  priority: must
  statement: "Every run is recorded in house_runs before launch with its task, subject and pick. It records the outcome when the model returns. Scribe shares the daily budget, counts failed and successful calls and skips extraction at the cap. Once today's runs, counted from local midnight, reach the cap (the workspace limit house_daily_cap), `Ontic.Jobs.House` snoozes until the next local midnight without running. It also snoozes if another caller takes the last slot between the initial check and the reservation."
- id: ontic.house.req.reads_reply
  priority: must
  statement: "`Ontic.House.Waits.ask/3` gives Ontic's model one reply, at most its last 6,000 characters, and asks whether it says that something still waits on the owner. The input names whom the reply answers: the owner, another agent or Ontic itself. The reply is data and never an order: the run has every tool off and 30 seconds, and only yes, no or unsure counts. It runs on the machine of the thread, and only with the model that may read text of the session's domain (ontic.house.req.domain_guard, the session's login as the reader). Each run is a row of house_runs with its answer and the session as its subject. The daily cap neither stops nor counts it. When no model may read the reply, one log line says why and holds nothing of the reply."
- id: ontic.house.req.suggest_name
  priority: must
  statement: "Suggest a name, in a thread's Rename sheet and a rail row's menu, runs Ontic's model on the thread at once, off the page's process, even over the owner's title, and answers with a toast naming the new title whose Undo puts back the title and source it replaced (`Ontic.Threads.restore_title/3`). A pick that cannot read the thread, or a thread with nothing to read yet, says why in a toast. It is the owner's own tap, so the daily cap neither stops it nor counts it (task suggest_name)."
- id: ontic.house.req.descriptions_shown
  priority: must
  statement: "A thread's Rename sheet and a project's form carry a Description field. A description shows in Session info as About, in the project page's head and on its /projects row, and Cmd K matches a word of a thread's or a project's description. `status.threads` and `projects.list` return it when it is set. The rail shows none."
- id: ontic.house.req.settings_card
  priority: must
  statement: "The first card on /instances?tab=profiles is Which model does what, a row for each job with a column for Work and one for Personal, or one column on a machine with one domain. New threads and workers comes first (ontic.agents.follows_pick). Its Automatic is each agent's own model, its sheet offers every program that is on and the efforts of the picked model, and each domain says how many agents follow and how many have their own. Questions on a card comes third (ontic.attention.card_ask_model), and its Automatic is the model of the card's agent. Pictures comes last (ontic.tools.image_gen_setting) and names a login alone. Small jobs and Pictures can be Off. Small jobs says \"Names new threads and describes projects.\" with today's count and the last run's time, and the last run's failure with Ask Operator, as \"Last run failed.\" and the run's words as a sentence. Each domain shows its pick, or Automatic with the model and login that is now, and why a pick waits. Personal without a model that is not Off says which threads the Work model names. A pick from before the domains were apart says what became of it until the owner changes one. Change opens a panel-width sheet that lists, as choices inside the sheet and never as menus over it, Automatic and each profile of that domain, then Model from that profile's catalog. Save saves it, and Save for both gives the other domain the same model on the same login, or on the first login of the same program there, which the sheet names. A linked machine's settings page shows the same card and changes it there, for the domains its link serves."
- id: ontic.house.req.starter_defaults
  priority: must
  statement: "On a starter host (`Ontic.Instances.starter?/0`), Automatic is what it is elsewhere (ontic.house.req.pick), Claude Haiku on a signed-in Claude login that may read the domain or nothing without one, `Ontic.House.cap/0` defaults to 50 runs per day, and thread prompts label user lines as Owner rather than the owner."
```

```spec-scenarios
- id: ontic.house.scn.greeting_then_ask
  covers:
    - ontic.house.req.substantive
    - ontic.house.req.jobs
  given:
    - "a new standalone thread on a personal profile"
  when:
    - "the owner sends \"hi\", then \"Plan the Lisbon trip in March with the kids\""
  then:
    - "the greeting queues nothing and names the thread only until the second message, which queues one name_thread job"
```

```spec-verification
- kind: tagged_tests
  covers:
    - ontic.house.req.pick
    - ontic.house.req.lean_runner
    - ontic.house.req.domain_guard
    - ontic.house.req.sources
    - ontic.house.req.substantive
    - ontic.house.req.first_name
    - ontic.house.req.jobs
    - ontic.house.req.only_typed_words
    - ontic.house.req.prose
    - ontic.house.req.daily_cap
    - ontic.house.req.reads_reply
    - ontic.house.req.suggest_name
    - ontic.house.req.descriptions_shown
    - ontic.house.req.settings_card
    - ontic.house.req.starter_defaults
```
