defmodule Ontic.Fleet.SessionPull do
  @moduledoc """
  The calling side of a repo backfill across the owner's machines
  (ontic.repo_backfill.peer_pull): it scans this host and every peer for a
  project's sessions, and pulls one peer session file at a time.

  The protocol stays readable by a mixed fleet. A scan asks a peer for the
  harnesses its snapshot advertises (`backfill_harnesses`), and sends no
  `harnesses` to a peer that advertises none, which then answers its
  Claude sessions alone. A fetch names the session's harness only when it
  is not Claude, so a Claude fetch reads exactly as it did before BF3.

  Both go over a peer's stream channel (`Ontic.Fleet.Peer.stream/1`,
  which waits 45 seconds between chunks), never the 3-second rpc channel
  that carries the owner's approvals, so a long scan or a large file never
  holds a decision.

  `scan/1` answers one row per host, this one first, each with a status:
  `:ok`, `:offline`, `:needs_update` (its snapshot does not advertise
  `backfill_sessions`, or it has no such route), `:domain_excluded` (its
  peers.json entry does not allow the project's domain), `:one_way` (its
  entry says it may not call this machine,
  `Ontic.Instances.may_call_here?/1`, so no backfill here reads what it
  wrote), `:busy`, `:repo_not_on_host`, `:no_remote_key`,
  `:domain_mismatch` or `:error`.

  `fetch/4` streams one session into a staging file, stops past 512 MiB,
  and checks the bytes against the `x-ontic-sha256` the peer sent. For a
  grown session it takes `offset:` and `prefix_sha256:`
  (`Ontic.Backfill.Tail.prefix/2`): a peer that advertises `backfill_tail`
  sends the new part alone, and an older one is sent no unknown key, so
  its fetch reads as before, and the whole file is checked and cut here.
  """
  alias Ontic.Backfill.{SessionDiscovery, Tail}
  alias Ontic.Fleet.{Answer, Peer, Served, Store}
  alias Ontic.Projects.Project

  @type host :: %{
          host: String.t(),
          status: atom(),
          sessions: [map()],
          skipped_ontic_sessions: non_neg_integer(),
          truncated: boolean(),
          notes: [String.t()],
          error: String.t() | nil
        }

  @scan_timeout to_timeout(second: 20)

  @doc "This host's and every peer's sessions of `project`'s repo, this host first."
  @spec scan(Project.t()) :: [host()]
  def scan(%Project{} = project) do
    here = here(project)

    enabled = for(peer <- Store.list(), Store.opens?(peer), do: Served.for_agents(peer))

    peers =
      enabled
      |> Task.async_stream(&peer(&1, project),
        timeout: @scan_timeout,
        on_timeout: :kill_task,
        ordered: true
      )
      |> Enum.zip(enabled)
      |> Enum.map(fn
        {{:ok, row}, _peer} -> row
        {{:exit, _why}, peer} -> row(peer.name, :error, "It took too long to answer.")
      end)

    [here | peers]
  end

  @doc "This host's own sessions of `project`'s repo."
  @spec here(Project.t()) :: host()
  def here(%Project{} = project) do
    params = %{repo_key: project.repo_key, workdir: project.workdir, domain: project.domain}

    case SessionDiscovery.discover(params) do
      {:ok, result} -> Map.put(result, :error, nil)
      {:error, :busy} -> row(Ontic.Instances.name(), :busy, nil)
    end
  end

  defp peer(peer, project) do
    cond do
      project.domain not in peer.allowed_domains ->
        row(peer.name, :domain_excluded, nil)

      not Ontic.Instances.may_call_here?(peer.name) ->
        row(peer.name, :one_way, nil)

      peer.status != :online ->
        row(peer.name, :offline, nil)

      not backfill?(peer) ->
        row(peer.name, :needs_update, nil)

      true ->
        ask(peer.name, project, harnesses(peer))
    end
  end

  @doc """
  The harnesses a peer's last snapshot says its scan serves, from the
  ones this host knows; none for a peer from before BF3.
  """
  @spec harnesses(map()) :: [String.t()]
  def harnesses(%{snapshot: %{"capabilities" => %{"backfill_harnesses" => list}}})
      when is_list(list),
      do: Enum.filter(list, &(Ontic.Archive.harness(&1) != nil))

  def harnesses(_peer), do: []

  @doc "Whether a peer's last snapshot says it serves the backfill routes."
  @spec backfill?(map()) :: boolean()
  def backfill?(%{snapshot: %{"capabilities" => %{"backfill_sessions" => true}}}), do: true
  def backfill?(_peer), do: false

  defp ask(name, project, harnesses) do
    body = %{"repo_key" => project.repo_key, "domain" => Atom.to_string(project.domain)}
    body = if harnesses == [], do: body, else: Map.put(body, "harnesses", harnesses)

    with {:ok, req} <- Peer.stream(name),
         {:ok, %Req.Response{status: 200, body: body}} <-
           Req.post(req, url: "/peer/v1/operator/backfill/sessions", json: body),
         {:ok, %{} = json} <- Jason.decode(body) do
      json
      |> SessionDiscovery.from_json()
      |> Map.merge(%{host: name, error: nil})
      |> Map.update!(:sessions, fn sessions -> Enum.map(sessions, &%{&1 | host: name}) end)
    else
      {:error, :offline} ->
        row(name, :offline, nil)

      {:ok, %Req.Response{status: 404}} ->
        row(name, :needs_update, nil)

      {:ok, %Req.Response{status: 429}} ->
        row(name, :busy, nil)

      {:ok, %Req.Response{status: status, body: body}} ->
        row(name, :error, error_text(name, status, body))

      {:error, %{reason: :timeout}} ->
        row(name, :error, "It took too long to answer.")

      {:error, _why} ->
        row(name, :error, "It answered in a way Ontic could not read.")
    end
  end

  defp row(host, status, error) do
    %{
      host: host,
      status: status,
      sessions: [],
      skipped_ontic_sessions: 0,
      truncated: false,
      notes: [],
      error: error
    }
  end

  @doc "Whether a peer's last snapshot says its fetch sends a grown session's new part."
  @spec tail?(map() | nil) :: boolean()
  def tail?(%{snapshot: %{"capabilities" => %{"backfill_tail" => true}}}), do: true
  def tail?(_peer), do: false

  @doc """
  Pulls `session` (`%{host:, harness:, profile:, session_id:}`) of `project` from
  its peer into `dest`, which must not exist: `{:ok, %{sha256:, size:}}`
  once the bytes match the digest the peer sent, else `{:error, why}` in
  words, with `dest` removed.

  With `offset:` and `prefix_sha256:` it pulls only the whole lines after
  `offset`, once the peer's bytes before it hash to `prefix_sha256`, and
  refuses with `{:error, :changed}` or `{:error, :nothing_new}`
  (`Ontic.Backfill.Tail.message/1`).
  """
  @spec fetch(Project.t(), map(), Path.t(), keyword()) ::
          {:ok, map()} | {:error, String.t() | Tail.refusal()}
  def fetch(%Project{} = project, session, dest, opts \\ []) do
    case {opts[:offset], tail?(Store.get(session.host))} do
      {nil, _tail?} ->
        pull(project, session, dest, %{})

      {offset, true} ->
        pull(project, session, dest, %{
          "offset" => offset,
          "prefix_sha256" => opts[:prefix_sha256]
        })

      {offset, false} ->
        whole = dest <> ".whole"

        try do
          with {:ok, _whole} <- pull(project, session, whole, %{}) do
            case Tail.stage(whole, offset, opts[:prefix_sha256], dest) do
              {:error, why} when why not in [:changed, :nothing_new] ->
                {:error, "Could not stage the new part from #{session.host}."}

              staged ->
                staged
            end
          end
        after
          File.rm(whole)
        end
    end
  end

  defp pull(project, session, dest, extra) do
    body =
      Map.merge(extra, %{
        "repo_key" => project.repo_key,
        "profile" => session.profile,
        "session_id" => session.session_id,
        "domain" => Atom.to_string(project.domain)
      })

    body =
      case Map.get(session, :harness) do
        harness when harness in [nil, :claude] -> body
        harness -> Map.put(body, "harness", Atom.to_string(harness))
      end

    with :ok <- takes_from(session.host),
         {:ok, req} <- offline(Peer.stream(session.host)),
         {:ok, io} <- open(dest) do
      result =
        try do
          req
          |> Req.post(
            url: "/peer/v1/operator/backfill/sessions/fetch",
            json: body,
            into: into(io)
          )
          |> check(session.host)
        after
          :file.close(io)
        end

      if match?({:ok, _}, result), do: result, else: tap(result, fn _ -> File.rm(dest) end)
    end
  end

  defp takes_from(host) do
    if Ontic.Instances.may_call_here?(host),
      do: :ok,
      else: {:error, "This machine takes no sessions from #{host}."}
  end

  defp offline({:ok, req}), do: {:ok, req}
  defp offline({:error, :offline}), do: {:error, "That machine is offline."}

  defp open(dest) do
    File.mkdir_p!(Path.dirname(dest))

    case :file.open(dest, [:write, :raw, :binary, :exclusive]) do
      {:ok, io} -> {:ok, io}
      {:error, why} -> {:error, "Could not stage the file: #{:file.format_error(why)}."}
    end
  end

  # Writes a 200's body to the staging file as it arrives, hashing it and
  # stopping past the cap; any other status keeps its short body to read.
  defp into(io) do
    cap = SessionDiscovery.size_cap()

    fn {:data, data}, {req, resp} ->
      pull = resp.private[:pull] || %{hash: :crypto.hash_init(:sha256), size: 0, error: ""}

      cond do
        resp.status != 200 ->
          {:cont, {req, put(resp, %{pull | error: pull.error <> data})}}

        pull.size + byte_size(data) > cap ->
          {:halt, {req, put(resp, Map.put(pull, :over, true))}}

        true ->
          :ok = :file.write(io, data)

          pull = %{
            pull
            | hash: :crypto.hash_update(pull.hash, data),
              size: pull.size + byte_size(data)
          }

          {:cont, {req, put(resp, pull)}}
      end
    end
  end

  defp put(resp, pull), do: Req.Response.put_private(resp, :pull, pull)

  defp check({:ok, %Req.Response{status: 200} = resp}, host) do
    pull = resp.private[:pull] || %{hash: :crypto.hash_init(:sha256), size: 0}
    sha = pull.hash |> :crypto.hash_final() |> Base.encode16(case: :lower)

    cond do
      pull[:over] ->
        {:error, "The file from #{host} is over 512 MB, so it was not imported."}

      Req.Response.get_header(resp, "x-ontic-sha256") != [sha] ->
        {:error, "The file from #{host} arrived damaged. Import it again."}

      true ->
        {:ok, %{sha256: sha, size: pull.size}}
    end
  end

  defp check({:ok, %Req.Response{status: 404}}, host),
    do: {:error, "#{host} no longer has that session, or needs an update."}

  defp check({:ok, %Req.Response{status: 409} = resp}, host) do
    case Jason.decode((resp.private[:pull] || %{error: ""}).error) do
      {:ok, %{"reason" => "changed"}} -> {:error, :changed}
      {:ok, %{"reason" => "nothing_new"}} -> {:error, :nothing_new}
      _ -> {:error, refusal(resp, host)}
    end
  end

  defp check({:ok, %Req.Response{} = resp}, host), do: {:error, refusal(resp, host)}

  defp check({:error, %{reason: :timeout}}, host),
    do: {:error, "#{host} took too long to send the file."}

  defp check({:error, _why}, host), do: {:error, "#{host} went offline during the transfer."}

  defp refusal(resp, host) do
    body = (resp.private[:pull] || %{error: ""}).error
    text = error_text(host, resp.status, body)
    if String.starts_with?(text, host), do: text, else: "#{host}: #{text}"
  end

  # Both calls only read there.
  defp error_text(host, status, body) do
    case Jason.decode(body || "") do
      {:ok, %{"error" => text}} when is_binary(text) -> Answer.named(text, host)
      _ -> Answer.words(status, host, false)
    end
  end
end
