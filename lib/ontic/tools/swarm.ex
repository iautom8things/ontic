defmodule Ontic.Tools.Swarm do
  @moduledoc """
  The swarm family (ontic.tools.swarm): `swarm.start`, `swarm.post`,
  `swarm.read`, `swarm.finish` and `swarm.stop`, over /mcp for every harness.

  It reads the arguments and calls `Ontic.Swarms`, which holds every rule: who is
  in a swarm, whom a post wakes and when it ends. Every agent has these tools, like
  the others that start agents (`Ontic.Tools.starts/0`), so their descriptions are
  short.
  """
  @behaviour Ontic.Tools

  import Ontic.Tools.Schema

  alias Ontic.Harness.Models
  alias Ontic.Swarms
  alias Ontic.Tools.Context

  @roles ~w(author reviewer)
  @member ~w(handle task ticket_ref machine harness model profile)a

  @impl Ontic.Tools
  def tools do
    [
      tool(
        "swarm.start",
        "Start workers that share a board, for work whose steps nobody knows yet and whose parts depend on each other. For one answer use helpers.ask, for known steps flows.start. You hear when all are quiet. Without goal it adds members to the swarm you run.",
        %{
          "goal" => str("What the swarm should reach. Every member reads it."),
          "members" =>
            objects(
              %{
                "handle" => str("Short name on the board, such as api."),
                "task" => str("The member's part. Or pass ticket_ref."),
                "ticket_ref" => str("A bw ticket to work on."),
                "machine" => str("Linked machine."),
                "role" =>
                  enum(
                    @roles,
                    "author (default) has its own worktree, reviewer is told to only read."
                  ),
                "harness" => enum(Enum.map(Models.harnesses(), &Atom.to_string/1), "Optional."),
                "model" => str("Optional."),
                "profile" => str("Optional.")
              },
              "The workers to start.",
              ["handle"]
            ),
          "project" => str("Project slug. Default: yours."),
          "repo" => str("Repo key or path. Default: the project's.")
        },
        ["members"]
      ),
      tool(
        "swarm.post",
        "Post to your swarm's board. Name whom you need in wake: only they wake. A post that names nobody wakes the thread that started the swarm. An @name in the text wakes nobody.",
        %{
          "text" => str("At most 8,000 characters."),
          "wake" => strs("Handles to wake, at most 3 unless you started the swarm."),
          "shows" =>
            strs(
              "At most 4: image ids your tools answered, or paths of files your branch changed."
            ),
          "swarm" => swarm()
        },
        ["text"]
      ),
      tool(
        "swarm.read",
        "Read your swarm's board: its goal, its members and their state, and one line for each post. Pass post for the whole text of one.",
        %{
          "post" => int("Number of the post to read in full."),
          "after" => int("Only posts after this number. Default: those you have not read."),
          "swarm" => swarm()
        }
      ),
      tool(
        "swarm.finish",
        "End the swarm you started, with a summary. Members end their turn. Worktrees and branches stay. The answer names work that is still open.",
        %{"summary" => str("What came out of it."), "swarm" => swarm()},
        ["summary"]
      ),
      tool(
        "swarm.stop",
        "Stop the swarm you started and all its members. Worktrees and branches stay.",
        %{"swarm" => swarm()}
      )
    ]
  end

  defp swarm, do: str("Swarm id, only when you are in several.")

  @impl Ontic.Tools
  def call("swarm.start", args, %Context{} = ctx) do
    with {:ok, members} <- members(args["members"]) do
      place = given(args, ~w(project repo)a)

      case optional(args, "goal") do
        nil ->
          Swarms.add(Context.caller(ctx), nil, Enum.map(members, &Map.merge(place, &1)))

        goal ->
          Swarms.start(Context.caller(ctx), Map.merge(place, %{goal: goal, members: members}))
      end
    end
  end

  def call("swarm.post", args, ctx) do
    with {:ok, text} <- required(args, "text"),
         {:ok, wake} <- names(args, "wake", "handles"),
         {:ok, shows} <- names(args, "shows", "image ids and paths") do
      wake = wake |> Enum.map(&bare/1) |> Enum.uniq()
      Swarms.post(Context.caller(ctx), optional(args, "swarm"), text, wake, shows: shows)
    end
  end

  def call("swarm.read", args, ctx) do
    with {:ok, post} <- number(args, "post"),
         {:ok, since} <- number(args, "after") do
      opts = Enum.reject([post: post, after: since], &match?({_key, nil}, &1))
      Swarms.read(Context.caller(ctx), optional(args, "swarm"), opts)
    end
  end

  def call("swarm.finish", args, ctx) do
    with {:ok, summary} <- required(args, "summary"),
         do: Swarms.finish(Context.caller(ctx), optional(args, "swarm"), summary)
  end

  def call("swarm.stop", args, ctx),
    do: Swarms.stop(Context.caller(ctx), optional(args, "swarm"))

  defp given(args, keys) do
    for key <- keys, value = optional(args, Atom.to_string(key)), into: %{}, do: {key, value}
  end

  defp members([_ | _] = members) do
    members
    |> Enum.reduce_while([], fn member, read ->
      case member(member) do
        {:ok, member} -> {:cont, [member | read]}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:error, _message} = error -> error
      read -> {:ok, Enum.reverse(read)}
    end
  end

  defp members(_none), do: {:error, "members must be a list with at least one member."}

  defp member(%{} = args) do
    with {:ok, handle} <- required(args, "handle"),
         {:ok, role} <- role(args["role"], handle) do
      member = given(args, @member)

      if is_map_key(member, :task) == is_map_key(member, :ticket_ref),
        do: {:error, "Give #{handle} a task or a ticket_ref, not both."},
        else: {:ok, Map.merge(member, %{handle: bare(handle), role: role})}
    end
  end

  defp member(_other), do: {:error, "Each member is an object with a handle and a task."}

  defp role(nil, _handle), do: {:ok, :author}
  defp role("author", _handle), do: {:ok, :author}
  defp role("reviewer", _handle), do: {:ok, :reviewer}
  defp role(_other, handle), do: {:error, "The role of #{handle} is author or reviewer."}

  # A list that cannot be read is refused: dropped, a post would wake somebody else or
  # miss what it should show.
  defp names(args, key, what) do
    given = List.wrap(args[key])

    if Enum.all?(given, &(is_binary(&1) and String.trim(&1) != "")),
      do: {:ok, given},
      else: {:error, "#{key} must be a list of #{what}."}
  end

  defp bare(handle), do: handle |> String.trim() |> String.trim_leading("@")

  defp number(args, key) do
    case {args[key], integer(args, key)} do
      {nil, nil} -> {:ok, nil}
      {_given, n} when is_integer(n) and n >= 0 -> {:ok, n}
      _other -> {:error, "#{key} must be the number of a post."}
    end
  end
end
