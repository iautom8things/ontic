defmodule Ontic.Terminals.Policy do
  @moduledoc """
  What an agent may do in a terminal (ontic.terminals.policy). It decides over the row and what
  the backend says at that moment, and asks nobody: the walls are the same in Ask first and in
  Run free. What a command does is the gate's question (`Ontic.Runtime.Gate.terminal/4`).

  The walls:

    * A terminal the owner opened is private. The agent hears only that there is none.
    * At a hidden prompt nothing is read and nothing is typed. While a program that asks for
      secrets is in front, nothing is typed, also when its output can be read.
    * Where a secret was typed, the agent reads and never types again.

  The one rule that Run free does not have is for keys: at a prompt they can write, complete or
  bring back a command that no gate has read, so Ask first sends only ctrl_c there.
  """

  alias Ontic.Terminals.{Backend, Terminal}

  @type act :: :read | :run | {:send, [Backend.key()]}

  @typedoc "`:propose` says that the command waits beside the terminal until the owner runs it."
  @type verdict :: :allow | :propose | {:deny, String.t()}

  # Programs that ask for a secret. Some draw their own prompt in a raw terminal, as a shell's
  # line editor does, so only an echo that is on says that no prompt of theirs is hidden. A
  # sudo that gives its program a pty of its own has the echo off until that program ends.
  @secret_prompts ~w(sudo su doas passwd login pinentry pinentry-curses pinentry-tty pinentry-mac
                     ssh-add ssh-askpass kinit)

  @none "There is no such terminal."
  @hidden "The terminal waits for a password or another secret, so you can neither read it nor type there. The owner has to answer."
  @secret_program "A program that asks for passwords is in front, so you can read and not type. Wait until it ends."
  @tainted "A password was typed in this terminal, so you can only read it. Open one of your own with terminal_open."
  @read_only "You can read this terminal and propose a command with terminal_run, and not type there."
  @busy "A program runs in the terminal, or its shell is not at its prompt. Read it, or wait until the program ends."
  @unchecked "These keys could write a command at the shell's prompt that nobody has checked. There only ctrl_c goes through, and nothing else after ctrl_c, ctrl_d or ctrl_z. A program that reads whole lines gets y, n and enter. Send a command with terminal_run."

  @doc "The answer to `act` in the terminal of `row`, which runs free or asks first as `run_free?` says."
  @spec decide(act(), Terminal.t(), Backend.facts(), boolean()) :: verdict()
  def decide(act, %Terminal{} = terminal, facts, run_free?) do
    cond do
      terminal.access not in [:read, :type] -> {:deny, @none}
      facts.alive? == false -> {:deny, "The program in this terminal has ended."}
      hidden?(facts) -> {:deny, @hidden}
      act == :read -> :allow
      terminal.tainted_after_auth -> {:deny, @tainted}
      true -> type(act, terminal.access, facts, run_free?)
    end
  end

  defp type(:run, :read, _facts, _run_free?), do: :propose
  defp type({:send, _keys}, :read, _facts, _run_free?), do: {:deny, @read_only}

  defp type({:send, _keys}, :type, %{foreground: program}, _run_free?)
       when program in @secret_prompts,
       do: {:deny, @secret_program}

  # What a program in front would do with the line, no gate can tell.
  defp type(:run, :type, facts, _run_free?),
    do: if(facts.idle_shell? == true, do: :allow, else: {:deny, @busy})

  defp type({:send, keys}, :type, facts, run_free?) do
    if run_free? or Enum.all?(keys, &(&1 == :ctrl_c)) or for_program?(keys, facts),
      do: :allow,
      else: {:deny, @unchecked}
  end

  # A key that the program does not take waits for the shell. So nothing follows one that can end
  # or stop the program, and one that reads whole lines gets only what answers a question.
  defp for_program?(keys, %{idle_shell?: false} = facts) do
    {typed, ends} = Enum.split_while(keys, &(&1 not in [:ctrl_c, :ctrl_d, :ctrl_z]))

    Enum.all?(Enum.drop(ends, 1), &(&1 == :ctrl_c)) and
      (facts.canonical? == false or Enum.all?(typed, &(&1 in [:y, :n, :enter])))
  end

  defp for_program?(_keys, _facts), do: false

  @doc """
  Whether what is typed now may be a secret: by the line mode, or because a program that asks
  for secrets is in front and the echo is not known to be on.
  """
  @spec hidden?(Backend.facts()) :: boolean()
  def hidden?(facts) do
    Backend.hidden_input?(facts) or
      (facts.foreground in @secret_prompts and facts.echo? != true)
  end

  @doc "Whether `program` is one that asks for a secret."
  @spec asks_secret?(String.t()) :: boolean()
  def asks_secret?(program), do: Path.basename(program) in @secret_prompts

  @doc """
  Whether `command` is one a shell runs as the gate reads it. A control character can be a key of
  the line editor, and `!` or a leading `^` bring in text of an earlier command. A `#` at the start
  of a word begins a comment for the gate, and not in a zsh that somebody types in.
  """
  @spec literal?(String.t()) :: boolean()
  def literal?(command),
    do:
      not (command =~
             ~r/[\x00-\x09\x0b-\x1f\x7f]|\A\s*\^|\n\s*\^|!(?![\s=(]|\z)|(?:\A|[\s;&|(){}`])#/)
end
