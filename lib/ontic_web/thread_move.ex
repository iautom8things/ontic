defmodule OnticWeb.ThreadMove do
  @moduledoc """
  What the Move into project card shows (`OnticWeb.ObjectComponents.move_card/1`), in the thread
  and in the dialog of its count (`OnticWeb.QuickAct`).
  """
  alias Ontic.{Domains, Pending, Projects, Worktrees}
  alias Ontic.Threads.{Move, Thread}

  @doc """
  The card of the ask `id` about the thread `record`: the ask while it is open, up to three of
  `pairs` when the thread's own profile is off, then setting up, the setup's failure or the
  receipt.
  """
  @spec view(String.t(), Thread.t() | nil, [map()]) :: map()
  def view(id, record, pairs) do
    item = Pending.get(id)
    project = item && Projects.get(item.refs["project_id"], as: :owner)

    if item && project && record do
      pair = {record.harness, record.profile}
      repo = Worktrees.Inventory.repo(project)

      %{
        item_id: item.id,
        project: project,
        reason: item.refs["reason"],
        repo: repo && Path.basename(repo),
        branch: Move.branch(record),
        status: status(item, record),
        settled_at: item.settled_at,
        notice: nil,
        error: record.worktree_error,
        refusal: item.status == :open && Domains.refusal(pair),
        current: %{
          harness: record.harness,
          profile: record.profile,
          domain: Domains.domain_of(pair)
        },
        choices:
          for(
            %{harness: h, profile: p} <- Enum.take(pairs, 3),
            do: %{harness: h, profile: p, domain: Domains.domain_of({h, p})}
          )
      }
    else
      %{status: :gone}
    end
  end

  defp status(item, record) do
    case {Move.outcome(item, record), record.worktree_state} do
      {:open, _state} -> :pending
      {:moved, :pending} -> :setting_up
      {:moved, :failed} -> :failed
      {outcome, _state} -> outcome
    end
  end
end
