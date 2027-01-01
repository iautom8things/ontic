---
id: ontic.decision.terminals_need_no_setup
status: accepted
date: 2027-01-01
affects:
  - ontic.terminals
  - ontic.platform
  - ontic.tools
---

# Terminals work without any setup

## Context

Terminals came with two switches, both off: one for the machine, and one on each link for the owner on the other machine. To use a terminal of a linked machine the owner had to visit the settings of both machines first. They expected it to work.

The switch on the link was off because a terminal is a shell. But a machine that may start work here can start an agent here, and an agent has a shell. One that manages this machine can run commands here. For both, the switch kept nothing out.

## Decision

- **Every machine has terminals.** That counts for one that was set up before they came, too.
- **A link has them where the other machine can run work here already.** It may call here, and it may start work here or manages this machine. One that only reads or writes messages has none.
- **The owner's word wins.** Both switches stay. An off stays off, whatever else changes on the link, and a yes opens terminals to a link that would not have them.
- **No word is stored until there is one.** The entry of a link says something of terminals only once the owner ticked or unticked the box. So a link that loses the right to start work loses its terminals with it.

- **An agent sets them when the owner asks.** The lead of a project, the chief of staff and the Operator have a tool for these two switches. It asks for no approval, since the owner just asked. It gives a link no right that the link does not have: terminals for one that may not start work are for the owner to tick.

## Consequences

- A link for one domain has terminals too when it may start work here. It reaches only the threads of its domain, but the shell in one reaches every file of the account, as an agent's shell does. The box on the link says so.
- The first builds with terminals stored `may_terminal_here` false whenever the sheet of a link was saved. So a false alone counts as nothing said, also where the owner meant it in those few hours. An off of the owner now has `terminals_off` true beside the false. An older build reads the false and passes over the mark.
