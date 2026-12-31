defmodule Ontic.Tools.PrBoard do
  @moduledoc """
  What `pr.status` answers the chief of staff (ontic.tools.pr): every pull request the Pull
  requests page shows, on this machine and on each linked one.

  The rows come from `OnticWeb.PrWatchView.load_board/4`, the page's own loader, so the two
  cannot differ. A linked machine's rows are the ones it last sent, and `not_current` names
  each machine whose rows are old or missing, with the reason. The loader reads the linked
  machines, never this module (ontic.tools.agent_key_only). A pull request's title and
  branch are written by others, so they stay out, as they do for every agent.
  """

  alias Ontic.PrWatcher
  alias Ontic.Tools.Context
  alias OnticWeb.PrWatchView

  @ended_most 50

  @doc """
  The board as `ctx` reads it at `ctx.now`. `match?` picks rows by `{repo_slug, number}`.
  The ended ones are counted, and listed only when `ended?`.
  """
  @spec read(Context.t(), ({String.t(), pos_integer()} -> boolean()), boolean()) :: map()
  def read(%Context{} = ctx, match?, ended?) do
    focus = if Context.work?(ctx), do: :work, else: :all
    board = PrWatchView.load_board(focus, PrWatchView.default_filters(), ctx.now)
    bands = board.bands

    open =
      Enum.filter(
        bands.attention ++ bands.in_progress ++ bands.ready ++ bands.draft,
        &match?.(&1.key)
      )

    ended = Enum.filter(board.ended, &match?.(&1.key))
    shown = if ended?, do: Enum.take(ended, @ended_most), else: []

    %{
      prs: Enum.map(open ++ shown, &row/1),
      total_open: length(open),
      total_ended: length(ended),
      not_current: Enum.map(board.not_current, &present/1)
    }
  end

  defp row(group) do
    %{
      pr: "#{group.repo_slug}##{group.pr_number}",
      url: group.href,
      machine: PrWatchView.machines(group),
      project: group.project_slug,
      state: group.lamp.words,
      merged: merged(group.snapshot),
      checks: checks(group),
      review: group.review.label,
      unresolved_threads: group.review.unresolved,
      merge: group.merge.label,
      owners: Enum.map(group.watchers, &owner/1),
      last_checked_at: group.last_checked_at
    }
    |> present()
  end

  # A watch that was stopped no longer knows what became of its pull request.
  defp merged(%{status: :stopped}), do: nil
  defp merged(%{status: status}), do: status == :merged

  # A linked machine sends how many checks fail, and no names.
  defp checks(%{checks: checks} = group) do
    names = group.snapshot |> PrWatchView.details() |> PrWatcher.failing_checks()

    %{
      summary: checks.words,
      failing: checks.failed_count,
      running: checks.running_count,
      passed: checks.passed_count,
      failing_checks: if(names != [], do: names)
    }
    |> present()
  end

  defp owner(watcher) do
    present(%{
      name: watcher.name,
      kind: watcher.target_kind,
      path: watcher.path,
      problem: watcher.error_words
    })
  end

  defp present(map), do: Map.reject(map, fn {_key, value} -> is_nil(value) end)
end
