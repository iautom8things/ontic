defmodule Ontic.Messages.OneDomain do
  @moduledoc """
  What a message may do over a link that serves one domain
  (ontic.domains.req.one_domain_messages).

  Such a link carries messages of its domain alone, and nothing is sent under another domain
  than its own. A sender and a recipient belong to the domain of their project, and only
  without one to that of their login. The owner can open one project to these links
  (`Ontic.Projects.Shared`). That project's agents then write over them and hear the answer.
  The switch is read on the machine that has the project.

  The chief of staff's own chats write over a link for work only (`Ontic.Messages.Chief`), and
  every personal agent to the Operator there (`Ontic.Messages.ToOperator`).
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Autonomy, Identity, Instances, Messages, Repo, Threads, Workers}
  alias Ontic.Messages.{Chief, ToOperator}
  alias Ontic.Projects.{Project, Shared}
  alias Ontic.Sessions.Session

  @type domain :: :work | :personal

  @doc """
  The domain an outgoing message goes under to a machine whose link serves `allowed`, or why it
  stays here. It is asked when the message is written and again before it leaves, since the
  owner can narrow a link in between.
  """
  @spec leave(map(), [domain()]) :: {:ok, domain()} | {:error, String.t()}
  def leave(message, allowed)

  # One whose sender is on another machine keeps the domain it came with (ontic.tools.passed_on),
  # and a swarm's message the swarm's. No project opens the link to these.
  def leave(%{origin_instance: "" <> _} = message, [only]), do: as_it_came(message, only)
  def leave(%{via: "swarm"} = message, [only]), do: as_it_came(message, only)

  def leave(message, [only]) do
    sender = message.sender_session_id && Repo.get(Session, message.sender_session_id)

    case way(sender, message, only) do
      :chief -> Chief.leave(message)
      :operator -> ToOperator.leave(message)
      nil -> leave(message, sender, only)
    end
  end

  def leave(message, _both), do: {:ok, message.sender_domain}

  defp leave(message, sender, only) do
    case standing(sender, message.sender_domain, only) do
      {:closed, _project?} = closed ->
        {:error, refusal(message.target_instance, closed, only)}

      reach ->
        if Map.get(message, :files) && keeps_files?(reach, message.sender_domain, only),
          do:
            {:error,
             "The link to #{message.target_instance} takes no files from here. Send text only."},
          else: {:ok, only}
    end
  end

  @doc """
  Why `message` goes over a link for `allowed` that is closed to its sender: as the chief of
  staff's own, as one to the Operator there, or nil when neither is so.
  """
  @spec way(map(), [domain()]) :: :chief | :operator | nil
  def way(%{sender_session_id: "" <> _ = id} = message, [only]),
    do: Session |> Repo.get(id) |> way(message, only)

  def way(_message, _both), do: nil

  # A row that waits stands under the link's domain already, so its login is read from the
  # session. One that may go there anyway goes like any other.
  defp way(sender, message, only) do
    way =
      cond do
        Chief.writes?(sender, message, only) -> :chief
        ToOperator.writes?(sender, message, only) -> :operator
        true -> nil
      end

    if way && reach(sender, Messages.session_domain(sender), only) == :closed, do: way
  end

  @doc """
  How a message that came over a link for `only` stands to `target`, a recipient as
  `Ontic.Messages` resolves it, whose login is `login`: `:own` of that domain, `:opened` by the
  owner's switch, or closed.
  """
  @spec reach(term(), domain(), domain()) :: :own | :opened | :closed
  def reach(target, login, only) do
    case standing(target, login, only) do
      {:closed, _project?} -> :closed
      reach -> reach
    end
  end

  @doc "As `reach/3` for the worker `ref` here. One that is not here is closed."
  @spec reach_worker(String.t(), domain()) :: :own | :opened | :closed
  def reach_worker(ref, only) do
    case Workers.get(ref) do
      nil -> :closed
      worker -> reach({:waits, worker}, worker.domain || :work, only)
    end
  end

  # The owner's switch opens a project to messages, and a personal chat gives work no files.
  defp keeps_files?(reach, login, only),
    do: reach == :opened or (only == :work and login == :personal)

  defp as_it_came(%{sender_domain: only}, only), do: {:ok, only}

  defp as_it_came(message, _only) do
    {:error,
     "#{message.target_instance} takes no #{message.sender_domain} messages from #{Instances.name()}."}
  end

  defp standing(subject, login, only) do
    case projects(subject) do
      [] ->
        if (worker_domain(subject) || login) == only, do: :own, else: {:closed, false}

      projects ->
        case Enum.reject(projects, &(&1.domain == only)) do
          [] ->
            :own

          others ->
            cond do
              not Enum.all?(others, &Autonomy.linked_messages?/1) -> {:closed, true}
              open?(subject, only) -> :opened
              # It is of an opened project and of a closed one, which no switch there changes.
              true -> {:closed, false}
            end
        end
    end
  end

  defp open?(subject, only) do
    {kind, id} =
      case subject do
        %Session{id: id} -> {:session, id}
        {at, worker} when at in [:waits, :stopped] -> {:worker, worker.ticket_ref}
        {:start, agent, nil} -> {:agent, agent.id}
        {:start, _agent, thread_id} -> {:thread, thread_id}
      end

    only |> Shared.with_link() |> Shared.open?(kind, id)
  end

  # A thread can have moved since its session started, and then belongs to both projects.
  defp projects(subject) do
    ids = subject |> places() |> Enum.reject(&is_nil/1) |> Enum.uniq()
    if ids == [], do: [], else: Repo.all(from p in Project, where: p.id in ^ids)
  end

  defp places(%Session{kind: kind, parent_session_id: "" <> _ = id, project_id: nil})
       when kind in [:helper, :side_chat],
       do: Session |> Repo.get(id) |> places()

  defp places(%Session{} = session) do
    worker = worker(session)
    [session.project_id, thread_project(session.thread_id), worker && worker.project_id]
  end

  defp places({at, worker}) when at in [:waits, :stopped], do: [worker.project_id]
  defp places({:start, agent, nil}), do: [agent.project_id]
  defp places({:start, _agent, thread_id}), do: [thread_project(thread_id)]
  defp places(nil), do: []

  defp thread_project(nil), do: nil
  defp thread_project(id), do: with(%{project_id: project} <- Threads.get(id), do: project)

  defp worker(%Session{kind: :worker, ticket_ref: "" <> _ = ref}), do: Workers.get(ref)
  defp worker(_session), do: nil

  # A worker with no project belongs to its repository, whatever login it runs on.
  defp worker_domain(%Session{} = session),
    do: with(%{domain: domain} <- worker(session), do: domain)

  defp worker_domain({at, worker}) when at in [:waits, :stopped], do: worker.domain
  defp worker_domain(_other), do: nil

  # copy: agent
  defp refusal(machine, {:closed, project?}, only) do
    "The link to #{machine} is for #{only} only, and this is not #{only}, so the message stays here." <>
      if(project?,
        do:
          " #{Identity.display_name()} can open this project to it: the switch \"#{Autonomy.link_label(only)}\" on the project's page, in the card Autonomy. It also shows the project on that machine.",
        else: ""
      )
  end
end
