defmodule OnticWeb.Components.CommandComponents do
  @moduledoc """
  The pieces that show a command routine and its runs on Schedules, on the
  routine's page, in Test, on Home and in the approval cards
  (ontic.command_routines.req.page and req.approval). Every time reads through
  `Ontic.Stamp`, and nothing here reads the database or the disk.
  """
  use OnticWeb, :html

  alias Ontic.CommandRoutines.Run

  @doc """
  A run's state in one line of words, such as "Finished at 04:29 after 2 h 59 min.
  Nothing to report". No run reads "Not run yet".
  """
  attr :run, :any, required: true, doc: "the `Ontic.CommandRoutines.Run`, or nil"
  attr :now, DateTime, required: true
  attr :line, :string, default: nil, doc: "the log's last line, live while it runs"
  attr :class, :any, default: nil

  def state_line(assigns) do
    ~H"""
    <span class={@class}>{if @run, do: Run.state(@run), else: "Not run yet"}</span>
    """
  end

  @doc """
  An exit code in words. A missing program (127) also answers the folders of `path`
  it was looked for in, to show one per line; every other code answers none.
  """
  @spec exit_words(integer(), String.t() | nil) :: {String.t(), [Path.t()]}
  def exit_words(code, _path), do: {"Exit code #{code}.", []}

  @doc "A run's log: mono, wrapped, following its end while the run goes on."
  attr :id, :string, default: "command-log"
  attr :run, Run, required: true
  attr :tail, :map, required: true, doc: "what `Ontic.CommandRoutines.Log.tail/2` answers"
  attr :following?, :boolean, default: false

  def command_log(assigns) do
    ~H"""
    <pre id={@id} class="wrap-anywhere whitespace-pre-wrap font-mono text-code">{@tail.text}</pre>
    """
  end

  @doc """
  The last runs as small marks, the oldest left. Colour and shape say the state, and
  each is a link to its run with a title such as "Failed on Thu 24 Dec at 05:20 after
  33 min". No runs draw nothing.
  """
  attr :id, :string, required: true
  attr :runs, :list, required: true, doc: "newest first, as the context gives them"
  attr :max, :integer, default: 30
  attr :class, :any, default: nil

  def run_strip(assigns) do
    ~H"""
    <div :if={@runs != []} id={@id} class={@class}></div>
    """
  end

  @doc "A command an agent proposes, with its whole script. The four approval cards share it."
  attr :id, :string, required: true
  attr :payload, :map, required: true, doc: "the hold's payload, where `runs` is \"command\""
  attr :who, :string, required: true, doc: "the name of the agent that proposed it"
  attr :at, DateTime, required: true
  slot :actions, doc: "Dismiss, Approve and Approve and run now"

  def command_proposal(assigns) do
    ~H"""
    <div id={@id}>
      <pre class="wrap-anywhere whitespace-pre-wrap font-mono text-code">{@payload["script"]}</pre>
      {render_slot(@actions)}
    </div>
    """
  end
end
