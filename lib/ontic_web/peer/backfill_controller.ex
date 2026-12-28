defmodule OnticWeb.Peer.BackfillController do
  @moduledoc """
  What another of the owner's machines reads of this one for a repo backfill
  (ontic.repo_backfill.peer_routes), behind the operator key
  (`OnticWeb.Peer.PeerAuth`), so an agent's key gets 403.

    * `POST /peer/v1/operator/backfill/sessions` scans this host for the
      sessions of `repo_key` in `domain`
      (`Ontic.Backfill.SessionDiscovery.discover/2`) and answers their
      metadata, never their text. 429 while another scan runs. With no
      `harnesses` it scans Claude alone, as a caller from before BF3
      expects; `harnesses` names any of claude, codex, antigravity and
      grok, and any other name answers 400.
    * `POST /peer/v1/operator/backfill/sessions/fetch` answers one
      session's bytes. It takes only `repo_key`, `profile`, `session_id`,
      `domain` and an optional `harness` (Claude when left out), never a
      path, and serves only a file the discovery matcher lists for that
      repo (`SessionDiscovery.locate/2`), else 404.
      It reads the file's size once, refuses one over 512 MiB with 413,
      and sends the bytes up to that size cut at the last newline, so a
      session still being written arrives as whole JSONL lines. The
      `x-ontic-sha256` header is the digest of exactly the bytes sent.
      With `offset` (an integer, or its digits) and `prefix_sha256` it
      sends only a grown session's new part: the file's bytes before
      `offset` must hash to `prefix_sha256`, the 512 MiB cap counts the
      part alone, and the header is the part's digest. It answers 409
      with `reason` `changed` when the earlier bytes differ and
      `nothing_new` when no whole line follows `offset`, never 404, which
      tells a caller the session is gone or the machine needs an update.
      The snapshot advertises this as `backfill_tail`.

  Both refuse with 403 a domain the calling machine's peers.json entry
  does not allow (`peer_domains`). A machine with one domain hears of a
  repository of the other one that it is not on this host.
  """
  use OnticWeb, :controller

  alias Ontic.Backfill.{SessionDiscovery, Tail}
  alias Ontic.Domains
  alias OnticWeb.Peer.Scope

  @fetch_keys ~w(repo_key profile session_id domain harness offset prefix_sha256)
  @harness_error "Send harnesses from claude, codex, antigravity and grok."

  def sessions(conn, params) do
    with {:ok, domain} <- domain(conn, params),
         {:ok, harnesses} <- harnesses(conn, params) do
      case discover(conn, params["repo_key"], domain, harnesses) do
        {:ok, result} ->
          json(conn, result |> shown(Scope.one(conn)) |> SessionDiscovery.to_json())

        {:error, :busy} ->
          refuse(conn, 429, "Another scan is running on this machine. Try again in a moment.")
      end
    end
  end

  # A link with one domain hears of a repository of the other one what it hears of none.
  defp discover(conn, key, domain, harnesses) do
    params = %{repo_key: key, workdir: nil, domain: domain}

    if Scope.repository?(conn, key) do
      with {:ok, %{status: :domain_mismatch}} = other <-
             SessionDiscovery.discover(params, harnesses: harnesses),
           do: if(Scope.one(conn), do: {:ok, SessionDiscovery.absent(key)}, else: other)
    else
      {:ok, SessionDiscovery.absent(key)}
    end
  end

  # A work scan also lists what a personal login did in the repository, which names that login.
  defp shown(result, only) do
    Map.update!(result, :sessions, fn sessions ->
      Enum.filter(sessions, &Domains.shown?(only, {&1.harness, &1.profile}))
    end)
  end

  def fetch(conn, params) do
    extra = params |> Map.keys() |> Enum.reject(&(&1 in @fetch_keys))

    with :ok <- only_keys(conn, extra),
         {:ok, domain} <- domain(conn, params),
         {:ok, harness} <- harness(conn, params["harness"] || "claude"),
         {:ok, from} <- tail(conn, params),
         {:ok, %{path: path}} <- locate(conn, params, domain, harness),
         {:ok, size} <- size(conn, path, from),
         :ok <- prefix(conn, path, from),
         {:ok, length, sha} <- Tail.whole_lines(path, elem(from, 0), size),
         :ok <- some(conn, from, length) do
      conn
      |> put_resp_content_type("application/x-ndjson", nil)
      |> put_resp_header("x-ontic-sha256", sha)
      |> send_file(200, path, elem(from, 0), length)
    else
      %Plug.Conn{} = conn -> conn
      {:error, _why} -> refuse(conn, 404, "That session is gone.")
    end
  end

  # Where the bytes sent start: `{0, nil}` for the whole file, or the
  # offset of a grown session's new part with the prefix's digest.
  defp tail(conn, params) do
    case {params["offset"], params["prefix_sha256"]} do
      {nil, nil} ->
        {:ok, {0, nil}}

      {offset, sha} when is_binary(sha) ->
        case offset(offset) do
          n when is_integer(n) and n > 0 -> {:ok, {n, sha}}
          _ -> refuse(conn, 400, "Send offset as a positive byte offset.")
        end

      _ ->
        refuse(conn, 400, "Send offset with prefix_sha256.")
    end
  end

  defp offset(n) when is_integer(n), do: n

  defp offset(text) when is_binary(text) do
    case Integer.parse(text) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp offset(_other), do: nil

  defp prefix(_conn, _path, {0, nil}), do: :ok

  defp prefix(conn, path, {offset, sha}) do
    case Tail.check_prefix(path, offset, sha) do
      :ok -> :ok
      {:error, :changed} -> conflict(conn, :changed)
    end
  end

  defp some(_conn, {0, nil}, _length), do: :ok
  defp some(_conn, _from, length) when length > 0, do: :ok
  defp some(conn, _from, _length), do: conflict(conn, :nothing_new)

  defp conflict(conn, reason) do
    conn
    |> put_status(409)
    |> json(%{error: Tail.message(reason), reason: Atom.to_string(reason)})
  end

  defp only_keys(_conn, []), do: :ok

  defp only_keys(conn, extra),
    do:
      refuse(
        conn,
        400,
        "This route takes only #{Enum.join(@fetch_keys, ", ")}, not #{Enum.join(extra, ", ")}."
      )

  defp domain(conn, params) do
    domain =
      case params["domain"] do
        "work" -> :work
        "personal" -> :personal
        _ -> nil
      end

    cond do
      domain == nil -> refuse(conn, 400, "Send domain: work or personal.")
      domain in (conn.assigns[:peer_domains] || []) -> {:ok, domain}
      true -> refuse(conn, 403, "This machine does not share #{domain} sessions with yours.")
    end
  end

  # No `harnesses` is a caller from before BF3, which reads Claude alone.
  defp harnesses(_conn, %{"harnesses" => nil}), do: {:ok, [:claude]}
  defp harnesses(_conn, params) when not is_map_key(params, "harnesses"), do: {:ok, [:claude]}

  defp harnesses(conn, %{"harnesses" => [_ | _] = names}) do
    Enum.reduce_while(names, {:ok, []}, fn name, {:ok, acc} ->
      case harness(conn, name) do
        {:ok, harness} -> {:cont, {:ok, acc ++ [harness]}}
        %Plug.Conn{} = refused -> {:halt, refused}
      end
    end)
    |> case do
      {:ok, harnesses} -> {:ok, Enum.uniq(harnesses)}
      refused -> refused
    end
  end

  defp harnesses(conn, _params), do: refuse(conn, 400, @harness_error)

  defp harness(conn, name) do
    case Ontic.Archive.harness(if is_binary(name), do: name) do
      nil -> refuse(conn, 400, @harness_error)
      harness -> {:ok, harness}
    end
  end

  defp locate(conn, params, domain, harness) do
    with true <- Scope.repository?(conn, params["repo_key"]),
         {:ok, found} <-
           SessionDiscovery.locate(%{repo_key: params["repo_key"], domain: domain}, %{
             harness: harness,
             profile: params["profile"],
             session_id: params["session_id"]
           }),
         true <- Domains.shown?(Scope.one(conn), {harness, params["profile"]}) do
      {:ok, found}
    else
      _not_found -> refuse(conn, 404, "No session of that repo has that id here.")
    end
  end

  # The cap counts the bytes sent: the whole file, or a new part alone.
  defp size(conn, path, {from, _sha}) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular, size: size}} when size < from ->
        conflict(conn, :changed)

      {:ok, %File.Stat{type: :regular, size: size}} ->
        if size - from > SessionDiscovery.size_cap(),
          do: refuse(conn, 413, "That session is over 512 MB, so it was not sent."),
          else: {:ok, size}

      _ ->
        refuse(conn, 404, "That session is gone.")
    end
  end

  defp refuse(conn, status, reason) do
    conn
    |> put_status(status)
    |> json(%{error: reason})
  end
end
