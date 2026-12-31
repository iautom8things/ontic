defmodule Ontic.Tools.Bw do
  @moduledoc """
  The bw family over `Ontic.Bw`: tickets on the configured boards only.
  A call on any other board runs nothing and puts an Add this board item in
  front of the owner. Each ticket's link is what bw-url printed, or none.
  """
  @behaviour Ontic.Tools

  import Ontic.Tools.Schema
  alias Ontic.Tools.Context
  alias Ontic.Tools.Status.Elsewhere

  alias Ontic.{Bw, Projects}
  alias Ontic.Projects.BoardLinks

  @board str(
           "The board: the absolute path of a configured board's repo. Default: your project's board. bw.list without a board lists them."
         )
  @id str("The ticket id, such as app-3k2.")

  @impl Ontic.Tools
  def tools do
    [
      tool(
        "bw.list",
        "List tickets on a board, open and in progress by default, 10 by default and up to 50 per call. Use bw.show for the full ticket. Without a board, lists the configured boards. Name instance for the boards on another of #{Ontic.Identity.display_name()}'s machines, and pass a board as that list names it.",
        %{
          "instance" => Elsewhere.instance(),
          "board" => @board,
          "status" => str("Only this status: open, in_progress, closed or deferred."),
          "label" =>
            str("Only tickets with this label, such as #{Ontic.Identity.board_label()}."),
          "grep" => str("Only tickets whose title or description holds this text."),
          "limit" => int("At most this many, up to 50. Default 10."),
          "all" => bool("Include all statuses, with up to 50 tickets returned.")
        }
      ),
      tool(
        "bw.show",
        "One ticket with its description, labels, dependencies and comments, and its link. With instance and no board it finds the board there that has the ticket.",
        %{"instance" => Elsewhere.instance(), "board" => @board, "id" => @id},
        ["id"]
      ),
      tool(
        "bw.create",
        "Create a ticket on a configured board and report it after, with its id and link. A ticket not yet synced has no link.",
        %{
          "board" => @board,
          "title" => str("The ticket's title."),
          "description" => str("What needs doing and why."),
          "priority" => int("0 (highest) to 4. Default 2."),
          "type" => str("task, bug and so on. Default task."),
          "parent" => str("The parent ticket's id."),
          "due" => str("The due date."),
          "defer" => str("When to pick up the ticket again."),
          "labels" =>
            strs(
              "Labels to add, such as #{Ontic.Identity.board_label()} when it needs #{Ontic.Identity.display_name()}."
            )
        },
        ["title"]
      ),
      tool(
        "bw.update",
        "Change a ticket's title, description, priority, status, assignee, type or parent, and report it after.",
        %{
          "board" => @board,
          "id" => @id,
          "title" => str("A new title."),
          "description" => str("A new description."),
          "priority" => int("0 (highest) to 4."),
          "status" =>
            str("open, in_progress or deferred. Use bw.close and bw.reopen for closed tickets."),
          "assignee" => str("Who works on it. Use an empty string to clear it."),
          "type" => str("task, bug and so on."),
          "parent" => str("The parent ticket's id. Use an empty string to clear it."),
          "due" => str("The due date. Use an empty string to clear it."),
          "defer" => str("When to pick up the ticket again.")
        },
        ["id"]
      ),
      tool(
        "bw.label",
        "Add or remove labels on a ticket. When you need an answer from #{Ontic.Identity.display_name()}, call decisions.ask with the ticket. Do not only label: #{Ontic.Identity.board_label()} asks no question, and the answer to the card takes it off.",
        %{
          "board" => @board,
          "id" => @id,
          "add" => strs("Labels to add."),
          "remove" => strs("Labels to remove."),
          "reason" =>
            str(
              "When adding #{Ontic.Identity.board_label()}, say in one line what #{Ontic.Identity.display_name()} should look at. This posts a ticket comment."
            )
        },
        ["id"]
      ),
      tool(
        "bw.comment",
        "Add a comment to a ticket.",
        %{"board" => @board, "id" => @id, "text" => str("The comment text.")},
        ["id", "text"]
      ),
      tool(
        "bw.close",
        "Close a ticket and report which tickets it unblocks.",
        %{"board" => @board, "id" => @id, "reason" => str("Why the ticket is closing.")},
        ["id"]
      ),
      tool(
        "bw.reopen",
        "Reopen a closed ticket.",
        %{"board" => @board, "id" => @id},
        ["id"]
      ),
      tool(
        "bw.dep",
        "Add or remove a dependency. The blocker must finish before the blocked ticket can start.",
        %{
          "board" => @board,
          "action" => str("add or remove."),
          "blocker" => @id,
          "blocked" => @id
        },
        ["action", "blocker", "blocked"]
      ),
      tool(
        "bw.history",
        "Read a ticket's change history. instance and board as in bw.show.",
        %{
          "instance" => Elsewhere.instance(),
          "board" => @board,
          "id" => @id,
          "limit" => int("Maximum number of entries.")
        },
        ["id"]
      )
    ]
  end

  @impl Ontic.Tools
  def call("bw.list", args, ctx) do
    Elsewhere.read("bw.list", args, ctx, "boards", fn ->
      case optional(args, "board") do
        nil ->
          {:ok, %{boards: Bw.boards(Context.read_scope(ctx))}}

        board ->
          ctx.actor
          |> page(board, args, Context.read_scope(ctx))
          |> answer(ctx, &Function.identity/1)
      end
    end)
  end

  def call("bw.show", args, ctx) do
    Elsewhere.read("bw.show", args, ctx, "tickets", fn ->
      Bw.show(ctx.actor, board(args, ctx), args["id"], scope: Context.read_scope(ctx))
      |> answer(ctx, &%{ticket: &1})
    end)
  end

  def call("bw.create", args, ctx) do
    attrs = %{
      title: args["title"],
      description: optional(args, "description"),
      priority: integer(args, "priority"),
      type: optional(args, "type"),
      parent: optional(args, "parent"),
      due: optional(args, "due"),
      defer: optional(args, "defer"),
      labels: strings(args, "labels") || []
    }

    Bw.create(ctx.actor, board(args, ctx), attrs, scope: Context.read_scope(ctx))
    |> answer(ctx, &%{ticket: &1})
  end

  def call("bw.update", args, ctx) do
    attrs = %{
      title: optional(args, "title"),
      description: optional(args, "description"),
      priority: integer(args, "priority"),
      status: optional(args, "status"),
      assignee: clearable(args, "assignee"),
      type: optional(args, "type"),
      parent: clearable(args, "parent"),
      due: clearable(args, "due"),
      defer: clearable(args, "defer")
    }

    Bw.update(ctx.actor, board(args, ctx), args["id"], attrs, scope: Context.read_scope(ctx))
    |> answer(ctx, &%{ticket: &1})
  end

  def call("bw.label", args, ctx) do
    Bw.label(
      ctx.actor,
      board(args, ctx),
      args["id"],
      strings(args, "add") || [],
      strings(args, "remove") || [],
      reason: optional(args, "reason"),
      scope: Context.read_scope(ctx)
    )
    |> answer(ctx, &%{ticket: &1})
  end

  @pipeline_comment ~r/(?:^|\n)(?:##\s+(?:Implement|Verify|Audit|Review|Investigate|Plan|Handoff)\b|Verdict:|Phase\s+\d)/i

  def call("bw.comment", args, ctx) do
    text = stamp_pipeline_comment(args["text"], ctx)

    Bw.comment(ctx.actor, board(args, ctx), args["id"], text,
      scope: Context.read_scope(ctx),
      links: true
    )
    |> answer(ctx, &%{ticket: &1})
  end

  def call("bw.close", args, ctx) do
    Bw.close(ctx.actor, board(args, ctx), args["id"],
      scope: Context.read_scope(ctx),
      reason: optional(args, "reason"),
      links: true
    )
    |> answer(ctx, &Function.identity/1)
  end

  def call("bw.reopen", args, ctx) do
    Bw.reopen(ctx.actor, board(args, ctx), args["id"],
      scope: Context.read_scope(ctx),
      links: true
    )
    |> answer(ctx, &%{ticket: &1})
  end

  def call("bw.dep", args, ctx) do
    result =
      case args["action"] do
        "add" ->
          Bw.dep_add(ctx.actor, board(args, ctx), args["blocker"], args["blocked"],
            scope: Context.read_scope(ctx),
            links: true
          )

        "remove" ->
          Bw.dep_remove(ctx.actor, board(args, ctx), args["blocker"], args["blocked"],
            scope: Context.read_scope(ctx),
            links: true
          )

        _ ->
          {:error, "Choose add or remove for the dependency."}
      end

    answer(result, ctx, &Function.identity/1)
  end

  def call("bw.history", args, ctx) do
    Elsewhere.read("bw.history", args, ctx, "tickets", fn ->
      Bw.history(ctx.actor, board(args, ctx), args["id"],
        scope: Context.read_scope(ctx),
        limit: integer(args, "limit")
      )
      |> answer(ctx, &%{history: &1})
    end)
  end

  @doc "The tickets of `board` that the `args` of `bw.list` ask for."
  @spec page(Ontic.Ledger.actor(), Path.t(), map(), term()) :: {:ok, map()} | {:error, term()}
  def page(actor, board, args, scope) do
    limit = integer(args, "limit")

    filters = %{
      status: optional(args, "status"),
      label: optional(args, "label"),
      grep: optional(args, "grep"),
      limit: limit,
      all: args["all"] == true,
      scope: scope
    }

    cap = if is_integer(limit) and limit > 0, do: min(limit, 50), else: 50
    Bw.list_summary(actor, board, filters, cap)
  end

  # Without a board, the one of the session's project that has the ticket, else its first.
  @doc "The board a call names, or the one of its project that holds the ticket."
  @spec board(map(), Context.t()) :: Path.t() | nil
  def board(args, ctx) do
    case optional(args, "board") do
      nil -> own_board(optional(args, "id") || optional(args, "blocked"), ctx)
      board -> board
    end
  end

  defp own_board(id, ctx) do
    scope = Context.read_scope(ctx)
    project = ctx.session.project_id && Projects.get(ctx.session.project_id, as: scope)
    paths = if project, do: Enum.map(BoardLinks.for_project(project), & &1.path), else: []

    case Enum.filter(paths, &(Bw.allow_path(&1, scope) == :ok)) do
      [_, _ | _] = several when id != nil ->
        Enum.find(several, hd(several), &holds?(&1, id, ctx.actor, scope))

      boards ->
        List.first(boards)
    end
  end

  defp holds?(board, id, actor, scope),
    do: match?({:ok, _}, Bw.show(actor, board, id, scope: scope, links: false))

  defp clearable(args, key) do
    if args[key] == "", do: :clear, else: optional(args, key)
  end

  defp stamp_pipeline_comment(text, %{session: %{id: sid, harness: harness}})
       when is_binary(text) and is_binary(sid) do
    if Regex.match?(@pipeline_comment, text) and not Regex.match?(~r/(?:^|\n)Session:/i, text) do
      who = if harness, do: "#{sid} (#{harness})", else: sid
      String.trim_trailing(text) <> "\nSession: #{who}"
    else
      text
    end
  end

  defp stamp_pipeline_comment(text, _ctx), do: text

  defp answer({:ok, result}, _ctx, fun), do: {:ok, fun.(result)}

  defp answer({:error, {:unlisted_board, board}}, ctx, _fun) do
    name = Ontic.Identity.display_name()

    next =
      if Bw.add_board_item(board),
        do: "Ask #{name} to add it, then try again.",
        else: "#{name} skipped adding it."

    {:error,
     "#{board} is not on Ontic's board list. #{next} #{Bw.configured(Context.read_scope(ctx))}"}
  end

  defp answer({:error, {:partial_create, ticket, why}}, _ctx, _fun),
    do: {:error, "Created #{ticket["id"]}, but could not add its labels. #{why}"}

  defp answer({:error, message}, _ctx, _fun) when is_binary(message), do: {:error, message}
  defp answer({:error, reason}, _ctx, _fun), do: {:error, Ontic.Tools.Render.error(reason)}
end
