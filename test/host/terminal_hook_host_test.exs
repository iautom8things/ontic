defmodule Ontic.Host.TerminalHookHostTest do
  # A shell with the hook for exit codes beside the same shell without it, for each shell of this
  # host and on a tmux of this run alone. Nothing but the hook may differ.
  use Ontic.RuntimeCase, async: false

  alias Ontic.Terminals
  alias Ontic.Terminals.Backend.Tmux
  alias Ontic.Terminals.{Hub, ShellMarks}

  @moduletag :host
  @moduletag timeout: 120_000
  unless Tmux.available?(), do: @moduletag(skip: "no tmux 3.2 or newer")

  # What changes by itself from one shell to the next.
  @moving ~w(RANDOM SRANDOM SECONDS EPOCHSECONDS EPOCHREALTIME BASHPID PPID HISTCMD LINENO TTY
             TTYIDLE EUID UID _ epochtime pipestatus PIPESTATUS status BASH_LINENO fish_pid
             fish_killring history CMD_DURATION hostname SHLVL dump)

  @zsh_dump ~S"""
  { \typeset -p; setopt; unfunction __ontic_ended __ontic_starts; functions; alias -L; env -0 | sort -z | tr "\0" "\n"; print -rl -- path: $path } 2>/dev/null
  """
  @bash_dump ~S"""
  { declare -p; set -o; shopt; unset -f __ontic_mark; declare -f; alias; trap; env -0 | sort -z | tr "\0" "\n"; } 2>&1
  """
  @fish_dump ~S"""
  begin; set --show; functions --all; functions --handlers; abbr --show; alias; env -0 | sort -z | tr "\0" "\n"; end 2>&1
  """

  @zsh_env ~S"""
  typeset -U path
  path=(/tmp/mine $path)
  typeset -A mymap; mymap[a]=1
  typeset -i number=3
  export MINE=yes
  setopt extended_glob
  alias ll='ls -l'
  helper() { : }
  """
  @zsh_rc ~S"""
  setopt auto_cd
  precmd() { : }
  mine() { : }
  precmd_functions+=(mine)
  preexec_functions+=(mine)
  """
  @bash_rc ~S"""
  declare -A mymap=([a]=1)
  declare -i number=3
  export MINE=yes PATH="/tmp/mine:$PATH"
  set -o noclobber
  shopt -s extglob
  alias ll='ls -l'
  helper() { :; }
  trap 'true' USR1
  """

  @cases [
    {"zsh", "typeset, options and hooks", %{".zshenv" => @zsh_env, ".zshrc" => @zsh_rc}},
    {"zsh", "an early return", %{".zshenv" => @zsh_env <> "return 3\nLATE=1\n", ".zshrc" => ""}},
    {"zsh", "options and aliases that change how a script reads",
     %{
       ".zshenv" =>
         "export MINE=yes\nsetopt ksh_arrays no_unset sh_word_split\nalias typeset=false builtin=false printf=false\n",
       ".zshrc" => @zsh_rc
     }},
    {"zsh", "a ZDOTDIR of their own",
     %{
       ".zshenv" => "ZDOTDIR=$HOME/z\n",
       "z/.zshrc" => "export MINE=yes\n" <> @zsh_rc,
       "z/.zshenv" => "NEVER=1\n"
     }},
    {"bash", "no PROMPT_COMMAND", %{".bashrc" => @bash_rc}},
    {"bash", "a text",
     %{".bashrc" => @bash_rc <> ~S(PROMPT_COMMAND="${PROMPT_COMMAND:+$PROMPT_COMMAND; }helper")}},
    {"bash", "a text that replaces ours", %{".bashrc" => @bash_rc <> "PROMPT_COMMAND=helper"}},
    {"bash", "a list", %{".bashrc" => @bash_rc <> "PROMPT_COMMAND+=(helper)"}},
    {"bash", "options and aliases that change how a script reads",
     %{
       ".bashrc" =>
         "export MINE=yes\nset -u\nalias builtin=false printf=false local=false export=false\n"
     }},
    {"fish", "variables, functions and hooks",
     %{
       ".config/fish/config.fish" => ~S"""
       set -gx MINE yes
       set -g list a b
       fish_add_path -gP /tmp
       abbr gs git status
       function helper --on-event fish_postexec; true; end
       """
     }}
  ]

  for {{shell, name, files}, at} <- Enum.with_index(@cases),
      path = System.find_executable(shell) do
    @files files
    @tag spec: "ontic.terminals.codes"
    test "#{shell}, #{name}: only the hook differs", %{seeded: s} do
      {shell, path} = {unquote(shell), unquote(path)}
      home = Ontic.TestTmp.dir!("home-#{unquote(at)}")

      for {file, text} <- Map.put(@files, ".bash_profile", ". ~/.bashrc\n") do
        File.mkdir_p!(Path.dirname(Path.join(home, file)))
        File.write!(Path.join(home, file), text)
      end

      before = %{"SHELL" => System.get_env("SHELL")}
      System.put_env("SHELL", path)

      on_exit(fn ->
        Tmux.Server.run(["kill-server"])
        System.put_env(before)
      end)

      Ontic.TestEnv.put(Terminals, backends: [{"tmux", Tmux}])
      {:ok, thread} = Ontic.Threads.create(s.triage, %{title: "Hook"}, by: :owner)
      dump = %{"zsh" => @zsh_dump, "bash" => @bash_dump, "fish" => @fish_dump}[shell]
      File.write!(Path.join(home, "dump"), dump)
      # The first shell of a home leaves files there, such as zsh's list of completions.
      dump(thread, home, false)
      plain = dump(thread, home, false)
      hooked = dump(thread, home, true)

      # Their files were read.
      assert "MINE=yes" in plain

      {more, less} = {hooked -- plain, plain -- hooked}
      if System.get_env("SHOW"), do: show(shell, unquote(name), plain, more, less)
      left? = unquote(name) =~ "replaces ours"
      assert {Enum.reject(more, &hook?(&1, left?)), Enum.reject(less, &list?/1)} == {[], []}

      # What the owner put into the lists of hooks is still there.
      for word <- ~w(helper mine), do: assert(names(less, word) == names(more, word))
    end
  end

  # What only the hook has: its variables, which no child may see, and its place in the lists of
  # hooks. Where a .bashrc replaces PROMPT_COMMAND the hook never runs, and its variables stay.
  defp hook?(line, left?) do
    list?(line) or line =~ ~r/^(typeset|declare) (-- )?(__ontic_id|PS0)=/ or
      line =~
        ~r/^\$__ontic_mark|^\$XDG_DATA_DIRS: originally inherited as|^__ontic_\w+$|^Event|__ontic_(starts|ended)/ or
      (left? and line =~ ~r/^(declare -x )?(PS0|__ontic_\w+|PROMPT_COMMAND)=/)
  end

  defp list?(line),
    do:
      line =~ ~r/^(typeset|declare) (-\S+ )?(precmd_functions|preexec_functions|PROMPT_COMMAND)\b/

  defp names(lines, word), do: Enum.count(lines, &(list?(&1) and &1 =~ word))

  defp show(shell, name, plain, more, less) do
    lines = Enum.map(more, &"  + #{&1}\n") ++ Enum.map(less, &"  - #{&1}\n")
    IO.puts(["\n#{shell}, #{name}: #{length(plain)} lines without the hook\n" | lines])
  end

  defp dump(thread, home, on?) do
    Ontic.TestEnv.put(ShellMarks, on?: on?)
    # The home of the terminals alone. The server ends with each of them.
    :ok = Tmux.Server.start()
    {:ok, _} = Tmux.Server.run(["set-environment", "-g", "HOME", home])

    for name <- ~w(XDG_CONFIG_HOME XDG_DATA_HOME XDG_CACHE_HOME XDG_STATE_HOME),
        do: {:ok, _} = Tmux.Server.run(["set-environment", "-g", "-r", name])

    Phoenix.PubSub.subscribe(Ontic.PubSub, Terminals.topic())

    {:ok, terminal} =
      Terminals.create("thread:" <> thread.id, :work, %{origin: :human, cwd: home})

    out = Path.join(home, "out-#{on?}")
    File.rm(out)
    # So that every hook has run once before.
    for command <- ["true", ". #{home}/dump > #{out}.part; mv #{out}.part #{out}"] do
      {:ok, run} = Hub.run(terminal.id, command)
      assert_receive {:terminal_ran, _, %{run: ^run}}, 10_000
    end

    assert eventually(fn -> File.exists?(out) end)
    :ok = Terminals.close(terminal)
    # In the environment its text stands over several lines.
    boot = :ontic |> :code.priv_dir() |> Path.join("terminals/bash/hook.bash") |> File.read!()

    out
    |> File.read!()
    |> String.replace(String.trim(boot), "BOOT")
    |> String.replace("-#{on?}", "")
    |> lines()
  end

  defp lines(text) do
    text
    |> String.split("\n", trim: true)
    |> Enum.reject(fn line ->
      name = Regex.run(~r/^(?:(?:typeset|declare|export)(?: -\S+)* |\$)?([A-Za-z_]\w*)/, line)
      name != nil and List.last(name) in @moving
    end)
  end
end
