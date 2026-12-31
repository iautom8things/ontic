defmodule Ontic.Tools.Decisions do
  @moduledoc """
  The decisions family: `decisions.ask`, a non-blocking structured decision ask
  wired directly to `Ontic.Holds` and `Ontic.Ontology`.

  The tool opens a durable `:decision_ask` hold and returns immediately with its
  `hold_id` and `hold` ref so the agent/PM keeps independent work moving. When
  the owner picks an option via `Ontic.Holds.answer_decision/4`, Ontic
  atomically writes a confirmed `decision` node + `agreement` fact and wakes the
  asking thread with its `[[f-...]]` ref.

  `decisions.withdraw` takes back an ask of the calling thread that is still open.
  """
  @behaviour Ontic.Tools

  import Ontic.Tools.Schema

  alias Ontic.{Bw, Holds, Projects, Tools}
  alias Ontic.Cards.Act
  alias Ontic.Holds.About
  alias Ontic.Ontology.DecisionAsk
  alias Ontic.Threads.Titled
  alias Ontic.Tools.Context

  @impl Ontic.Tools
  def tools do
    [
      tool(
        "decisions.ask",
        "Ask #{Ontic.Identity.display_name()} for anything that waits on them, without blocking your turn: a decision, a sign-in, a Touch ID, a look at a prototype, a go-ahead or a yes or no only they can give. What you can settle yourself needs no card. Opens a durable decision card on Home and in thread chrome, and returns immediately so you can keep independent work moving. When #{Ontic.Identity.display_name()} answers, Ontic records a confirmed decision agreement in the ontology and wakes you with its [[f-...]] ref. Attach in `about` every picture, page, widget, chart or pull request the question speaks of: they may answer on Home, on the phone or on another machine, where your thread is not in sight, so never write \"the pictures above\". When they have to do a step on a page of Ontic, put that page in `about` too: it is a button on the card, so they never have to look for a thread or a setting by its name. They can always answer in their own words or add a note to a choice, so offer no \"Something else\" option. When it is about a bw ticket, pass `ticket` and `board`: the card and the ticket are then one item on Home, and the answer is noted on the ticket and takes its #{Ontic.Identity.board_label()} label off. A question in chat prose alone shows nowhere else, so they can miss it.",
        %{
          "topic" =>
            str(
              "Short title of the decision topic (becomes the decision node name in the ontology)."
            ),
          "question" =>
            str(
              "The exact question for the owner to decide. The title of a thread, in quotes and as status.threads has it, becomes a link to that thread."
            ),
          "options" =>
            objects(
              %{
                "label" => str("Short choice label shown on the option button."),
                "summary" => str("One-line consequence or trade-off of this choice."),
                "does" =>
                  enum(
                    Act.names(),
                    "Optional: Ontic does this itself when they pick the choice, so the card asks for no steps by hand. move_thread moves your own thread, or for the lead of a project the `thread` of it, to the one machine in `machines`, with its conversation. update_machines updates the machines in `machines` to the newest build, for the lead of a project and the Chief of staff. With one that only connects to yours, the card says on which machine to tap it. link_board links the ticket board `board` to the project of your thread. Under the choice Ontic writes what happens. You hear of the answer once it ended."
                  ),
                "machines" =>
                  strs(
                    "With move_thread and update_machines: the names of the machines, as status_instances gives them."
                  ),
                "thread" =>
                  str(
                    "With move_thread: the id of the thread, as status_threads gives it. Leave it out for your own."
                  ),
                "board" =>
                  str(
                    "With link_board: the path of the board, as bw.list with no board names it."
                  )
              },
              "Choices to offer the owner (each with label and optional summary).",
              ["label"]
            ),
          "recommendation" =>
            str("Optional: the option label you recommend and one short sentence on why."),
          "about" =>
            strs(
              "What the question is about, shown on its card, up to #{About.max()}: the path of a picture, an HTML page, or a Markdown or other text file of up to 500 KB, the part_ref of a widget or chart you showed, the id of an image you showed, a link such as a pull request, or a page of Ontic with the words for its button, such as `[Open the import thread](/chat/ID)`, `[Open the project](/projects/SLUG)` or `[Open the settings](/settings)`. For a page of a linked machine write the path a tool returned, or `/instances/NAME/settings`. A copy of each file is kept with the question."
            ),
          "ticket" => str("Optional: the id of the bw ticket this is about, such as app-3k2."),
          "board" =>
            str(
              "The ticket's board: the absolute path of a configured board's repo. Default: your project's board."
            ),
          "project_slug" =>
            str(
              "Optional: project slug this decision belongs to. Defaults to your session's project."
            ),
          "impact" =>
            str("Optional: what depends on or changes with this decision (tickets, PRs, scope).")
        },
        ["topic", "question", "options"]
      ),
      tool(
        "decisions.withdraw",
        "Take back a decision you asked #{Ontic.Identity.display_name()} for, once you no longer need the answer. It stops waiting on every page and machine. A decision already answered or dismissed stays as it is, and the answer says so.",
        %{"hold" => str("The decision's ref, such as h-31.")},
        ["hold"]
      )
    ]
  end

  @impl Ontic.Tools
  def call("decisions.ask", args, %Context{} = ctx) do
    with {:ok, topic} <- required(args, "topic"),
         {:ok, question} <- required(args, "question"),
         {:ok, options} <- DecisionAsk.normalize_options(args["options"]),
         {:ok, options} <- Act.offer(options, ctx),
         {:ok, project} <- resolve_project(args, ctx),
         {:ok, ticket} <- ticket(args, ctx),
         {about, missing} = About.attach(ctx.session, args["about"]),
         {:ok, hold} <-
           Holds.open_decision_ask(ctx, %{
             topic: topic,
             question: Titled.link(question, ctx),
             options: options,
             recommendation: optional(args, "recommendation"),
             impact: args |> optional("impact") |> Titled.link(ctx),
             about: with_link(about, ticket),
             ticket: ticket,
             project: project
           }) do
      {:ok,
       %{
         hold_id: hold.id,
         hold: hold.ref,
         status: "pending",
         topic: topic,
         project: project && project.slug,
         message:
           "Opened decision ask #{hold.ref} for #{Ontic.Identity.display_name()} on \"#{topic}\". " <>
             "Keep independent work moving; Ontic will wake you with the confirmed [[f-...]] agreement when they decide. " <>
             "If you no longer need the answer, take it back with decisions_withdraw."
       }
       |> then(&if(missing == [], do: &1, else: Map.put(&1, :not_attached, missing)))}
    else
      {:error, {:screen_unfinished, _fields, _why}} ->
        {:error, "Ontic could not screen that decision ask for secrets. Try again."}

      {:error, message} when is_binary(message) ->
        {:error, message}

      {:error, reason} ->
        {:error,
         "Could not ask for that decision. " <> Ontic.Reason.words(reason, "decisions.ask")}
    end
  end

  def call("decisions.withdraw", args, %Context{} = ctx) do
    with {:ok, ref} <- required(args, "hold") do
      case Holds.withdraw_decision(ctx, ref) do
        {:ok, hold} ->
          {:ok, %{answer: "Withdrew #{hold.ref}. It no longer waits.", hold: hold.ref}}

        # The owner's answer may still be taken back, so nothing says there is one.
        {:already, %{status: :pending, ref: ref}} ->
          {:error, "#{ref} could not be withdrawn just now. Try again in 10 seconds."}

        {:already, hold} ->
          {:ok,
           %{
             answer: "#{hold.ref} was already settled, so nothing changed. #{hold.result}",
             hold: hold.ref,
             status: hold.status
           }}

        {:error, :not_found} ->
          {:error,
           "No decision this thread asked for is named #{ref}. Give its ref, such as h-31."}
      end
    end
  end

  # Read first, so a wrong id is refused here and never leaves a card without its ticket.
  defp ticket(args, ctx) do
    with id when is_binary(id) <- optional(args, "ticket"),
         board = Tools.Bw.board(%{"id" => id, "board" => args["board"]}, ctx),
         {:ok, %{"id" => id} = found} <-
           Bw.show(ctx.actor, board, id, scope: Context.read_scope(ctx)) do
      ticket = %{"id" => id, "board" => Path.expand(board), "link" => found["link"]}
      {:ok, Map.reject(ticket, fn {_key, value} -> is_nil(value) end)}
    else
      nil ->
        {:ok, nil}

      {:error, why} ->
        {:error,
         "Opened no card, because the ticket #{args["ticket"]} could not be read. #{unread(why)} Give its board, or ask without `ticket`."}
    end
  end

  defp unread(why) when is_binary(why), do: why
  defp unread({:unlisted_board, board}), do: "#{board} is not on Ontic's board list."
  defp unread(why), do: Tools.Render.error(why)

  # The card leads to its ticket like to anything else it is about.
  defp with_link(about, %{"id" => id, "link" => url}) do
    if length(about) >= About.max() or Enum.any?(about, &(&1["url"] == url)),
      do: about,
      else: about ++ [%{"kind" => "link", "url" => url, "name" => "Ticket #{id}"}]
  end

  defp with_link(about, _ticket), do: about

  defp resolve_project(args, ctx) do
    case optional(args, "project_slug") do
      nil ->
        case ctx.session.project_id do
          nil -> {:ok, nil}
          id -> {:ok, Projects.get(id, as: Context.read_scope(ctx))}
        end

      slug ->
        case Projects.get_by_id_or_slug(slug, as: Context.read_scope(ctx)) do
          nil -> {:error, "Unknown or inaccessible project #{slug}."}
          project -> {:ok, project}
        end
    end
  end
end
