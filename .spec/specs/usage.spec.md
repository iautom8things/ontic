# Usage in quarters of an hour

What the sessions of this machine used, kept so that a page can add up a day or a year without reading every turn, and what those tokens cost at public list prices. This spec covers the table and the prices. The workbench's About and Usage in Logs read them.

Every number comes from a turn. A program that says what its tokens cost is taken at its word. For the others Ontic knows the list prices, and where it does not know one exactly it says so and shows none.

```spec-meta
id: ontic.usage
kind: module
status: draft
summary: "Ontic.Usage.Entries adds each turn to usage_entries as it ends, in the quarter of an hour it ended in, by model, tier and prompt length. Ontic.Usage.Filler counts the turns from before the table once. Ontic.Usage.Prices gives the list price of tokens from priv/pricing.json, or none."
surface:
  - lib/ontic/usage/entries.ex
  - lib/ontic/usage/entry.ex
  - lib/ontic/usage/filler.ex
  - lib/ontic/usage/for_link.ex
  - lib/ontic/usage/linked.ex
  - lib/ontic/usage/linked_machine.ex
  - lib/ontic/usage/linked_session.ex
  - lib/ontic/usage/linked_work.ex
  - lib/ontic/usage/prices.ex
  - lib/ontic/usage/work_links.ex
  - lib/ontic/usage/breakdown.ex
  - lib/ontic/usage/specs.ex
  - lib/ontic/usage/pulls.ex
  - lib/ontic_web/pull_prices.ex
  - lib/ontic/usage/spend.ex
  - lib/ontic/usage/report.ex
  - priv/pricing.json
decisions:
  - ontic.decision.test_tiers
```

