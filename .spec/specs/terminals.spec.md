# Terminals

A thread, an agent's own chat and a worker can hold terminals that go on when Ontic restarts. A program beside Ontic, the backend, keeps the shell and its screen. Ontic keeps who may see it and what an agent may do there.

Rex and tmux are the backends. Every machine has terminals until its owner turns them off. Nothing starts before somebody opens one.

```spec-meta
id: ontic.terminals
kind: module
status: draft
summary: "Ontic.Terminals.Backend is what Ontic needs from a program that keeps terminals, with no word about Unix in it. Ontic.Terminals.Terminal is the row of one terminal, and Ontic.Terminals opens and closes them. Ontic.Terminals.Hub brings one terminal to all who watch it, and OnticWeb.TerminalSocket brings it to a page. Ontic.Terminals.Backend.Rex keeps terminals in the Rex server of this machine, and Ontic.Terminals.Backend.Tmux in tmux. test/support/fake_terminals.ex is a backend that runs no program."
surface:
  - lib/ontic/terminals/backend.ex
  - lib/ontic/terminals/backend/rex.ex
  - lib/ontic/terminals/backend/rex/link.ex
  - lib/ontic/terminals/backend/rex/stream.ex
  - lib/ontic/terminals/backend/rex/framing.ex
  - lib/ontic/terminals/backend/rex/wire.ex
  - lib/ontic/terminals/apart.ex
  - lib/ontic/terminals/backend/tmux.ex
  - lib/ontic/terminals/backend/tmux/server.ex
  - lib/ontic/terminals/backend/tmux/conn.ex
  - lib/ontic/terminals/backend/tmux/stream.ex
  - lib/ontic/terminals/backend/tmux/screen.ex
  - lib/ontic/terminals/terminal.ex
  - lib/ontic/terminals/policy.ex
  - lib/ontic/tools/terminal.ex
  - lib/ontic/jobs/proposal_ended.ex
  - lib/ontic/terminals/supervisor.ex
  - lib/ontic/terminals/hub.ex
  - lib/ontic/terminals/query_filter.ex
  - lib/ontic/terminals/shell_marks.ex
  - lib/ontic/terminals/input_chunker.ex
  - lib/ontic/terminals.ex
  - lib/ontic_web/terminal_socket.ex
  - lib/ontic/terminals/linked.ex
  - lib/ontic/terminals/command.ex
  - lib/ontic_web/linked_terminal_socket.ex
  - lib/ontic_web/peer/terminals_controller.ex
  - lib/ontic_web/live/thread_terminals.ex
  - lib/ontic_web/live/linked_terminals.ex
  - lib/ontic_web/live/linked_terminal_live.ex
  - lib/ontic_web/live/terminal_live.ex
  - lib/ontic_web/live/terminals_live.ex
  - lib/ontic_web/terminal_list.ex
  - lib/ontic_web/components/terminal_components.ex
  - assets/js/terminal.js
decisions:
  - ontic.decision.test_tiers
  - ontic.decision.terminals_need_no_setup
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
  statement: "A terminal is of one conversation: a thread, an agent's own chat or a worker. Its row names that one in `thread_id`, `agent_id` or `ticket_ref`, and the project, the domain, the backend and its ref. Everything else names the conversation by its key, `thread:ID`, `chat:AGENT` or `worker:REF` (`Ontic.Threads.Starter.key/1`), so the terminals of a chat outlive its sessions. Who opened the terminal alone decides what an agent may do there first: nothing in one the owner opened, read and propose in one that a command in the chat opened, and type only in one an agent opened. The table stays out of the history, and a terminal leaves with its thread. Those of a worker end when it is stopped and when its worktree goes, and those of an agent's own chat when it is archived (`Ontic.Terminals.end_all/1`). A program that ended closes its row with its exit code. When the backend says that the terminal is gone, as after an end that nobody watched, the row closes without a code. One whose backend is away keeps its row, since it may still run."
- id: ontic.terminals.hub
  priority: must
  statement: "One Hub follows a terminal for all who watch it. It starts with the first viewer, and nothing starts as Ontic boots. It ends 60 seconds after the last viewer left, and the program runs on. A viewer gets the screen and then what follows it, nothing twice and nothing left out. One seed serves all who wait for one. The first output after a pause goes out at once, and what follows within 8 ms together, or as soon as it is 64 KiB. Viewers hear when the access, the program in front, a hidden prompt or the number of viewers changed."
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
- id: ontic.terminals.linked
  priority: must
  statement: "The owner reaches the terminals of a thread, an agent's own chat or a worker on a linked machine from a page here, over /peer/v1/operator/threads/SLUG/terminals (`Ontic.Terminals.Linked`, `OnticWeb.Peer.TerminalsController`): the list, a new one in the folder of the thread, which the asking machine never names, the code of a message beside one, close, share, show in the app of its backend, and the WebSocket of one. That machine answers only while its own entry for the link allows terminals (`Ontic.Instances.may_terminal_here?/1`, ontic.platform.peer_registry), asked on every request, and only for a thread of the link's domains. A terminal keeps the domain it was opened in when its thread moves, and a link without that domain does not get it. A project that is only shared with a link gives no terminal. `OnticWeb.LinkedTerminalSocket` carries the WebSocket to the page with its frames and close codes as they came. It takes a token that names the device, the machine, the thread and the terminal, and closes with 4401 when the owner signs out here. Taking back the switch, the key or the domain closes an open one at once (ontic.access.req.linked_socket), and the program runs on. Every no has its reason: offline, one_way, updating, not_allowed, no_such_terminal, full, unavailable, no_folder or no_app. Offline, one way and an older Ontic are found here before anything is asked. The socket says its reason with the code 4404. The tools of agents stay on their own machine."
- id: ontic.terminals.native_app
  priority: must
  statement: "A backend with an app of its own can show a terminal there (`Ontic.Terminals.open_native/1`), and `Ontic.Terminals.native?/1` says which can. Rex can, and tmux has no app. On a Mac Ontic gives /usr/bin/open one rex://session link, as one argument and without a shell. The link names the session, this run of the server (instance_id of server.status), the window and the block, each encoded. It works while Remote Control is off in Rex.app, which uses a window that shows the session, and else one of its open windows. A second call, /usr/bin/open -b com.superlogical.rex, then brings Rex.app to the front of Ontic's own window, and when that one fails the terminal still counts as open. That happens only when somebody asks for it, never as a terminal is made. With a part missing nothing opens. What went wrong comes back as a sentence. Elsewhere Rex's server starts no app. It asks one that is connected to it, on this machine or another, to go to the window of the terminal, and the focus goes to the terminal first. A desktop is asked before a phone and the newest connection first, and the next one when an app does not do it. Ontic's own connections are no app. With none the answer is :no_app, and no focus moves. Whether the app comes to the front is the app's own choice."
- id: ontic.terminals.rex
  priority: must
  statement: "The backend speaks to the Rex server of this machine over its Unix socket, API revision 31, and starts one that is stopped for a new terminal (ontic.terminals.setup), apart from Ontic and with none of its environment. Nothing connects before a terminal is asked for. Ontic has one session in Rex, which Rex's app shows as one window, for both domains. A conversation has a tab there with its name, and with its domain on a machine that has both. Each of its terminals is a pane of that tab. A new one splits the largest pane, so four stand in two columns of two, and takes no focus. The tab goes with its last pane. A ref holds the ids of the session, the tab and the block. The id in the newest ref finds the session, whatever the owner called it, and its name does when that id is gone. When the owner closed the tab or the window, the next terminal makes a new one, and the closed terminals leave the list once a page or an agent looks at them. A server that is stopped, starting or too slow ends none of them. A terminal from before this stays where it is. Rex's own words are taken out of the stream by the nonce that Rex gave it, so a program cannot speak for Rex. Size, owner and exit code come from that stream. A seed counts when no output came between the question and a millisecond after the answer. It is asked for up to 5 times, then goes out as it is, and a second one follows once the output pauses for 250 ms. Input goes one request at a time. When more than 64 messages wait at the sink, the backend stops reading, which slows the program and fills no memory. A lost connection is no end of the program."
- id: ontic.terminals.socket
  priority: must
  statement: "/live/terminal/websocket carries one terminal, uncompressed, since Bandit closes a compressed socket on a burst of output. Its token counts for 60 seconds and names the device, the thread, the terminal and the domain, and the row has to agree. Without a known device there is no token. Signing the device out closes the socket at once. Binary frames are the terminal's bytes, at most 256 KiB of input each, and text frames are the JSON messages that `OnticWeb.TerminalSocket` lists. The code it closes with says why."
- id: ontic.terminals.policy
  priority: must
  statement: "`Policy.decide/4` answers what an agent may do in a terminal from its row and what the backend says at that moment. Its walls are the same in Ask first and Run free. A terminal the owner opened is for the agent as if it were not there. While a prompt is hidden nothing is read or typed. With a program in front that asks for secrets, such as sudo, a prompt counts as hidden unless the echo is on, and nothing is typed either way. A sudo that gives its program a pty of its own (use_pty) keeps the echo off until that program ends, so the terminal stays closed meanwhile. Where a secret was typed, the agent only reads. In a shared terminal it proposes a command and types nothing. In one of its own it runs a command only when the shell stands idle at its prompt. In Ask first it sends only ctrl_c at a prompt, since other keys can write, complete or bring back a command nobody checked. A program in front gets its keys, but none after ctrl_c, ctrl_d or ctrl_z in one call, and one that reads whole lines only y, n and enter, since the shell would take the rest."
- id: ontic.terminals.policy_gate
  priority: must
  statement: "`Gate.terminal/4` checks a command for a terminal with the floor of a shell call, in the folder the shell stands in now. The terminal tool itself has to ask it, since Ontic's own tools pass the gate unasked. Run free runs what it runs in a shell call. Ask first asks for everything but a plain read, and for a command with a control character or a recall of an earlier one. An approval is for one run of that text by that session in that terminal and folder."
- id: ontic.terminals.taint
  priority: must
  statement: "The Hub marks a terminal when something is typed while a prompt is hidden, before it reaches the program, and when it finds a hidden prompt after something was typed since its last look. It looks 250 ms after the last output or input, and before it passes on input when its last look is older than half a second, so a prompt that prints nothing is found too. Nothing takes the mark back. Typing in the backend's own app does not pass the Hub and sets no mark."
- id: ontic.terminals.crash_report
  priority: must
  statement: "When the Hub, the conn of tmux, or the stream or the link of Rex breaks, the log says which terminal it was and where the code broke. It has nothing of what was typed: not the last message, not the state, no term that the error quotes, and no argument in the stack trace. The report of any other process names its last message and has nothing else of it, no state and no argument in the stack trace. A login token that any error in the log quotes is taken out, as bytes and in a socket id."
- id: ontic.terminals.tools
  priority: must
  statement: "`Ontic.Tools.Terminal` has six tools: list, open, run, read, send and close. They are a family of `Ontic.Tools` only while terminals are on. Until then none is listed and a call is refused as an unknown tool. A chat with `thread.show_file` and every worker have them, while its built-in tools are on, since a terminal is a shell. An agent reaches the terminals of its own conversation (ontic.terminals.rows), in work no personal one, and a private one is answered as one that is not there. It opens a terminal only inside the folders it works in, while the conversation has fewer than four, and closes only what an agent opened. The description of `open` says that it is the way when the owner asks for a terminal. A no of `open` says why, and that no window of a terminal app is opened in its place. `run` refuses a command with a character that no screen shows, and else clears the line at the prompt, types the command and waits up to 60 seconds for the prompt. In a shared terminal it stages the command, which runs only when the owner says so. `send` takes keys of a fixed list. What is read is at most 200 lines and 16,000 characters. It is screened for secrets before it is cut, not shown when the screen gives no verdict, marked as untrusted, and no line of it can begin like a message of Ontic's."
- id: ontic.terminals.proposals
  priority: must
  statement: "`terminal.read` tells an agent what became of the last command it proposed in that terminal: it waits, the owner dismissed it, another command took its place, it runs, or it ended, with the exit code where the shell told one. No other agent is told. When the command has ended, the agent gets one message with the exit code, or that the shell told none, and no output. The job that sends it holds ids and the code alone. The Hub tells the command when the message is written, and without the Hub the message leaves it out. It goes into the turn that runs or starts one, as a worker's notice does, and is tried again for about 46 minutes. There is none when the command was dismissed or replaced, when the agent has read the end with `terminal.read`, or when its thread or work is over. A message that the harness holds already when the agent reads the end still comes. The Hub that took the proposal stays as long as the terminal, and what it knew is gone when Ontic restarts."
- id: ontic.terminals.codes
  priority: must
  statement: "A command that Ontic runs in a terminal, for the owner or for an agent, is followed to its end, and then {:terminal_ran, thread_id, %{terminal, run, code, ms}} goes to Terminals.topic/0. The code comes only from marks that the shell prints itself, OSC 133 C and D with the id of the terminal, which no screen shows. The Hub takes them out, so they reach no page, no seed and no agent. `ShellMarks.env/3` brings the hook into the owner's bash, zsh or fish by variables alone. No file of theirs is written, and the variables are gone once the shell is up. Beside that shell without the hook nothing else differs: no variable, option, function, alias or hook of theirs, whatever their files set. Of several lines the last one counts. Without a code it is nil and never 0: in bash older than 4.4, which macOS has, where the owner's files replace PROMPT_COMMAND or PS0 or empty precmd_functions, where bash replaces PROMPT_COMMAND its children also see the variables, in any other shell, and when the owner pressed Enter within a second before. The end is then the second look in a row at an idle prompt. Nothing is told while a shell in the shell, or ssh, stands in front. tmux starts the shell that SHELL names and Rex the one of the account. A ZDOTDIR or XDG_DATA_DIRS that only the Rex server has in its environment is lost in its terminals. `on?: false` for ShellMarks leaves the hook out. Not yet seen: macOS, a Rex that restores its terminals after a restart, and fish through Rex."
- id: ontic.terminals.keyboard
  priority: must
  statement: "The Hub types for an agent, and asks the policy and the folder once more in the same step. In a terminal an agent opened, what the owner types takes the keyboard, and the agent types nothing until they give it back or nobody watched for a minute. An Enter of theirs within a second of the agent's typing takes the keyboard and is not passed on. Viewers hear who has the keyboard and which command is staged. When the owner says run, a staged command runs only if the shell stands idle at its prompt at that moment and no prompt is hidden. Otherwise it stays staged and viewers hear why. A staged command keeps its Hub alive and does not outlive a restart of Ontic."
- id: ontic.terminals.tmux
  priority: must
  statement: "With tmux 3.2 or newer, each terminal is one session, named after its idempotency key, and a control client on pipes follows it. A seed is the scrollback that fits, the screen with its colors, the screen below a full-screen program, the modes tmux knows, the cursor and the start of a cut escape sequence. Typed bytes arrive unchanged. A paste holds no escape character, and tmux brackets it when the program asked for that. Ontic alone decides the size. Where lines that fold in a narrower screen push the top ones out of sight although rows below are empty, the backend brings them back, and every viewer begins again with that screen. tmux keeps those above that a line further down pushed out, and then no viewer begins again. When the program ends, the sink gets the whole screen once more and then the exit code, or 128 and the number of the signal. The name of a folder is never read as a tmux format."
- id: ontic.terminals.tmux_apart
  priority: must
  statement: "An installation has a tmux server of its own, named after its state folder and without a configuration file, so neither the owner's tmux nor another Ontic shares it. Only `Server.start/0` starts it: on Linux as a service of the user's systemd, so the terminals go on when Ontic's own service stops. Where there is none, the backend does not claim `:persistent`. The server ends with its last terminal. It and every terminal start with the environment of a command routine, and no other variable of Ontic's but those of the hook for exit codes."
- id: ontic.terminals.tmux_hidden_input
  priority: must
  statement: "`canonical?` and `echo?` are what stty says of the terminal's tty, and :unknown when it says nothing. A shell is idle when it stands in the foreground of its own terminal with its line editor on."
- id: ontic.terminals.switch
  priority: must
  statement: "Terminals are on for every machine, also one set up before they came, until the owner turns them off with the switch Terminals in its card on /instances. An off stays off. The setting is that machine's own (`Ontic.Terminals.switch/2`, in the workspace settings under terminals). An agent sets it only with `machine.switches` (ontic.tools.machine_switches), and the page that another machine shows in a frame has no switch and takes no such event. It counts at once, without a restart, both ways: open pages, streams and sockets hear `:terminals_switched`. While it is off no page shows a terminal, no agent has a tool for one, and no link reaches one. Turning it off ends nothing that runs in a terminal, and turning it on again shows it."
- id: ontic.terminals.page_off
  priority: must
  statement: "While terminals are off (ontic.terminals.switch) no page shows, names or reads a terminal, and the address of a terminal's window shows none. xterm.js stands in a script of its own that comes with the first terminal somebody opens."
- id: ontic.terminals.page_list
  priority: must
  statement: "The workbench of a thread, of an agent's own chat and of a worker lists its terminals below what waits and above Interactive, each with its title, what it does and what it is for an agent. Without one there is a single row, New terminal. A thread has at most four open ones, named shell, shell 2 and so on. The page tells how many columns and rows fit before there is one, and a new one starts at that size, here and on a linked machine, so no line of its shell folds when the page draws it. Without a size that can be it starts with 80 columns and 24 rows. A new one starts in the folder of its thread, chat or worker, and a worker whose worktree is gone gets none. A machine without a terminal program shows what it needs (ontic.terminals.setup)."
- id: ontic.terminals.setup
  priority: must
  statement: "Where Rex is installed and its server does not run, a new terminal starts it with rex server start and opens, for the owner, an agent and a linked machine alike. Requests at the same time start it once, and a failed start is tried again only by the next request. When it fails no terminal opens, on tmux neither. A card then says what Rex said and has the command and Check again, or says to open Rex on a Mac that has only the app. An agent and a linked machine get the same as a sentence. tmux comes only where Rex is not installed, or where host.json puts it first. Where New terminal finds no backend, a card says that terminals need tmux, or that the machine's tmux is older than 3.2. It names the machine and one command to copy: brew on macOS, and apt, dnf, pacman, zypper or apk by the ID and ID_LIKE of /etc/os-release. On a system it does not know it gives no command. Check again opens the terminal once tmux is there, and else says that it looked. On a Mac with Homebrew the card has Install tmux in place of both. It says that it runs brew install tmux, runs that alone, and opens the terminal. It goes on when the page closes, and a second tap waits for the first. When it fails the card says what Homebrew said and has the command and Check again. Nothing is installed without that tap, and elsewhere, where it takes a password, never."
- id: ontic.terminals.page_docked
  priority: must
  statement: "An open terminal stands below the list, which ends with a whole section and has at most 46 percent of the height. Hide the list gives it all of the panel, and on the phone it has that at once. Full screen has the list as its rail, and without the rail the terminals are tabs, each with the icon of its standing. Four screens stay in the page on the desk and two on the phone, and each goes on where it was. The colors are the look's, and a change of the look reaches an open screen."
- id: ontic.terminals.page_size
  priority: must
  statement: "A native app that holds the size of a terminal keeps it, and the page moves sideways under a finger, a wheel or the slider, until they tap Fit here. Else the desktop page whose terminal they were in last decides, 120 ms after its room stopped changing. A phone decides only where nobody else watches, or when they ask for it."
- id: ontic.terminals.page_foot
  priority: must
  statement: "The foot says one state, the first of these that holds: the line is gone, a password is asked, a command waits, they have the keyboard, a command that Ask first holds keeps the agent waiting, the agent has the keyboard, an agent reads, only they see it. Only the password is orange. Where an agent types, it says that the agent opened the terminal, and names the program that gets what is typed. Private and Shared stand beside it, and in More on the phone. A line that broke comes back by itself with a new token, for every reason but the end of the program, and after three tries in vain the foot offers Try again."
- id: ontic.terminals.page_end
  priority: must
  statement: "A terminal they end leaves the list and has no exit code, whatever the backend told of the killed program. When the program ends by itself the last screen stays. After exit 0 the foot offers New terminal and Close, and the row leaves the list once they close it or open the thread again. After a failure it offers Add to message, Run again and Close, and the row stays until one of the last two."
- id: ontic.terminals.page_window
  priority: must
  statement: "/chat/:slug/terminal/:id shows one terminal of that thread alone, with its machine and its domain over it and the workbench's foot and width bar below. After the end its foot has no buttons, since those are in the workbench. While that window is open the workbench of the same browser leaves the screen to it and offers Bring back here. A terminal of another thread has no window under this one."
- id: ontic.terminals.page_all
  priority: must
  statement: "/terminals lists the terminals of every conversation, of this machine and of each linked one that allows them, under the domain focus, and those that ended in the last day. Nav has it as the place Terminals, in More on the phone and in Cmd K on the desk, with no icon on the left. The title has one line with how many are open, on how many machines, and how many need the owner. A search looks in the title, folder, program, conversation and machine. A button for each machine that answers and a choice of Open, Needs you and Ended narrow the list. Open ones stand under Needs you, for a password or a command that waits, Running, Idle and Not answering, the last for one whose backend does not say. A backend that cannot tell whether a prompt is hidden never counts as asking. Each row has its title, its domain while the focus is All, its project and conversation, the program in front, its machine, its folder, its state, who sees it and the name of its backend. Open leads to the conversation with ?terminal=, which opens the workbench on that terminal. Open in the backend's app stands where there is one (ontic.terminals.page_native), and Pop out opens its own window (ontic.terminals.page_window). Ending an idle shell asks the backend once more and ends it. A terminal with a running program, or one that waits, asks first. An ended one leaves the list. The first paint runs no query, and the page reads again every 5 seconds, since no backend tells when a program starts. Each linked machine is asked on its own (GET /peer/v1/operator/terminals, the operator key and the link's switch for terminals). It names only terminals of threads that the link may open. One that is away, too old or does not allow it is named in one line, and the rest of the list stays. While terminals are off the page says so and leads to Instances. test/browser/phone/wave83_terminals_page.js holds it at 1966, 1440 and 390 px."
- id: ontic.terminals.palette
  priority: must
  statement: "While terminals are on, a search in Cmd K also finds the open ones of this machine and the linked ones, under the focus of the search, by title, folder, program, conversation, project and machine, and all of them by the word terminal. They stand in the group Open terminals, below a group that holds the exact name and above the other names, 8 rows and then Show all. One found by its title comes first, then what waits for the owner. Each row has its state as a lamp, whose it is or the program or folder that matched, and a linked machine's tag, and opens as Open on /terminals does. Those of this machine do not wait for the linked ones, which are asked after a pause in the typing. The place Terminals says how many are open and how many need the owner once they are read."
- id: ontic.terminals.page_native
  priority: must
  statement: "More offers Open in and the name of the app where the backend of an open terminal has one (`Ontic.Terminals.native?/1`). The page waits for it without standing still, and then says in a line over the screen that it opened, that the app is not connected to this machine, or why it did not open, in the words of the backend or the linked machine where it has some. The last two offer Try again. /terminals says the same in a toast."
- id: ontic.terminals.page_chat
  priority: must
  statement: "In a thread that has terminals, the finished code of a message in sh, bash, zsh, shell or console has Paste in terminal before Copy, and no other code has. One plain line has Run in terminal instead and runs at once, without the workbench, in the same terminal. Plain means no second line, nothing that changes with the shell's state, none of the words that delete or force, no program that runs text from a pipe, a download or another command, and nothing the gate would hold. Where it cannot run now, it waits as the rest does and the workbench opens. On a phone, and while a program runs in that terminal, every code says Paste. After a run the code's bar says Running, then \"Exit 0\" and the time, or the time alone where no code is known, and leads to the terminal. Paste opens the workbench and puts the code beside the terminal they are in, else beside the last one that is theirs, never one of an agent's, and opens a first one named after how the command begins. Of a console's code only what follows a prompt goes there. A character that a screen does not show is left out. Nothing runs until they say so, and Enter is for Run then. test/browser/phone/wave76_terminal_tray.js holds it at 1440, 1280 and 390 px."
- id: ontic.terminals.page_tray
  priority: must
  statement: "A command that waits stands whole and as it is between the screen and the foot, with who it is from, Run, and Dismiss or Cancel. Where the box scrolls, the number of its lines stands over it. One an agent proposes is marked as waiting for the owner and never takes the keyboard. Where it cannot run now the reason stands in its place and it goes on waiting. A terminal's own window has the same."
- id: ontic.terminals.page_opened
  priority: must
  statement: "Where an agent's terminal.open ran, the thread has a row with the terminal's title and who opened it, live and from storage. The whole row is a button that shows the terminal in the workbench, also its last screen after the program ended. Once the terminal has left the list, the row says ended and does nothing. The session reader has no such row. In a linked machine's thread the row comes from there, and while that machine does not say which terminals it has the row stays a button, so the workbench says why there is no way. test/browser/phone/wave77_terminal_rows.js holds both rows at 1440, 1280 and 390 px."
- id: ontic.terminals.page_waits
  priority: must
  statement: "While a command that an agent proposed waits beside a terminal, its thread ends with a row that has the orange diamond, the terminal's title, the command in one line, where ↵ stands for a line break, and Your call. It opens the terminal with the tray. It goes when the command runs, is dismissed or another takes its place. Code of a message that waits has none, since the owner put it there. A linked machine's thread has the row too, except while that machine is away."
- id: ontic.terminals.held
  priority: must
  statement: "A command that Ask first holds for a terminal is a hold as any other, and it names its terminal (`Ontic.Holds.terminal/1`). Its row in the thread has the terminal's title and the command in mono, where ↵ stands for a line break. A press on it, or on its row under Needs you in the workbench, opens that terminal, and the tray there shows the command they pressed. It says which agent wants to run it, the whole command, why it is held, Deny and Allow once. Where the page cannot show the terminal, the press opens the card of the hold, as for any other. A linked machine's thread and the own window of its terminal do the same, and the answer goes to that machine as from the card. While it is away, or its link has no terminals, the card opens. By any other way the oldest comes first, and the tray says how many more there are. For half a second after one took the place of another in the tray its buttons do nothing, so two quick clicks never answer two. A command staged beside the terminal stands before them. An answer in the tray, in the terminal's own window, in the thread or on Home ends it in all of them, and the agent is told where its yes counts. When the terminal ends, its holds are withdrawn and the agent is told that nothing ran. test/browser/phone/wave79_terminal_held.js holds the row and the tray at 1440, 1280 and 390 px."
- id: ontic.terminals.page_output
  priority: must
  statement: "Add output to message in More, and Add to message after a failure, put a chip over the thread's message field with the terminal's title, how many lines and a Remove button. It holds the last 20 lines that are not empty at the end, at most 8 KB. They go to the agent before the text, as a console block under the terminal's title, also to a linked machine's thread. The field stays free for what they write and takes the keyboard. On the phone the workbench closes, since it lies over the field. test/browser/phone/wave78_terminal_output.js holds it at 1440, 1280 and 390 px."
- id: ontic.terminals.page_keyboard
  priority: must
  statement: "A terminal an agent opened says Agent typing until they type there. Then it is paused, says that they have the keyboard and offers Hand back. That waits while something of theirs stands at the prompt, and the foot says so. Keys they type to a program do not count, and a program that starts or ends forgets them. On the phone Take over does it without a key. Once a password was typed there, agents only read it."
- id: ontic.terminals.page_linked
  priority: must
  statement: "The workbench of a linked machine's thread lists, opens, shares and ends its terminals as one here does, each with the name of its machine (`OnticWeb.LinkedTerminals`). It asks that machine beside the page, when the panel opens and not before, after each act, when the machine comes or goes and when a line broke, and only the answer says why there is no way. A thread without a terminal shows New terminal alone, and says why it cannot when they press it. Away leaves the last screen, says when the machine was last heard of and offers Try now, which has that one machine tried again. Once it is back the screen connects at once. A machine that only connects here is named with the words to open the thread there, since Ontic knows no address of it for a browser. An older Ontic asks for its update. Where the link does not allow terminals the screen goes at once, and Change this link opens that link's sheet in the frame, or the words say where it is when this machine gets no frame. 3 seconds later the page asks once more, since a settings file can be read half written. What they type into a link that hangs or breaks arrives once or never, and nothing of it after the line is back. While such a terminal is on screen the page sends a ping with its own time every 5 seconds over the terminal's socket, and shows how long the last answer took. Nobody stores that, and an older Ontic there gives no answer and so no figure. /instances/:instance/chat/:slug/terminal/:id shows one alone, as the window of a terminal here (`OnticWeb.LinkedTerminalLive`), with the figure and the same words when there is no way. The messages of such a thread have Run and Paste as ontic.terminals.page_chat says, before the list is there, since the list is asked for only when they want it. That machine picks the terminal as ontic.terminals.page_chat says, and also decides whether the command may run at once or waits there (`Ontic.Terminals.Command`), never in a terminal here. How it ended comes with the thread's stream, which tells it only while the link allows terminals. The stream also says which terminals the thread has and which commands of agents wait (`terminals`), at its start, after each change, and when the link gets or loses its terminals. An open workbench then asks for its list again. After a gap in that stream a run that nobody heard of says See its terminal. Where a run is refused the workbench opens with the reason. An Ontic there before the step `:terminal_run` gets Paste alone, and one before `:terminal_code` asks for its update."
- id: ontic.terminals.page_keys
  priority: must
  statement: "While a terminal has the keyboard its program gets every key, also Escape, Tab, Ctrl+K and the letters that operate the workbench. On a Mac the keys with Cmd stay the page's. Elsewhere Ctrl+Shift with the key of Search opens Search. Cmd+Shift+X, or Ctrl+Shift+X, leaves the terminal and closes nothing (assets/js/terminal_focus.js). test/browser/phone/wave75_terminal_keys.js reads what goes out to the program."
- id: ontic.terminals.page_phone
  priority: must
  statement: "On the phone a bar of eight keys stands right over the keyboard while the terminal has it: Esc, Tab, Ctrl, which holds for one key, the arrows and Paste. Each is 44 px, and a tap leaves the keyboard open. The screen ends at the bar, in full screen too. A finger moves the lines, and a wide screen sideways, never the tabs or the sheet, and a tap takes the keyboard. After a flick the lines run on and slow down, but not with reduced motion. Printer's quotes and dashes go out as plain ones. A hidden prompt has a password field in the foot, whose text goes out on the terminal's socket and nowhere else. Select text in More shows the last 200 lines as plain text. The same browser check holds it at 390 px."
```

