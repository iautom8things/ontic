defmodule Ontic.Terminals.Command do
  @moduledoc """
  Sends a command from a message to a terminal of this machine (ontic.terminals.page_chat), for a
  page here and for one on a linked machine. Whether it may run at once is asked here, where the
  terminal is, since a page can send any text.
  """
  alias Ontic.Terminals
  alias Ontic.Terminals.{Fence, Hub, Terminal}

  @doc """
  Runs `command` at once where `now?` asks for it, the command is safe in the terminal's folder
  and its prompt is idle. Else it waits beside the terminal until the owner runs it. The id it
  answers is the `run` of the message about its end.
  """
  @spec send(Terminal.t(), String.t(), boolean()) ::
          {:ran, String.t()} | {:waits, {:ok, String.t()} | {:error, term()}}
  def send(%Terminal{id: id} = terminal, command, now?) do
    case now? and Fence.safe?(command, cwd(terminal)) and Hub.run(id, command) do
      {:ok, run} -> {:ran, run}
      _it_waits -> {:waits, Hub.stage(id, command, Fence.from())}
    end
  end

  defp cwd(terminal) do
    case Terminals.facts(terminal) do
      {:ok, %{cwd: "/" <> _ = cwd}} -> cwd
      _unknown -> terminal.cwd
    end
  end
end
