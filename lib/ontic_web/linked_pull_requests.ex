defmodule OnticWeb.LinkedPullRequests do
  @moduledoc """
  What outsiders wrote on the pull requests of linked machines: titles, branches and the names of
  failed checks (ontic.web.shell.req.linked_pull_requests).

  An agent reads the snapshots, so none of it is in one. /prs alone asks for it, and only the
  owner's key gets an answer. `OnticWeb.Peer.PullRequestsController` answers with `answer/1`, in the
  domains the link serves. `read/1` asks from the other side, and `OnticWeb.PrWatchView.load_board/4`
  takes what it said.
  """
  alias Ontic.Fleet.Remote
  alias Ontic.PrWatcher
  alias Ontic.PrWatcher.Watch
  alias OnticWeb.{DomainFocus, LinkedAsk, PrWatchView}
  alias OnticWeb.Peer.Scope

  @path "/peer/v1/operator/pr_watches"
  @what "pull request titles and failed checks"
  @states Map.new(Ecto.Enum.values(Watch, :checks_state), &{to_string(&1), &1})

  @typedoc "What one watch there tells, with `details` and `failed` as `details` of a watch here."
  @type said :: %{
          details: map(),
          failed: [map()],
          head_sha: String.t() | nil,
          checks_state: atom(),
          error: String.t() | nil
        }

  ## The machine that answers

  @doc """
  What GitHub and Ontic say of each pull request that a link for `domains` shares. `opened` is its
  one domain when it also gets all of the projects that the owner opened to it.
  """
  @spec answer([:work | :personal], :work | :personal | nil) :: map()
  def answer(domains, opened \\ nil) do
    watches = domains |> Enum.uniq() |> shared()
    others = if opened, do: Scope.opened_watches(PrWatcher.list(), opened), else: []
    %{"pull_requests" => (watches ++ others) |> Enum.uniq_by(& &1.id) |> Enum.map(&json/1)}
  end

  defp shared([]), do: []

  defp shared([only]) do
    watches = PrWatcher.list()
    domain = Scope.watch_domains(watches)
    Enum.filter(watches, &(domain[&1.id] == only))
  end

  defp shared(_both), do: PrWatcher.list()

  defp json(watch) do
    details = PrWatchView.details(watch)

    %{
      "id" => watch.id,
      "title" => details["title"],
      "head_ref" => details["head_ref"],
      "auto_merge" => details["auto_merge"] == true,
      "head_sha" => watch.head_sha,
      "checks_state" => watch.checks_state,
      "failed" =>
        for(
          %{"state" => "failure"} = check <- List.wrap(details["checks"]),
          do: Map.take(check, ~w(name url advisory required))
        ),
      "error" => if(PrWatchView.errored?(watch), do: PrWatchView.pr_error_words(watch))
    }
  end

  ## The machine that asks

  @doc """
  The linked machines whose pull requests show under `focus`, each with a mark that changes when
  there is something new to ask for.
  """
  @spec seen(DomainFocus.focus()) :: %{String.t() => integer()}
  def seen(focus) do
    for %{watches: watches, instance: name, domain: domain, down: false} <- Remote.pr_watches(),
        Remote.in_focus?(domain, focus),
        watch <- watches,
        reduce: %{} do
      seen ->
        now =
          {watch.id, watch.head_sha, watch.checks_state, watch.required_failed, watch.has_error}

        Map.update(seen, name, :erlang.phash2(now), &:erlang.phash2({&1, now}))
    end
  end

  @doc """
  What the machine `name` tells, by the id of the watch here, or why nothing. After `gone` it
  refused, so what it told before has to go too.
  """
  @spec read(String.t()) :: {:ok, %{String.t() => said()}} | {:gone | :error, String.t()}
  def read(name) do
    with %{^name => nil} <- Map.new(LinkedAsk.machines(@what)),
         {:ok, body} <- LinkedAsk.get(name, @path) do
      {:ok,
       for(
         %{"id" => "" <> _ = id} = json <- List.wrap(body["pull_requests"]),
         into: %{},
         do: {Remote.key(name, id), said(json)}
       )}
    else
      %{^name => why} -> {:error, why}
      %{} -> {:error, LinkedAsk.away(name, @what)}
      {:error, {:refused, why}} -> {:gone, "#{name}: #{why}"}
      {:error, why} -> {:error, LinkedAsk.unread(name, why, @what)}
    end
  end

  defp said(json) do
    %{
      details: %{
        "title" => text(json["title"]),
        "head_ref" => text(json["head_ref"]),
        "auto_merge" => json["auto_merge"] == true
      },
      failed:
        for(
          %{"name" => _name} = check <- List.wrap(json["failed"]),
          do: Map.put(check, "state", "failure")
        ),
      head_sha: json["head_sha"],
      checks_state: @states[json["checks_state"]],
      error: text(json["error"])
    }
  end

  defp text(value) when is_binary(value), do: value
  defp text(_none), do: nil
end
