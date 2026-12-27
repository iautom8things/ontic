defmodule Ontic.Harness.Workflow do
  @moduledoc """
  What a program reports about a workflow of its own: its phases, and per
  agent its name, state, model, last step and answer
  (ontic.harness.claude.req.workflow_agents).

  Claude repeats the whole list while the workflow runs. `report/1` reads
  it, `changes/2` keeps what is new, so a running session never carries the
  same answers over and over, and `merge/2` puts a change back into what is
  already known. All pure.
  """

  @type agent :: %{
          required(:index) => pos_integer(),
          optional(:id) => String.t(),
          optional(:name) => String.t(),
          optional(:phase) => String.t(),
          optional(:status) => :queued | :running | :completed | :failed | :stopped,
          optional(:model) => String.t(),
          optional(:tokens) => non_neg_integer(),
          optional(:tool_uses) => non_neg_integer(),
          optional(:duration_ms) => non_neg_integer(),
          optional(:last_action) => String.t(),
          optional(:prompt) => String.t(),
          optional(:answer) => String.t(),
          optional(:started_at) => DateTime.t()
        }
  @type t :: %{
          required(:phases) => [String.t()],
          required(:agents) => [agent()],
          optional(:untold?) => boolean()
        }

  @doc "The workflow in one of Claude's progress messages, or nil when it holds none."
  @spec report(map()) :: t() | nil
  def report(%{"workflow_progress" => [_ | _] = list}) do
    phases =
      for %{"type" => "workflow_phase", "title" => title} <- list, is_binary(title), do: title

    agents =
      for %{"type" => "workflow_agent", "index" => index} = agent <- list,
          is_integer(index),
          do: agent(index, agent)

    %{phases: phases, agents: agents}
  end

  def report(%{"workflow_agent_tool_calls" => [_ | _] = calls}) do
    agents =
      for %{"index" => index, "toolCalls" => n} <- calls, is_integer(index), is_integer(n) do
        %{index: index, tool_uses: n}
      end

    %{phases: [], agents: agents}
  end

  def report(_msg), do: nil

  @doc "What `new` adds to `old`, or nil when it says nothing new."
  @spec changes(t() | nil, t() | nil) :: t() | nil
  def changes(_old, nil), do: nil

  def changes(old, new) do
    old = old || %{phases: [], agents: []}
    known = Map.new(old.agents, &{&1.index, &1})
    agents = Enum.reject(new.agents, &(Map.merge(known[&1.index] || %{}, &1) == known[&1.index]))
    phases = if new.phases == old.phases, do: [], else: new.phases

    if agents != [] or phases != [], do: %{phases: phases, agents: agents}
  end

  @doc "`old` with the phases and agents `new` names, agents in the order they started."
  @spec merge(t() | nil, t() | nil) :: t() | nil
  def merge(old, nil), do: old
  def merge(nil, new), do: new

  def merge(old, new) do
    agents =
      Enum.reduce(new.agents, Map.new(old.agents, &{&1.index, &1}), fn agent, known ->
        Map.update(known, agent.index, agent, &Map.merge(&1, agent))
      end)

    %{
      old
      | phases: if(new.phases == [], do: old.phases, else: new.phases),
        agents: agents |> Map.values() |> Enum.sort_by(& &1.index)
    }
  end

  @doc """
  The workflow once it has ended with `status`: an agent still open stops
  with it. A program that tells no agent's end (`untold?`) leaves them all
  open, so they end the way the workflow did.
  """
  @spec close(t() | nil, atom()) :: t() | nil
  def close(nil, _status), do: nil

  def close(workflow, status) do
    left = if workflow[:untold?], do: status, else: :stopped

    agents =
      Enum.map(workflow.agents, fn agent ->
        if agent[:status] in [:completed, :failed],
          do: agent,
          else: Map.put(agent, :status, left)
      end)

    %{workflow | agents: agents}
  end

  defp agent(index, agent) do
    %{
      index: index,
      id: text(agent["agentId"]),
      name: text(agent["label"]),
      phase: text(agent["phaseTitle"]),
      status: status(agent),
      model: text(agent["model"]),
      tokens: count(agent["tokens"]),
      tool_uses: count(agent["toolCalls"]),
      duration_ms: count(agent["durationMs"]),
      last_action: text(agent["lastToolSummary"]) || text(agent["lastToolName"]),
      prompt: text(agent["promptPreview"]),
      answer: text(agent["resultPreview"]) || text(agent["error"]),
      started_at: at(agent["startedAt"])
    }
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end

  defp status(%{"state" => "done"}), do: :completed
  defp status(%{"state" => state}) when state in ~w(failed error), do: :failed

  defp status(%{"state" => state}) when state in ~w(stopped killed cancelled skipped),
    do: :stopped

  defp status(%{"startedAt" => at}) when is_integer(at), do: :running
  defp status(_agent), do: :queued

  defp text(value) when is_binary(value) and value != "", do: value
  defp text(_value), do: nil

  defp count(n) when is_integer(n) and n >= 0, do: n
  defp count(_n), do: nil

  defp at(ms) when is_integer(ms) do
    case DateTime.from_unix(ms, :millisecond) do
      {:ok, at} -> at
      _error -> nil
    end
  end

  defp at(_ms), do: nil
end
