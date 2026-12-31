defmodule OnticWeb.Peer.PutAway do
  @moduledoc """
  The settled and snoozed threads of this machine as another machine's sidebar lists them
  (ontic.web.shell.req.linked_put_away). The snapshot says only how many there are
  (`counts/1`). `OnticWeb.Peer.RowController` answers the rows (`page/2`) when that machine
  asks. Each row names its project's slug. Asked for one project, it answers that one's rows
  and counts alone, so what it cuts is of that project too.

  A link that serves one domain gets that domain's rows and counts. A thread's domain is its
  project's, else its login's. Ontic's own agents have none, so only a link with both gets
  their chats (`OnticWeb.Peer.Scope`). `{:opened, domain}` in place of a focus is a link for
  `domain` that also gets all of the projects the owner opened to it.
  """
  alias Ontic.Agents.Presence
  alias Ontic.Projects.Shared
  alias Ontic.Threads
  alias Ontic.Threads.Thread
  alias OnticWeb.DomainFocus

  @doc "How many are settled and how many snoozed, for a link that serves `focus`."
  @spec counts(DomainFocus.focus() | :none | {:opened, atom()}) :: %{
          String.t() => non_neg_integer()
        }
  def counts(:all) do
    counts = Presence.tucked_counts()
    %{"settled" => counts.settled_count, "snoozed" => counts.snoozed_count}
  end

  def counts(focus), do: focus |> served() |> count()

  @doc """
  The `most` put away last, and how many there are: of `project` alone when it names one,
  a domain (nil for any) and a slug. A project of a domain the link does not serve has none.
  """
  @spec page(
          DomainFocus.focus() | :none | {:opened, atom()},
          pos_integer(),
          Presence.project() | nil
        ) :: map()
  def page(focus, most, project \\ nil) do
    rows = for {row, domain} <- served(focus), of?(row, project), do: {row, domain}
    shown = for row <- Enum.take(rows, most), do: row |> json() |> shared(focus)
    %{"rows" => shown, "counts" => count(rows)}
  end

  # Another machine offers for these what a link with all of the project may do.
  defp shared(%{"domain" => domain} = json, {:opened, only}) when domain != only,
    do: Map.merge(json, %{"shared" => true, "whole" => true})

  defp shared(json, _focus), do: json

  defp count(rows) do
    counts = Enum.frequencies_by(rows, fn {row, _domain} -> row.tuck end)
    %{"settled" => counts[:settled] || 0, "snoozed" => counts[:snoozed] || 0}
  end

  defp of?(_row, nil), do: true
  defp of?(%{of_project: {_domain, slug}}, {nil, slug}), do: true
  defp of?(row, project), do: row.of_project == project

  defp served(:none), do: []

  defp served({:opened, only}) do
    rows = served(:all)
    shared = Shared.with_link(only)

    open =
      for {kind, key} <- [thread: :thread, chat: :agent],
          ids = for({%{key: {^kind, id}}, domain} when domain != only <- rows, do: id),
          id <- Shared.open(shared, key, ids),
          into: MapSet.new(),
          do: {kind, id}

    for {row, domain} <- rows, domain == only or row.key in open, do: {row, domain}
  end

  defp served(focus) do
    lookup = DomainFocus.lookup()

    # A thread may have no domain, and still counts for a link with both.
    for row <- Presence.tucked(),
        {row, domain} <- [{row, domain(row.record, lookup)}],
        focus in [:all, domain],
        do: {row, domain}
  end

  defp domain(%Thread{project_id: nil} = thread, lookup),
    do: Threads.domain(thread, nil, lookup.profiles[{thread.harness, thread.profile}])

  defp domain(%Thread{project_id: id}, lookup), do: lookup.projects[id]

  defp domain(agent, lookup),
    do: if(not MapSet.member?(lookup.own, agent.id), do: lookup.agents[agent.id])

  defp json({row, domain}) do
    {kind, id} = row.key

    %{
      "key" => "#{kind}:#{id}",
      "slug" => row.slug,
      "name" => row.name,
      "project_slug" => with({_domain, slug} <- row.of_project, do: slug),
      "domain" => domain,
      # They have seen how it ended, so it rests.
      "presence" => if(row.presence == :stuck, do: :off, else: row.presence),
      "harness" => row.harness,
      "mark" => with(%{shape: shape, hue: hue} <- row.mark, do: %{shape: shape, hue: hue}),
      "open" => false,
      "pinned" => row.pinned?,
      "pinned_at" => row.pinned_at,
      "created_at" => row.created_at,
      "last_active_at" => row.last_active_at,
      "settled_at" => row.settled_at,
      "snoozed_until" => row.snoozed_until,
      "tuck" => row.tuck
    }
  end
end
