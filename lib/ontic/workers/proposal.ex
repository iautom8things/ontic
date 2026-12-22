defmodule Ontic.Workers.Proposal do
  @moduledoc "A PM suggestion. Only an owner click can turn the saved terms into an instruction."
  use Ontic, :schema
  import Ecto.Query
  alias Ontic.Repo
  alias Ontic.Bw.Store
  alias Ontic.Tools.Context
  alias Ontic.Workers.Commitment

  @max_open 50

  @type t :: %__MODULE__{}
  schema "pm_proposals" do
    field :project_id, Ecto.UUID
    field :lead_id, Ecto.UUID
    field :session_id, Ecto.UUID
    field :turn, :integer
    field :source, :string
    field :board, :string
    field :ticket, :string
    field :fingerprint, :binary
    field :revision, :integer
    field :title, :string
    field :outcome, :string
    field :resolved_at, :utc_datetime_usec
    timestamps()
  end

  @spec topic(String.t()) :: String.t()
  def topic(id), do: Ontic.Env.test_topic("pm:receipts:" <> id)

  defp open(project) do
    from p in __MODULE__,
      where:
        p.project_id == ^project.id and p.lead_id == ^project.lead_agent_id and
          is_nil(p.resolved_at)
  end

  @spec pending(map()) :: [t()]
  def pending(project), do: Repo.all(from p in open(project), order_by: p.inserted_at)

  @doc "All open PM proposals across all projects, oldest first."
  @spec list_open() :: [t()]
  def list_open do
    Repo.all(from p in __MODULE__, where: is_nil(p.resolved_at), order_by: [asc: p.inserted_at])
  end

  @spec origin(Context.t()) :: String.t() | nil
  def origin(%Context{session: %{thread_id: nil}, agent: %{slug: slug}}) when is_binary(slug),
    do: "/chat/" <> slug

  def origin(%Context{session: %{thread_id: thread_id, project_id: project_id}})
      when is_binary(thread_id) and is_binary(project_id) do
    if Repo.exists?(
         from t in Ontic.Threads.Thread,
           where: t.id == ^thread_id and t.project_id == ^project_id and is_nil(t.archived_at)
       ) do
      "/chat/" <> thread_id
    end
  end

  def origin(_), do: nil

  @spec offer(Context.t(), String.t(), String.t()) :: {:ok, map()} | {:error, String.t()}
  def offer(%Context{session: session, agent: agent} = ctx, ticket, outcome)
      when is_binary(ticket) and is_binary(outcome) do
    with :ok <- check_chat_session(session),
         {:ok, project} <- check_lead_project(session, agent),
         {:ok, _} <- check_session_project(ctx),
         :ok <- check_domain(project, session),
         {:ok, source} <- check_origin(ctx),
         :ok <- check_outcome(outcome),
         {:ok, board} <- find_ticket_board(project, ticket),
         {:ok, %{"title" => title} = data} <- load_active_ticket(board, ticket),
         :ok <- check_title_clean(title, ticket),
         {:ok, previous} <- check_not_held(project.id, ticket),
         proposal = %__MODULE__{
           project_id: project.id,
           lead_id: project.lead_agent_id,
           session_id: session.id,
           turn: ctx.turn,
           source: source <> "?turn=#{ctx.turn}&session=#{session.id}",
           board: board,
           ticket: ticket,
           title: title,
           outcome: outcome,
           revision: if(previous, do: previous.revision, else: 0),
           fingerprint: fingerprint(data)
         },
         {:ok, saved} <- save(proposal) do
      changed(project.id)
      {:ok, %{proposal: saved.id, ticket: ticket, state: "Waiting for the owner to tap Accept"}}
    else
      {:error, :full} ->
        {:error, "Ask the owner to resolve an open proposal before offering another."}

      {:error, %Ecto.Changeset{}} ->
        {:error, "Ticket #{ticket} already has an open proposal waiting for the owner."}

      {:error, msg} when is_binary(msg) ->
        {:error, msg}
    end
  end

  def offer(_, _, _), do: {:error, "Name a ticket and an outcome."}

  defp check_chat_session(%{kind: :chat}), do: :ok
  defp check_chat_session(_), do: {:error, "Only a project PM chat session can propose work."}

  defp check_lead_project(session, agent) do
    case Commitment.for_project(session.project_id) do
      %{id: pid, lead_agent_id: lead} = project
      when lead == agent.id and lead == session.agent_id and pid == session.project_id ->
        {:ok, project}

      _ ->
        {:error, "Only the project's lead PM can propose work for this project."}
    end
  end

  defp check_session_project(ctx) do
    case Context.session_project(ctx) do
      {:ok, project} -> {:ok, project}
      _ -> {:error, "This session is not bound to an active project."}
    end
  end

  defp check_domain(project, session) do
    if Ontic.Domains.allowed?(project, {session.harness, session.profile}),
      do: :ok,
      else: {:error, Ontic.Domains.rule()}
  end

  defp check_origin(ctx) do
    case origin(ctx) do
      source when is_binary(source) -> {:ok, source}
      _ -> {:error, "Proposals require an active (non-archived) project chat or thread."}
    end
  end

  defp check_outcome(outcome) do
    cond do
      String.trim(outcome) == "" ->
        {:error, "Outcome cannot be blank."}

      Ontic.Secrets.screen(outcome) != :clean ->
        {:error,
         "That proposal outcome looks like it holds a secret (or could not be screened), so it was not saved."}

      true ->
        :ok
    end
  end

  defp find_ticket_board(project, ticket) do
    case for(
           %{path: path} <- Commitment.boards(project),
           Store.get_summary(path, ticket),
           do: path
         ) do
      [board] -> {:ok, board}
      [] -> {:error, "Ticket #{ticket} was not found on this project's boards."}
      _ -> {:error, "Ticket #{ticket} matches more than one board on this project."}
    end
  end

  defp load_active_ticket(board, ticket) do
    case Store.lookup_active(board, ticket) do
      {:ok, %{"title" => title} = data} when is_binary(title) ->
        {:ok, data}

      _ ->
        {:error, "Ticket #{ticket} is not active or could not be loaded from its board."}
    end
  end

  defp check_title_clean(title, ticket) do
    if Ontic.Secrets.screen(title) == :clean,
      do: :ok,
      else:
        {:error,
         "The ticket title for #{ticket} looks like it holds a secret (or could not be screened), so it was not saved."}
  end

  defp check_not_held(project_id, ticket) do
    previous = Commitment.current(project_id, ticket)

    if match?(%{instruction: "hold"}, previous),
      do:
        {:error, "Ticket #{ticket} is currently on hold; ask the owner to lift the hold first."},
      else: {:ok, previous}
  end

  defp save(proposal) do
    Repo.transact(fn ->
      Repo.advisory_lock!("pm-proposals:#{proposal.project_id}")

      open =
        from p in __MODULE__,
          where: p.project_id == ^proposal.project_id and is_nil(p.resolved_at)

      if Repo.aggregate(open, :count) < @max_open do
        proposal
        |> Ecto.Changeset.change()
        |> Ecto.Changeset.unique_constraint([:project_id, :lead_id, :ticket])
        |> Repo.insert()
      else
        {:error, :full}
      end
    end)
  end

  # Fingerprint only core ticket identity/scope fields so comments or updated_at
  # churn never invalidate an open Accept card.
  defp fingerprint(data) when is_map(data) do
    stable = Map.take(data, ["id", "title", "status", "description"])
    :crypto.hash(:sha256, :erlang.term_to_binary(stable, [:deterministic]))
  end

  @spec decide(map(), String.t(), :accept | :dismiss) :: Commitment.result() | {:ok, :dismissed}
  def decide(project, id, choice) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %{id: pid, lead_agent_id: lead} when pid == project.id and lead == project.lead_agent_id <-
           Commitment.for_project(project.id),
         {:ok, result} <-
           Repo.transact(fn ->
             case Repo.one(from p in open(project), where: p.id == ^uuid, lock: "FOR UPDATE") do
               nil ->
                 {:error, "This proposal is no longer open."}

               card ->
                 with {:ok, result} <- resolve(project, card, choice) do
                   Repo.update!(Ecto.Changeset.change(card, resolved_at: DateTime.utc_now()))
                   {:ok, result}
                 end
             end
           end) do
      changed(pid)
      {:ok, result}
    else
      {:error, _} = error -> error
      _ -> {:error, "This proposal is unavailable."}
    end
  end

  defp resolve(_, _, :dismiss), do: {:ok, :dismissed}

  defp resolve(project, card, :accept) do
    Commitment.lock_instruction(project.id, card.ticket)

    with true <- Enum.any?(Commitment.boards(project), &(&1.path == card.board)),
         {:ok, data} <- Store.lookup_active(card.board, card.ticket),
         true <- fingerprint(data) == card.fingerprint,
         message = %{
           by: :owner,
           id: "tap-" <> card.id,
           expected: card.revision,
           source: card.source,
           text: "Accept"
         },
         {:ok, row} <- Commitment.instruct(project, message, "accept", card.ticket, card.outcome) do
      {:ok, row}
    else
      _ ->
        {:error,
         "The ticket or instruction changed, or the board is unavailable. Dismiss this card and ask for a new proposal."}
    end
  end

  defp changed(pid),
    do: Phoenix.PubSub.broadcast_from(Ontic.PubSub, self(), topic(pid), :pm_proposals)

  @spec notify(String.t()) :: :ok
  def notify(pid), do: Phoenix.PubSub.broadcast(Ontic.PubSub, topic(pid), :pm_receipts)
end
