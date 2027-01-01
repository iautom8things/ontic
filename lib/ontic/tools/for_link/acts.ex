defmodule Ontic.Tools.ForLink.Acts do
  @moduledoc """
  What agents' tools do here for an agent on a linked machine (ontic.tools.acts_elsewhere).
  `tools/0` is the whole list. They come in at `POST /peer/v1/agent/tools/:tool`, which needs
  `may_start_here` for that machine, and `Ontic.Tools.Status.Elsewhere.act/5` sends them.

  The caller reaches what `Ontic.Tools.ForLink` lets it read, and nothing else. What stays closed
  reads as what is not here.
  """
  alias Ontic.Helpers.Guest
  alias Ontic.Tools
  alias Ontic.Tools.{ForLink, Schema}

  @tickets ~w(bw.create bw.update bw.label bw.comment bw.close bw.reopen bw.dep)

  @doc "The tools that act here for an agent on another machine."
  @spec tools() :: [String.t()]
  def tools, do: @tickets ++ ~w(helpers.ask helpers.settle machine.switches)

  @doc """
  Does what `tool` does here for the remote `actor`. `opts` are those of `ForLink.read/4`, and
  `:request`, the id of the call.
  """
  @spec run(String.t(), map(), Ontic.Ledger.actor(), keyword()) ::
          {:ok, map()} | {:error, String.t()}
  def run(tool, args, actor, opts) when tool in @tickets do
    seen = ForLink.seen(opts)

    with {:ok, board} <- board(tool, args, seen),
         do: Tools.Bw.change(tool, actor, board, args, ForLink.board_scope(board, seen))
  end

  def run("helpers.ask", args, actor, opts), do: Guest.ask(actor, opts[:request], args)
  def run("helpers.settle", args, actor, _opts), do: Guest.settle(actor, args)

  # A link for one domain, and an agent of work, see the links of that domain alone.
  def run("machine.switches", args, actor, opts) do
    domain = opts[:link] || if opts[:work_only], do: :work
    Tools.Machine.for_link(args, actor, domain)
  end

  # A new ticket has no board to be found on. A board that is not listed here opens no item.
  defp board("bw.create", args, seen) do
    case Schema.optional(args, "board") do
      nil ->
        {:error, "Name the board. bw.list with this instance and no board lists those there."}

      path ->
        ForLink.board(path, seen)
    end
  end

  defp board(tool, args, seen) do
    id = if tool == "bw.dep", do: "blocked", else: "id"

    with {:ok, id} <- Schema.required(args, id),
         {:ok, board, _ticket} <- ForLink.ticket(%{"board" => args["board"], "id" => id}, seen),
         do: {:ok, board}
  end
end
