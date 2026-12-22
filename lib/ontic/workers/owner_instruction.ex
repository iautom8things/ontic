defmodule Ontic.Workers.OwnerInstruction do
  @moduledoc """
  Interpret a direct owner instruction before it can enter a model's inbox.
  Questions, reported speech, suggestions and conditionals never authorize work.
  """
  alias Ontic.Bw.Store
  alias Ontic.Workers.Commitment

  @verbs ~r/\A(?:please\s+)?(start(?: work on)?|go ahead with|approve|hold|pause|resume|unpause|put)\s+(.+?)\s*[.!]?\z/iu

  @spec parse(String.t()) :: :conversation | :operator | {String.t(), String.t()}
  def parse("/pm " <> command) do
    if Regex.match?(~r/\A(?:hold|resume|propose|verify)\s+/, command),
      do: :operator,
      else: :conversation
  end

  def parse(text) do
    case not String.contains?(text, ["?", "\n", "\r"]) &&
           Regex.run(@verbs, String.trim(text), capture: :all_but_first) do
      [verb, subject] ->
        case String.downcase(verb) do
          "put" ->
            if Regex.match?(~r/ on hold$/i, subject),
              do: {"hold", String.replace(subject, ~r/ on hold$/i, "")},
              else: :conversation

          hold when hold in ["hold", "pause"] ->
            {"hold", subject}

          resume when resume in ["resume", "unpause"] ->
            {"resume", subject}

          _ ->
            {"accept", subject}
        end

      _ ->
        :conversation
    end
  end

  @spec apply(Ontic.Projects.Project.t(), map()) :: :conversation | Commitment.result()
  def apply(project, %{by: :owner, text: "/pm " <> command, id: mid, source: source}) do
    if parse("/pm " <> command) == :operator,
      do: Commitment.command(project.id, project.lead_agent_id, source, mid, command),
      else: :conversation
  end

  def apply(project, %{by: :owner, text: text} = message) do
    case resolve(project, text) do
      :conversation ->
        :conversation

      {action, ticket, outcome} ->
        Commitment.instruct(project, message, action, ticket, outcome)
    end
  end

  def apply(_, _), do: :conversation

  @spec resolve(Ontic.Projects.Project.t(), String.t()) ::
          :conversation | :operator | {String.t(), String.t(), String.t() | nil}
  def resolve(project, text) do
    case parse(text) do
      {action, subject} ->
        target = String.replace(subject, ~r/^(?:the )?ticket\s+/i, "")

        tickets =
          for board <- Commitment.boards(project),
              t <- Store.list_tickets(board.path),
              action == "hold" or t["status"] != "closed",
              do: {board.path, t}

        resolve_target(project, tickets, action, target)

      other ->
        other
    end
  end

  defp resolve_target(project, tickets, action, target) do
    # A colon or “because” can be part of the ticket title itself.
    case exact(tickets, action, target) do
      :missing when action == "accept" ->
        case split_steering(target) do
          {head, note} ->
            case exact(tickets, action, head) do
              {"accept", id, title} -> {"accept", id, "#{title} — #{note}"}
              _ -> :conversation
            end

          nil ->
            :conversation
        end

      :missing when action == "hold" ->
        short =
          target
          |> String.split(~r/[,:]|[–—]|\s+-\s+|\s+because\s+/iu, parts: 2)
          |> hd()
          |> String.trim()

        case exact(tickets, action, short) do
          :missing -> hold_without_board(project, short)
          result -> result
        end

      :missing when action == "resume" ->
        deploy(action, target)

      :missing ->
        :conversation

      result ->
        result
    end
  end

  # Accept explicit trailing steering notes (`start bw-9x1: use opus` or
  # `start bw-9x1 -- run on devbox`) without admitting conditional clauses.
  defp split_steering(target) do
    case Regex.run(~r/\A(\S+?)(?:\s*:\s+|\s+--\s+)(.+)\z/u, target, capture: :all_but_first) do
      [head, note] ->
        note = String.trim(note)
        if note != "" and not conditional_note?(note), do: {String.trim(head), note}, else: nil

      _ ->
        nil
    end
  end

  defp conditional_note?(note) do
    Regex.match?(
      ~r/\b(pending|if|maybe|as soon as|depending on|once|unless|after approval)\b/i,
      note
    )
  end

  defp exact(tickets, action, target) do
    title =
      case Regex.run(~r/\A(?:"([^"]+)"|“([^”]+)”)\z/u, target, capture: :all_but_first) do
        nil when action == "accept" -> nil
        nil -> target
        matches -> List.last(matches)
      end

    hits =
      for {board, ticket} <- tickets,
          String.downcase(target) == String.downcase(ticket["id"]) or
            (is_binary(title) and String.downcase(title) == String.downcase(ticket["title"] || "")),
          do: {board, ticket}

    case hits do
      [] ->
        :missing

      [{board, %{"id" => id, "title" => name}}]
      when action in ~w(accept resume) and is_binary(name) ->
        case Store.lookup_active(board, id) do
          {:ok, %{"id" => ^id, "title" => ^name}} -> {action, id, name}
          _ -> :conversation
        end

      [{_, ticket}] when action == "hold" ->
        {action, ticket["id"], ticket["title"]}

      _ ->
        :conversation
    end
  end

  defp hold_without_board(project, target) do
    case Enum.find(
           Commitment.latest(project),
           &(String.downcase(&1.ticket) == String.downcase(target))
         ) do
      nil -> deploy("hold", target)
      row -> {"hold", row.ticket, nil}
    end
  end

  defp deploy(action, target) do
    if Regex.match?(~r/^(the )?(deploy|deployment|release)$/i, target),
      do: {action, "@deploy", nil},
      else: :conversation
  end
end