```spec-verification
- kind: tagged_tests
  covers:
    - ontic.terminals.contract
    - ontic.terminals.switch
    - ontic.terminals.page_off
    - ontic.terminals.page_list
    - ontic.terminals.setup
    - ontic.terminals.page_docked
    - ontic.terminals.page_foot
    - ontic.terminals.page_end
    - ontic.terminals.page_window
    - ontic.terminals.page_native
    - ontic.terminals.page_all
    - ontic.terminals.palette
    - ontic.terminals.page_chat
    - ontic.terminals.page_tray
    - ontic.terminals.page_opened
    - ontic.terminals.page_waits
    - ontic.terminals.held
    - ontic.terminals.page_output
    - ontic.terminals.page_keyboard
    - ontic.terminals.page_linked
    - ontic.terminals.hidden_input
    - ontic.terminals.rows
    - ontic.terminals.hub
    - ontic.terminals.credit
    - ontic.terminals.one_answer
    - ontic.terminals.input
    - ontic.terminals.prefer
    - ontic.terminals.linked
    - ontic.terminals.native_app
    - ontic.terminals.rex
    - ontic.terminals.socket
    - ontic.terminals.tools
    - ontic.terminals.keyboard
    - ontic.terminals.codes
    - ontic.terminals.proposals
    - ontic.terminals.policy
    - ontic.terminals.policy_gate
    - ontic.terminals.taint
    - ontic.terminals.crash_report
    - ontic.terminals.tmux
    - ontic.terminals.tmux_apart
    - ontic.terminals.tmux_hidden_input
```
