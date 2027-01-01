# Terminals

A thread can hold terminals that go on when Ontic restarts. A program beside Ontic, the backend, keeps the shell and its screen. Ontic keeps who may see it and what an agent may do there.

Only the contract and the table are built. No backend, page or tool uses them yet, so nothing starts.

```spec-meta
id: ontic.terminals
kind: module
status: draft
summary: "Ontic.Terminals.Backend is what Ontic needs from a program that keeps terminals, with no word about Unix in it. Ontic.Terminals.Terminal is the row of one terminal. test/support/fake_terminals.ex is a backend that runs no program."
surface:
  - lib/ontic/terminals/backend.ex
  - lib/ontic/terminals/terminal.ex
decisions:
  - ontic.decision.test_tiers
```

```spec-requirements
- id: ontic.terminals.contract
  priority: must
  statement: "A backend makes a terminal once for each idempotency key and answers a ref that survives JSON, so a row finds its terminal again after a restart. One sink follows a terminal at a time, and the end of the sink ends only the following. The sink gets the bytes in order, each change of the size with who owns it, and at the end one message, that the program exited or that the backend lost it. A seed covers every byte message that came before its answer and none after. A request for a size gives way to a native client that owns it, and a take does not. Nothing in the contract names a file descriptor, a signal or a termios flag."
- id: ontic.terminals.hidden_input
  priority: must
  statement: "What a backend cannot tell is :unknown. `Backend.hidden_input?/1` says that what is typed may be a secret when the program reads whole lines and shows none, and also when the backend cannot tell."
- id: ontic.terminals.rows
  priority: must
  statement: "A row in terminals names the thread, the project, the domain, the backend and its ref. Who opened the terminal alone decides what an agent may do there first: nothing in one the owner opened, read and propose in one that a command in the chat opened, and type only in one an agent opened. The table stays out of the history, and a terminal leaves with its thread."
```

```spec-verification
- kind: tagged_tests
  covers:
    - ontic.terminals.contract
    - ontic.terminals.hidden_input
    - ontic.terminals.rows
```
