# Terminals

A thread can hold terminals that go on when Ontic restarts. A program beside Ontic, the backend, keeps the shell and its screen. Ontic keeps who may see it and what an agent may do there.

Rex is the one backend so far. No page or tool opens a terminal yet, so nothing starts.

```spec-meta
id: ontic.terminals
kind: module
status: draft
summary: "Ontic.Terminals.Backend is what Ontic needs from a program that keeps terminals, with no word about Unix in it. Ontic.Terminals.Terminal is the row of one terminal, and Ontic.Terminals opens and closes them. Ontic.Terminals.Hub brings one terminal to all who watch it, and OnticWeb.TerminalSocket brings it to a page. Ontic.Terminals.Backend.Rex keeps terminals in the Rex server of this machine. test/support/fake_terminals.ex is a backend that runs no program."
surface:
  - lib/ontic/terminals/backend.ex
  - lib/ontic/terminals/backend/rex.ex
  - lib/ontic/terminals/backend/rex/link.ex
  - lib/ontic/terminals/backend/rex/stream.ex
  - lib/ontic/terminals/backend/rex/framing.ex
  - lib/ontic/terminals/backend/rex/wire.ex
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
  statement: "A backend makes a terminal once for each idempotency key and answers a ref that survives JSON, so a row finds its terminal again after a restart. One sink follows a terminal at a time, and the end of the sink ends only the following. The sink gets the bytes in order, each change of the size with who owns it, and at the end one message, that the program exited or that the backend lost it. The answer to a seed is a message in the same order: it covers every byte message before it and none after. A backend that could not tell sends a second one by itself once the output pauses, and every viewer begins again with it. A request for a size gives way to a native client that owns it, and a take does not. Nothing in the contract names a file descriptor, a signal or a termios flag."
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
- id: ontic.terminals.prefer
  priority: must
  statement: "A new terminal goes to the first backend of the list that can be used. `terminals.backend` in host.json puts one first. When that one is not there, the next one is taken. A terminal stays on the backend that made it. In tests the list is empty, so none reaches a server of whoever runs them."
- id: ontic.terminals.rex
  priority: must
  statement: "The backend speaks to the Rex server of this machine over its Unix socket, API revision 31, and never starts one. Nothing connects before a terminal is asked for. A new terminal is a window in the session of its domain and takes no focus. A ref holds the ids of the session and the block, and a label finds nothing but that session. Rex's own words are taken out of the stream by the nonce that Rex gave it, so a program cannot speak for Rex. Size, owner and exit code come from that stream. A seed counts when no output came between the question and a millisecond after the answer. It is asked for up to 5 times, then goes out as it is, and a second one follows once the output pauses for 250 ms. Input goes one request at a time. When more than 64 messages wait at the sink, the backend stops reading, which slows the program and fills no memory. A lost connection is no end of the program."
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
    - ontic.terminals.prefer
    - ontic.terminals.rex
    - ontic.terminals.socket
```
