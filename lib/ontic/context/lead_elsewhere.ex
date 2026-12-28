defmodule Ontic.Context.LeadElsewhere do
  @moduledoc """
  What the lead of a project reads in each prompt while another machine leads that project
  (ontic.agents.lead_stands_down): who leads now, and that it starts nothing on its own.

  It reads the pin (`Ontic.Projects.LeadPin`) and asks no machine. Without a pin that names
  another machine the prompt stays as it is, byte for byte.

  When this machine takes the lead back, the first prompt after that says once that the limit
  is over. A turn of the conversation since then says that it was read, so nothing is stored.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Context, Identity, Repo}
  alias Ontic.Context.SiblingThreads
  alias Ontic.Projects.{Lead, LeadPin, Project}
  alias Ontic.Sessions.{Session, Turn}

  @doc """
  `prompt` of turn `seq` with a line for each project that `session`'s conversation leads or
  led, when the lead moved.
  """
  @spec add(map(), Session.t(), pos_integer(), [term()]) :: map()
  def add(prompt, session, seq, skills \\ [])

  def add(prompt, %Session{kind: :chat} = session, seq, skills) do
    with [_ | _] = lines <- lines(session, seq, prompt.text),
         :prompt <- Ontic.Commands.route(prompt.text, session.harness, skills) do
      %{
        prompt
        | context: Context.add(prompt.context, ["## Who is the PM (lead) now" | lines])
      }
    else
      _none_or_command -> prompt
    end
  end

  def add(prompt, _session, _seq, _skills), do: prompt

  @doc "The sentence that names the lead on another machine, nil while this one leads."
  @spec sentence(Project.t()) :: String.t() | nil
  def sentence(project),
    do: with(%{} = there <- LeadPin.elsewhere(project), do: sentence(project, there))

  defp sentence(project, there),
    do: "The PM (lead) of #{project.name} runs on #{there.machine}. #{conversation(there)}"

  defp conversation(%{to: nil}), do: "Its conversation is not known here yet."

  defp conversation(%{to: to, name: name}) do
    case SiblingThreads.quoted(name) do
      nil -> "Write to #{to}."
      quoted -> "Write to #{to} (#{quoted})."
    end
  end

  # The two kinds of a lead: a thread the owner chose, or the lead agent's own chat.
  defp lines(%Session{thread_id: thread_id, agent_id: agent_id} = session, seq, text) do
    target = if thread_id, do: {:thread, thread_id}, else: {:agent, agent_id}

    for project <- pinned(target),
        match?(%{target: ^target}, Lead.chat(project)),
        line = line(project) || back(project, target, session, seq, text),
        do: "- " <> line
  end

  defp pinned({:thread, id}),
    do: Repo.all(from p in open_pins(), where: p.lead_thread_id == ^id)

  defp pinned({:agent, id}),
    do: Repo.all(from p in open_pins(), where: p.lead_agent_id == ^id)

  defp open_pins do
    from p in Project,
      where: not is_nil(p.lead_pin) and is_nil(p.archived_at),
      order_by: p.slug
  end

  defp line(project) do
    with sentence when is_binary(sentence) <- sentence(project) do
      "#{sentence} Start nothing for it on your own. Do what #{Identity.reference()} asks " <>
        "you here, and let what runs finish."
    end
  end

  # The message a live lead got says it already.
  defp back(project, target, session, seq, text) do
    with %{here?: true, back_from: from, at: %DateTime{} = at} when from != nil <-
           LeadPin.parse(project.lead_pin),
         %DateTime{} = last <- last_turn(target, session.id, seq),
         true <- DateTime.before?(last, at),
         again = LeadPin.again(project),
         false <- String.contains?(text, again) do
      again
    else
      _read_or_never_away -> nil
    end
  end

  defp last_turn(target, session_id, seq) do
    Repo.one(
      from t in Turn,
        join: s in subquery(sessions(target)),
        on: s.id == t.session_id,
        where: t.session_id != ^session_id or t.seq < ^seq,
        order_by: [desc: t.started_at],
        limit: 1,
        select: t.started_at
    )
  end

  defp sessions({:thread, id}),
    do: from(s in Session, where: s.thread_id == ^id, select: %{id: s.id})

  defp sessions({:agent, id}) do
    from s in Session,
      where: s.kind == :chat and s.agent_id == ^id and is_nil(s.thread_id),
      select: %{id: s.id}
  end
end