```spec-requirements
- id: ontic.usage.entries
  priority: must
  statement: "A turn counts when it ends: in one transaction its row gets its usage and the mark `usage_counted`, and `usage_entries` gets its numbers, so a turn counts once or not at all. A row is one session, quarter of an hour (UTC), account, model, tier and prompt length, and its id is a digest of those. A turn that names its parts counts by them, and one turn in all. Tokens whose dollars the program reported never share a row with tokens that have none. `thinking` is a part of `output`, and `cache_write_5m` and `cache_write_1h` are parts of `cache_write`. The table can be made again from the turns, so no trigger of the ledger is on it."
- id: ontic.usage.parts
  priority: must
  statement: "A turn's `parts` tell its use apart by model, tier and prompt length, subagents included, and add up to the turn. Claude gives the counts and the cost of each model with its subagents in the turn's result. Grok gives each model's counts and cost. Codex gives each request's length, its own tier and its subagents' tokens: a subagent's part names the model its spawn said and no tier, since Codex says none. Where a program does not say a part's model, tier or length, the part does not either."
- id: ontic.usage.filled_once
  priority: must
  statement: "Turns that ended before the table was there are counted once by `Ontic.Usage.Filler`, in small steps that begin half a minute after the start. A step marks its turns and writes their rows in one transaction, so a restart, a second step and a turn that ends meanwhile count nothing twice, and the next start goes on with what is left. Their rows say `filled`, name no account, and name a model only where one alone answered or the program gave the price. They keep the faults their turns were counted with. `Entries.unfill!/0` takes them out, to be filled again."
- id: ontic.usage.prices
  priority: must
  statement: "priv/pricing.json holds dollars for a million tokens from each maker's own page, with the page and the day it was read. A price goes by model, tier, prompt length, kind of token and, where a maker announced a change, the day. The effort or release day behind a model's name changes nothing. A model, tier, length or kind of token the file does not have makes the whole price unknown. No price is taken from a model like it. What a program itself reports comes first."
- id: ontic.usage.work_links
  priority: must
  statement: "`usage_work_links` keeps when a session opened or touched a pull request and when that one merged or closed, so that use counts for the pull request it was for. A touch is a `gh pr` command that changes or checks out the one it names, or a push of its branch, and is kept only when the session worked on another one before. `Ontic.Usage.WorkLinks.spans/1` is the rule for time: what is used counts for the pull request that is open at that moment, the one touched last when there are several, and with none open for the next one the session opens. What fits none has none, and no use counts twice. One that was closed twice ended the second time. The session's turn never waits for it. What the watches know of ends, titles and the workers' pull requests is kept after the start and before old watches go."
- id: ontic.usage.linked
  priority: must
  statement: "What linked machines used stands beside the own use, so that a sum reads one place and still has a machine that is away or gone. `Ontic.Usage.Linked.run/1` takes it over GET /peer/v1/operator/usage/entries whenever `Ontic.Fleet.Copies.Runner` runs: as a link opens, each hour, and after turns on a temporary machine, also from a machine that only connects to this one. A machine gives only what it counted itself (`Ontic.Usage.ForLink`): its entries changed since a mark, 500 to a page, with the project, ticket, kind and parent of their sessions (`usage_sessions`) and the pull request events of those (`usage_linked_work`). No title of a thread, no path and no text is in it. Each run reads again the ten minutes before the mark. A row keeps its id and gets the other install's own id as `machine`, never its name, so a row that comes twice, or from a machine that was renamed or linked anew, is one. It never takes the place of an own row or of a third machine's. A thread that moves starts a new session, so each machine counts what ran there. A link for one domain gives a session only when its project and its login are both of it, and the machine that asks keeps nothing else. When either entry of a link loses a domain, the rows of that domain from that machine go, with those of no one domain. A link that ends, a machine that is away and one that is gone delete nothing. `usage_machines` keeps each machine's name, its domains and the marks, and a new domain reads from the start."
- id: ontic.usage.pulls
  priority: must
  statement: "`Ontic.Usage.Pulls.prices/2` says what the work on a pull request used at API prices, in all and up to its opening. Of each session that `usage_work_links` has for it the whole conversation counts, with its helpers, in the time that `ontic.usage.work_links` gives the pull request. A conversation that leads a project counts for that project alone, also while it reviews or merges one. An entry counts where its quarter of an hour begins. Tokens with no known price and helpers on other machines are not in it, and are said beside it. `OnticWeb.PullPrices` adds what the machines that watch the pull request know, each asked once for all of them, 50 to a request, with `GET /peer/v1/operator/pull_usage`. A link that serves one domain hears of the work in that domain alone. What every other machine did, and that of one that is away, retired or on an older Ontic, counts from the copy here (ontic.usage.linked), which does not tell what was used up to the opening. No machine counts twice."
- id: ontic.usage.breakdown
  priority: must
  statement: "`Ontic.Usage.Breakdown.read/3` adds up what all sessions used in a time, those of linked machines too (ontic.usage.linked), into rows that each name one day of UTC, whether it is for work alone, and one project, ticket, pull request, model, program, login and machine. An entry is in one row, so every table over the rows (`by/2`) adds up to the same, and each has its share of the price. Tokens with no known price are counted apart and are in no share. A helper counts for the ticket and the pull request of the conversation it works for. A worker that started on a prompt counts for the ticket of its starter, when there is one. A conversation that leads a project counts for that project alone. A pull request gets what was used in its time (ontic.usage.work_links). Of a linked machine nobody says who leads, so a chat there counts for a pull request only if it opened it. A project goes by its repository on every machine, and by its slug without one. What Ontic does by itself, as reading old conversations and trials of models, is Ontic's own. A login goes by its account, and an old row that names none by the one account its profile had since."
- id: ontic.usage.specs
  priority: must
  statement: "`Ontic.Usage.Specs` tells the use of a project that keeps specs apart by them. A project keeps specs when its checkout here has `.spec/specs/*.spec.md` on its main branch, as last fetched. Each names the files it covers as `surface`, a folder too, and covers itself. A merged pull request counts for the specs of the files it changed: each file that a spec covers has an equal part, split evenly between the specs that cover it. So the parts add up to the pull request and no dollar counts twice. What is in no pull request, in an open one or in one whose files no spec covers has no spec. Git says which files a pull request changed, by the number that its squashed or merge commit has, so Ontic keeps nothing for it and asks GitHub nothing."
- id: ontic.usage.spend
  priority: must
  statement: "`Ontic.Usage.Spend.conversation/3` says what a conversation used at API prices, with every helper it asked and every worker it started, also through one of them (`Ontic.Threads.Lineage.family/2`), on this machine. How many helpers and workers they started on other machines are not in the sum is said beside it, never left out silently. Tokens with no known price are counted apart and never stand behind a price. Before the first turn with a price it says nothing. A conversation that began more than 30 days ago shows this month alone, and says so. What the domain focus hides and what a link may not know is not in the sum. About in the workbench ends with it: whole dollars from $10, cents below. It changes only as a turn ends, and a tap opens Usage in Logs. A linked machine sends its own sum, and an older Ontic sends none."
- id: ontic.usage.report
  priority: must
  statement: "`Ontic.Usage.Report.read/3` tells apart what a conversation used in a period, by who used it, session and model. Its members are the conversation and each helper and worker it started, and its lines carry the tokens and the price. Every figure adds up lines, so the parts are the whole. Tokens with no known price are in a line of their own. A period starts with a quarter of an hour, and a month and a year start in UTC, as a month that was paid does. With turns in it that were counted afterwards, it says from when the numbers are exact. Another machine's report joins it, and a helper or worker whose machine gave no answer stays in it as not known, never silently left out."
```

```spec-verification
- kind: tagged_tests
  covers:
    - ontic.usage.entries
    - ontic.usage.parts
    - ontic.usage.filled_once
    - ontic.usage.prices
    - ontic.usage.work_links
    - ontic.usage.linked
    - ontic.usage.breakdown
    - ontic.usage.specs
    - ontic.usage.pulls
    - ontic.usage.spend
    - ontic.usage.report
```
