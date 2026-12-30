defmodule OnticWeb.Peer.FactsController do
  @moduledoc """
  What a linked machine asks here to keep the facts of a shared project the same on both
  (ontic.platform.fact_sync), behind the operator key. That machine runs, this one answers.

  Every route is a POST and names a project by its identity
  (`Ontic.Fleet.FactSync.Match`), never by an id:

    * `compare` takes `projects`, each with the digest over all its facts there, and answers in
      the same order the digest here, or the reason why nothing travels. Both add how many
      facts stay home there and here (`held`). `settled` is the last pair of digests that a
      run could not bring together. The answer also names the `domains` shared here, which a
      run asks for first, with no project.
    * `digests` answers the 256 digests of a project.
    * `ids` answers the mark of each fact in `buckets`, by its id.
    * `fetch` answers the facts of `ids`, up to 4 MB. `later` holds the ids that did not fit,
      `held` counts what stays here.
    * `push` takes facts and says how many were new or changed.
    * `things` takes all merges of two things of a project there, and answers those here after it
      joined the two. `compare` names the digest over them as `things`, when the asking machine
      does, and does here what they say once the facts of both are the same.

  Each request checks again that the link has the project's domain and that the machine may ask
  here. A project of a domain it does not have reads as one that is not here. `compare` answers
  409 while this machine runs with that one itself, and `push` while this machine writes its
  backup before the first facts.
  """
  use OnticWeb, :controller

  alias Ontic.Fleet.FactSync
  alias Ontic.Fleet.FactSync.{Exchange, Match}
  alias Ontic.Ontology.Sync
  alias Ontic.Ontology.Sync.Things

  @most_ids 500
  @most_projects 1_000
  @answer_bytes 4_000_000

  plug :shared

  def compare(conn, %{"projects" => projects})
      when is_list(projects) and length(projects) <= @most_projects do
    if FactSync.busy_with?(conn.assigns.peer_name) do
      refuse(conn, 409, "This machine is comparing facts with yours already.")
    else
      here = Match.here(conn.assigns.fact_domains)
      answers = Enum.map(projects, &compared(&1, here, conn.assigns.peer_name))

      # One that differs says nothing yet. The run goes on, and its last look finds it equal.
      found =
        for {%{id: id}, said, _answer} <- answers, said != :differs, into: %{}, do: {id, said}

      if found != %{}, do: FactSync.heard(conn.assigns.peer_name, found)
      json(conn, %{domains: conn.assigns.fact_domains, projects: Enum.map(answers, &elem(&1, 2))})
    end
  end

  def compare(conn, _params), do: refuse(conn, 422, "Send projects.")

  def digests(conn, params) do
    with_project(conn, params, fn project ->
      json(conn, %{digests: Sync.digests(project, conn.assigns.peer_name)})
    end)
  end

  def ids(conn, %{"buckets" => buckets} = params) when is_list(buckets) do
    if Enum.all?(buckets, &(&1 in 0..255)) do
      with_project(conn, params, fn project ->
        json(conn, %{ids: Sync.ids(project, buckets, conn.assigns.peer_name)})
      end)
    else
      refuse(conn, 422, "Send buckets from 0 to 255.")
    end
  end

  def ids(conn, _params), do: refuse(conn, 422, "Send buckets from 0 to 255.")

  def fetch(conn, %{"ids" => ids} = params) when is_list(ids) and length(ids) <= @most_ids do
    if Enum.all?(ids, &match?({:ok, _uuid}, Ecto.UUID.cast(&1))) do
      with_project(conn, params, fn project ->
        %{rows: rows, held: held} = Sync.export(project, ids)

        {now, later} =
          case Exchange.by_bytes(rows, @answer_bytes) do
            [] -> {[], []}
            [now | _more] -> {now, rows |> Enum.drop(length(now)) |> Enum.map(& &1["id"])}
          end

        json(conn, %{rows: now, later: later, held: if(later == [], do: held, else: %{})})
      end)
    else
      refuse(conn, 422, "Send ids of facts.")
    end
  end

  def fetch(conn, _params), do: refuse(conn, 422, "Send at most #{@most_ids} ids of facts.")

  def push(conn, %{"rows" => rows} = params) when is_list(rows) and length(rows) <= @most_ids do
    with_project(conn, params, fn project ->
      with :ready <- FactSync.backup(),
           {:ok, counts} <- Sync.import(project, conn.assigns.peer_name, rows) do
        json(conn, Map.take(counts, [:new, :changed, :refused]))
      else
        :busy ->
          refuse(conn, 409, "This machine writes a backup before it takes in its first facts.")

        :failed ->
          refuse(conn, 503, "This machine could not write a backup, so it takes in no facts yet.")

        {:error, why} ->
          refuse(conn, 422, why)
      end
    end)
  end

  def push(conn, _params), do: refuse(conn, 422, "Send at most #{@most_ids} facts.")

  def things(conn, %{"things" => things} = params) when is_list(things) do
    with_project(conn, params, fn project ->
      with :ready <- FactSync.backup(),
           :ok <- Things.take(project, things) do
        json(conn, %{things: Things.states(project)})
      else
        :busy ->
          refuse(conn, 409, "This machine writes a backup before it takes in its first facts.")

        :failed ->
          refuse(conn, 503, "This machine could not write a backup, so it takes in no facts yet.")

        {:error, why} ->
          refuse(conn, 422, why)
      end
    end)
  end

  def things(conn, _params), do: refuse(conn, 422, "Send merges.")

  defp shared(conn, _opts) do
    name = conn.assigns.peer_name
    domains = Enum.filter(FactSync.domains(name), &(&1 in conn.assigns.peer_domains))

    cond do
      not FactSync.on?() ->
        conn |> refuse(404, "This machine does not keep facts up to date.") |> halt()

      domains == [] ->
        conn |> refuse(403, "This machine shares no facts with yours.") |> halt()

      true ->
        assign(conn, :fact_domains, domains)
    end
  end

  defp compared(sent, here, name) do
    case Match.find(sent, here) do
      {:ok, %{project: project} = entry} ->
        with :ok <- Match.own(entry, here) do
          digest = FactSync.digest(project, name)
          held = FactSync.at_home(project, name)
          all = FactSync.held(held, counts(sent["held"]))

          said =
            cond do
              digest == sent["digest"] -> {:same, all}
              sent["settled"] == [sent["digest"], digest] -> {:held, all}
              true -> :differs
            end

          things = Things.digest(project)
          if said != :differs and sent["things"] == things, do: Things.settle(project)
          {project, said, %{digest: digest, held: held, things: things}}
        else
          {:error, why} -> {project, why, %{reason: why}}
        end

      {:error, why} ->
        {nil, why, %{reason: why}}
    end
  end

  defp counts(%{} = held),
    do:
      for(
        {reason, count} when is_integer(count) and count >= 0 <- held,
        into: %{},
        do: {reason, count}
      )

  defp counts(_none), do: %{}

  defp with_project(conn, params, fun) do
    here = Match.here(conn.assigns.fact_domains)

    with {:ok, entry} <- Match.find(params["project"], here),
         :ok <- Match.own(entry, here) do
      fun.(entry.project)
    else
      {:error, _why} -> refuse(conn, 404, "That project is not shared with your machine.")
    end
  end

  defp refuse(conn, status, why), do: conn |> put_status(status) |> json(%{error: why})
end
