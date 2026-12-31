defmodule OnticWeb.Peer.WatchFormController do
  @moduledoc """
  `GET /peer/v1/operator/pr_watches/form` - what the Watch PR sheet of the owner's other machine
  offers for this one (ontic.web.threads.req.linked_watch_form): the repositories of the projects
  here and who can wake for the `repo` they picked, the `target` they have among them.

  A link with one domain hears of that domain's repositories and targets alone, by the rules that
  the watch itself is held to (`OperatorController.pr_watch_start/2`). A repository of the other
  domain answers as if none was named.
  """
  use OnticWeb, :controller

  import Ecto.Query, only: [from: 2]

  alias Ontic.{PrWatcher, Repo}
  alias Ontic.PrWatcher.Watch
  alias Ontic.Projects.Shared
  alias Ontic.Threads.Thread
  alias OnticWeb.Components.WatchPrSheet
  alias OnticWeb.Peer.Scope
  alias OnticWeb.PrWatchView

  def show(conn, params) do
    one = Scope.one(conn)
    reach = Scope.wide_reach(conn)
    opened = Scope.opened_repos(reach)
    # The repositories of opened projects are of the other domain, and so is what they wake.
    focus = if MapSet.size(opened) > 0, do: :all, else: one || :all

    repos = for repo <- WatchPrSheet.load_repos(focus), repo?(repo.slug, one, opened), do: repo
    slug = slug(params["repo"], one, opened)

    domain =
      if slug, do: WatchPrSheet.repo_domain_for(slug, repos)

    targets =
      domain
      |> PrWatchView.load_eligible_targets(focus, slug, selected_target: text(params["target"]))
      |> seen(one, reach, slug)

    json(conn, %{
      "repos" =>
        for(
          r <- repos,
          do: %{"slug" => r.slug, "domain" => r.domain, "project" => r.project_name}
        ),
      "targets" => Enum.map(targets, &target_json/1)
    })
  end

  defp repo?(slug, one, opened),
    do: one in [nil, PrWatcher.repo_domain(slug)] or String.downcase(slug) in opened

  defp slug(repo, one, opened) do
    with {:ok, slug, _number} <- PrWatcher.parse_repo(repo),
         true <- repo?(slug, one, opened),
         do: slug,
         else: (_none_or_hidden -> nil)
  end

  defp text(value), do: if(is_binary(value), do: value, else: "")

  # The sheet here also lists what has no domain. A thread with no title goes by its agent, whose
  # own project the link may not see.
  defp seen(targets, nil, _reach, _slug), do: targets

  defp seen(targets, one, reach, slug) do
    watches =
      for %{value: value} = target <- targets do
        [_kind, ref] = String.split(value, ":", parts: 2)
        %Watch{id: value, target_kind: target.target_kind, target_ref: ref, repo_slug: slug || ""}
      end

    domains = Scope.watch_domains(watches)
    opened = if match?({:opened, _only}, reach), do: Scope.opened_watches(watches, one), else: []
    opened = MapSet.new(opened, & &1.id)
    targets = Enum.filter(targets, &(domains[&1.value] == one or &1.value in opened))
    unnamed = unnamed(for(%{value: "thread:" <> id} <- targets, do: id), one)
    for t <- targets, do: if(t.value in unnamed, do: %{t | label: "Thread"}, else: t)
  end

  defp unnamed(threads, one) do
    named =
      Repo.all(
        from t in Thread,
          where: t.id in ^threads and is_nil(t.title) and not is_nil(t.agent_id),
          select: {t.id, t.agent_id}
      )

    hidden = Shared.unnamed(one, Enum.map(named, &elem(&1, 1)))
    for {id, agent} <- named, agent in hidden, into: MapSet.new(), do: "thread:" <> id
  end

  defp target_json(target) do
    [_kind, ref] = String.split(target.value, ":", parts: 2)

    %{
      "kind" => target.target_kind,
      "ref" => ref,
      "name" => target.label,
      "of" => target.kind_label,
      "mark" => mark(target.mark)
    }
  end

  defp mark(%{shape: shape, hue: hue}), do: %{"shape" => shape, "hue" => hue}
  defp mark(_tile), do: nil
end
