defmodule Ontic.Tools.Bw do
  @moduledoc """
  The bw family over `Ontic.Bw`: tickets on the configured boards only.
  A call on any other board runs nothing and puts an Add this board item in
  front of the owner. Each ticket's link is what bw-url printed, or none.
  """
  @behaviour Ontic.Tools

  import Ontic.Tools.Schema
  alias Ontic.Tools.Context

  alias Ontic.Bw

  @board str(
           "The board: the absolute path of a configured board's repo. bw.list without a board lists them."
         )
  @id str("The ticket id, such as app-3k2.")

  @impl Ontic.Tools
  def tools do
    [
      tool(
        "bw.list",
        "List tickets on a board, open and in progress by default, 10 by default and up to 50 per call. Use bw.show for the full ticket. Without a board, lists the configured boards.",
        %{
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
        "One ticket with its description, labels, dependencies and comments, and its link.",
        %{"board" => @board, "id" => @id},
        ["board", "id"]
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
        ["board", "title"]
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
        ["board", "id"]
      ),
      tool(
        "bw.label",
        "Add or remove labels on a ticket. Apply #{Ontic.Identity.board_label()} when a ticket needs #{Ontic.Identity.display_name()}'s decision, review or access.",
        %{
          "board" => @board,
          "id" => @id,
          "add" => strs("Labels to add."),
          "remove" => strs("Labels to remove."),
          "reason" =>
            str(
              "When adding #{Ontic.Identity.board_label()}, give the exact question for Home in one line. This posts a ticket comment."
            )
        },
        ["board", "id"]
      ),
      tool(
        "bw.comment",
        "Add a comment to a ticket.",
        %{"board" => @board, "id" => @id, "text" => str("The comment text.")},
        ["board", "id", "text"]
      ),
      tool(
        "bw.close",
        "Close a ticket and report which tickets it unblocks.",
        %{"board" => @board, "id" => @id, "reason" => str("Why the ticket is closing.")},
        ["board", "id"]
      ),
      tool(
        "bw.reopen",
        "Reopen a closed ticket.",
        %{"board" => @board, "id" => @id},
        ["board", "id"]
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
        ["board", "action", "blocker", "blocked"]
      ),
      tool(
        "bw.history",
        "Read a ticket's change history.",
        %{"board" => @board, "id" => @id, "limit" => int("Maximum number of entries.")},
        ["board", "id"]
      )
    ]
  end

  @impl Ontic.Tools
  def call("bw.list", args, ctx) do
    case optional(args, "board") do
      nil ->
        {:ok, %{boards: Bw.boards(Context.read_scope(ctx))}}

      board ->
        limit = integer(args, "limit")
        all = args["all"] == true

        filters = %{
          status: optional(args, "status"),
          label: optional(args, "label"),
          grep: optional(args, "grep"),
          limit: limit,
          all: all,
          scope: Context.read_scope(ctx)
        }

        cap = if is_integer(limit) and limit > 0, do: min(limit, 50), else: 50

        Bw.list_summary(ctx.actor, board, filters, cap)
        |> answer(ctx, &Function.identity/1)
    end
  end

  def call("bw.show", args, ctx) do
    Bw.show(ctx.actor, args["board"], args["id"], scope: Context.read_scope(ctx))
    |> answer(ctx, &%{ticket: &1})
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

    Bw.create(ctx.actor, args["board"], attrs, scope: Context.read_scope(ctx))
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

    Bw.update(ctx.actor, args["board"], args["id"], attrs, scope: Context.read_scope(ctx))
    |> answer(ctx, &%{ticket: &1})
  end

  def call("bw.label", args, ctx) do
    Bw.label(
      ctx.actor,
      args["board"],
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

    Bw.comment(ctx.actor, args["board"], args["id"], text,
      scope: Context.read_scope(ctx),
      links: true
    )
    |> answer(ctx, &%{ticket: &1})
  end

  def call("bw.close", args, ctx) do
    Bw.close(ctx.actor, args["board"], args["id"],
      scope: Context.read_scope(ctx),
      reason: optional(args, "reason"),
      links: true
    )
    |> answer(ctx, &Function.identity/1)
  end

  def call("bw.reopen", args, ctx) do
    Bw.reopen(ctx.actor, args["board"], args["id"],
      scope: Context.read_scope(ctx),
      links: true
    )
    |> answer(ctx, &%{ticket: &1})
  end

  def call("bw.dep", args, ctx) do
    result =
      case args["action"] do
        "add" ->
          Bw.dep_add(ctx.actor, args["board"], args["blocker"], args["blocked"],
            scope: Context.read_scope(ctx),
            links: true
          )

        "remove" ->
          Bw.dep_remove(ctx.actor, args["board"], args["blocker"], args["blocked"],
            scope: Context.read_scope(ctx),
            links: true
          )

        _ ->
          {:error, "Choose add or remove for the dependency."}
      end

    answer(result, ctx, &Function.identity/1)
  end

  def call("bw.history", args, ctx) do
    Bw.history(ctx.actor, args["board"], args["id"],
      scope: Context.read_scope(ctx),
      limit: integer(args, "limit")
    )
    |> answer(ctx, &%{history: &1})
  end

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
