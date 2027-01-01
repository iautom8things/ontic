# Terminals

A thread can hold terminals that go on when Ontic restarts. A program beside Ontic, the backend, keeps the shell and its screen. Ontic keeps who may see it and what an agent may do there.

There is no backend yet, and no page or tool opens a terminal. So nothing starts.

```spec-meta
id: ontic.terminals
kind: module
status: draft
summary: "Ontic.Terminals.Backend is what Ontic needs from a program that keeps terminals, with no word about Unix in it. Ontic.Terminals.Terminal is the row of one terminal, and Ontic.Terminals opens and closes them. Ontic.Terminals.Hub brings one terminal to all who watch it, and OnticWeb.TerminalSocket brings it to a page. test/support/fake_terminals.ex is a backend that runs no program."
surface:
  - lib/ontic/terminals/backend.ex
  - lib/ontic/terminals/terminal.ex
  - lib/ontic/terminals/supervisor.ex
  - lib/ontic/terminals/hub.ex
  - lib/ontic/terminals/query_filter.ex
  - lib/ontic/terminals/input_chunker.ex
  - lib/ontic/terminals.ex
  - lib/ontic_web/terminal_socket.ex
decisions:
  - ontic.decision.test_tiers
```

```spec-requirements
- id: ontic.terminals.contract
  priority: must
  statement: "A backend makes a terminal once for each idempotency key and answers a ref that survives JSON, so a row finds its terminal again after a restart. One sink follows a terminal at a time, and the end of the sink ends only the following. The sink gets the bytes in order, each change of the size with who owns it, and at the end one message, that the program exited or that the backend lost it. The answer to a seed is a message in the same order: it covers every byte message before it and none after. A request for a size gives way to a native client that owns it, and a take does not. Nothing in the contract names a file descriptor, a signal or a termios flag."
- id: ontic.terminals.hidden_input
  priority: must
  statement: "What a backend cannot tell is :unknown. `Backend.hidden_input?/1` says that what is typed may be a secret when the program reads whole lines and shows none, and also when the backend cannot tell."
- id: ontic.terminals.rows
  priority: must
  statement: "A row in terminals names the thread, the project, the domain, the backend and its ref. Who opened the terminal alone decides what an agent may do there first: nothing in one the owner opened, read and propose in one that a command in the chat opened, and type only in one an agent opened. The table stays out of the history, and a terminal leaves with its thread. A program that ended closes its row with its exit code. When the backend says that the terminal is gone, as after an end that nobody watched, the row closes without a code. One whose backend is away keeps its row, since it may still run."
- id: ontic.terminals.hub
  priority: must
  statement: "One Hub follows a terminal for all who watch it. It starts with the first viewer, and nothing starts as Ontic boots. It ends 60 seconds after the last viewer left, and the program runs on. A viewer gets the screen and then what follows it, nothing twice and nothing left out. One seed serves all who wait for one. The first output after a pause goes out at once, and what follows within 8 ms together, or as soon as it is 64 KiB. Viewers hear when the access, the program in front or a hidden prompt changed."
- id: ontic.terminals.credit
  priority: must
  statement: "A viewer that has 512 KiB it has not drawn gets nothing more until it has drawn all of it, and then a new seed of at most 256 KiB. One that has not caught up after 10 seconds is let go. Neither holds up the program or another viewer."
- id: ontic.terminals.one_answer
  priority: must
  statement: "The backend answers what a program asks its terminal. So `QueryFilter` takes each such question out of the output and out of a seed: the kind, the version, the cursor, modes, colors, the size and title of the window, and a read of the clipboard. All else goes through as it is, wherever a chunk ends. It holds back at most 8 KiB."
- id: ontic.terminals.input
  priority: must
  statement: "Input reaches the program in order. A long one goes in pieces of at most 64 KiB, and none ends inside a character or an escape sequence."
- id: ontic.terminals.socket
  priority: must
  statement: "/live/terminal/websocket carries one terminal, uncompressed, since Bandit closes a compressed socket on a burst of output. Its token counts for 60 seconds and names the device, the thread, the terminal and the domain, and the row has to agree. Without a known device there is no token. Signing the device out closes the socket at once. Binary frames are the terminal's bytes, at most 256 KiB of input each, and text frames are the JSON messages that `OnticWeb.TerminalSocket` lists. The code it closes with says why."
```

```spec-verification
- kind: tagged_tests
  covers:
    - ontic.terminals.contract
    - ontic.terminals.hidden_input
    - ontic.terminals.rows
    - ontic.terminals.hub
    - ontic.terminals.credit
    - ontic.terminals.one_answer
    - ontic.terminals.input
    - ontic.terminals.socket
```
