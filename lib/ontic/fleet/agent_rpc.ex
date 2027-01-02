defmodule Ontic.Fleet.AgentRpc do
  @moduledoc """
  An agent's call to another of the owner's machines (ontic.tools.remote_workers):
  one request to its `/peer/v1/agent` routes, sent with this machine's
  agent key for one domain, `peers/<peer>.agent_work.key` or
  `peers/<peer>.agent_personal.key` under the config directory.

  When a live persistent SSH tunnel socket for `peer` already exists under
  `Ontic.Fleet.Transport.SshTunnel.socket_dir/0`, `AgentRpc` reuses that
  forward directly with this machine's agent key (never the operator key,
  and never touching the fleet store or live peer processes). If no live
  socket is available or connecting fails before bytes are sent, a read goes over
  the event stream the peer holds open here, when it does (`Ontic.Fleet.Line`). Else it
  opens an isolated ephemeral channel through `Ontic.Fleet.Transport`
  for the single request and closes it afterward. For a peer that only connects to
  this machine (`Ontic.Instances.connects?/1`) no channel is opened.

  The request names this machine in `x-ontic-peer`, and the calling agent
  and session in `x-ontic-agent` and `x-ontic-session`, which the other
  machine keeps as provenance only. What the call may do there comes from
  the key alone.
  """

  alias Ontic.Fleet.{Answer, Line, Served, SshWords, WholeAnswer}
  alias Ontic.Messages.{Chief, ToOperator}

  @scopes %{work: :agent_work, personal: :agent_personal}
  @receive_ms to_timeout(minute: 2)
  @probe_ms 200

  @type domain :: :work | :personal
  @type from :: %{agent: String.t(), session_id: String.t()}

  @doc """
  The peer `name` from peers.json, when it is on or connects to this machine by itself, or
  why there is none. Its domains are those that agents have on both sides
  (`Ontic.Fleet.Served`).
  """
  @spec peer(String.t()) :: {:ok, map()} | {:error, String.t()}
  def peer(name) do
    case Ontic.Instances.read_peers() do
      {:ok, %{peers: peers}} ->
        case Enum.find(peers, &(&1.name == name)) do
          %{enabled: true} = peer ->
            shared(peer)

          %{} = peer ->
            if Ontic.Instances.connects?(peer),
              do: shared(peer),
              else: {:error, "#{name} is turned off in peers.json on this machine."}

          nil ->
            {:error, no_peer(name, peers)}
        end

      {:error, why} ->
        {:error, "This machine's peers.json #{why}."}
    end
  end

  defp shared(peer) do
    case Served.for_agents(peer) do
      %{allowed_domains: []} ->
        {:error,
         "This machine and #{peer.name} share no domain, so no agent gets through. The owner can change it in their links."}

      peer ->
        {:ok, peer}
    end
  end

  defp no_peer(name, []), do: "This machine has no peers, so it cannot reach #{name}."

  defp no_peer(name, peers),
    do:
      "This machine has no peer named #{name}. Its peers: #{Enum.map_join(peers, ", ", & &1.name)}."

  @doc """
  Where this machine keeps its agent key for `peer` and `domain`; the same
  path `Ontic.Fleet.Peer.key_path/2` gives for the agent scopes.
  """
  @spec key_path(String.t(), domain()) :: Path.t()
  def key_path(peer, domain) when is_map_key(@scopes, domain),
    do: Path.join([Ontic.Paths.config_dir(), "peers", "#{peer}.#{@scopes[domain]}.key"])

  @doc """
  The domains `peer` shares with this machine that have no agent key here, so no agent
  gets through in them. None for a machine that is switched off.
  """
  @spec missing_keys(map()) :: [domain()]
  def missing_keys(peer) do
    if peer.enabled or Ontic.Instances.connects?(peer),
      do: Enum.filter(peer.allowed_domains, &match?({:error, _why}, read_key(peer.name, &1))),
      else: []
  end

  @doc """
  Sends one request to `peer` with the `domain` agent key: `method` `:get`
  or `:post`, `path` under `/peer/v1/agent`, and `params` as the query of a
  GET or the JSON body of a POST. `from` holds the calling agent's ref and
  session id.

  Answers the decoded JSON of a 2xx answer, `{:cross_domain, domain}` when
  the peer says the worker sits in the other domain, or `{:error, why}`,
  which for a 404 says the peer runs an Ontic without that route yet.

  With `open_only: true` it uses only a connection that is open already, either way, and
  waits at most `receive_ms`. Then `{:error, :offline}` means that none is open,
  `{:error, :late}` that no answer came in time and `{:error, :outdated}` that the peer runs
  an Ontic without that request. Any other refusal stays a sentence.
  """
  @spec request(map(), domain(), :get | :post, String.t(), map(), from(), keyword()) ::
          {:ok, map()}
          | {:cross_domain, domain()}
          | {:error, String.t() | :offline | :late | :outdated}
  def request(peer, domain, method, path, params, from, opts \\ []) do
    if opts[:open_only] do
      wait_ms = opts[:receive_ms] || receive_ms()

      case over_open(peer, domain, method, path, params, from, wait_ms) do
        {:closed, :no_question} -> {:error, :outdated}
        {:closed, why} -> {:error, why}
        {:ok, {:error, %{reason: :timeout}}} -> {:error, :late}
        {:ok, {:error, _dropped}} -> {:error, :offline}
        {:ok, {:ok, %Req.Response{status: 404}}} -> {:error, :outdated}
        {:ok, response} -> answer(response, peer.name, domain, method)
      end
    else
      with {:unsure, why} <- ask(peer, domain, method, path, params, from), do: {:error, why}
    end
  end

  @doc """
  `request/6` for a call that must not run twice. It answers `{:unsure, why}`
  when the request may have reached the peer and no answer came back.
  """
  @spec ask(map(), domain(), :get | :post, String.t(), map(), from()) ::
          {:ok, map()}
          | {:cross_domain, domain()}
          | {:error, String.t()}
          | {:unsure, String.t()}
  def ask(peer, domain, method, path, params, from) do
    with {:ok, response} <- call(peer, domain, method, path, params, from),
         {:error, why} <- answer(response, peer.name, domain, method),
         do: {if(unsure?(response), do: :unsure, else: :error), why}
  end

  # The peer may have done the work before it failed, answered too much or the link dropped.
  defp unsure?({:ok, %Req.Response{status: status} = response}),
    do: status >= 500 or status in 200..299 or WholeAnswer.too_long?(response)

  defp unsure?(response), do: not connect_refused?(response)

  @doc """
  Hands one message to an agent on `peer` (ontic.tools.remote_messages):
  `POST /peer/v1/agent/messages/deliver` with the `domain` agent key,
  `message` as `Ontic.Fleet.Outbox.wire/1` writes it.

  Answers the session it reached and its name there, `{:cross_domain,
  domain, target_name}` when the recipient sits in the other domain,
  `{:refused, why}` when the peer will never take it, or `{:error, why}`
  when it could not be asked and a later try may reach it.
  """
  @spec deliver_message(map(), domain(), map(), %{agent: String.t(), session_id: String.t()}) ::
          {:ok, map()}
          | {:cross_domain, domain(), String.t() | nil}
          | {:refused, String.t()}
          | {:error, String.t()}
  def deliver_message(peer, domain, message, from) do
    # The two that an older Ontic may not know, with what the sender reads then.
    {path, outdated} =
      case message do
        %{"from_chief" => true} -> {"/messages/from-chief", Chief.outdated(peer.name)}
        %{"to_operator" => true} -> {"/messages/to-operator", ToOperator.outdated(peer.name)}
        _plain -> {"/messages/deliver", nil}
      end

    with {:ok, response} <- call(peer, domain, :post, path, message, from) do
      case response do
        {:ok, %Req.Response{status: 404}} when outdated != nil ->
          {:refused, outdated}

        {:ok, %Req.Response{status: 409, body: %{"domain" => d} = body}}
        when d in ["work", "personal"] ->
          {:cross_domain, String.to_existing_atom(d), body["target_name"]}

        # It takes a call that it does not know for a start, which its owner can have forbidden.
        {:ok, %Req.Response{status: 422, body: %{"error" => why}}} when is_binary(why) ->
          if outdated && why =~ " start work there.",
            do: {:refused, outdated},
            else: {:refused, Answer.named(why, peer.name)}

        other ->
          answer(other, peer.name, domain, :post)
      end
    else
      {_error_or_unsure, why} -> {:error, why}
    end
  end

  @doc """
  Hands `peer` the `piece` of `file` at `offset`, for the message in `row`
  (ontic.tools.message_files): `POST /peer/v1/agent/messages/file` with the agent key of
  the row's domain. Answers how many bytes of the file it has now, `{:refused, why}` when it
  will never take it, or why it could not be asked.
  """
  @spec send_file_piece(map(), Ontic.Fleet.Outbox.t(), map(), non_neg_integer(), binary()) ::
          {:ok, non_neg_integer()} | {:error, String.t() | {:refused, String.t()}}
  def send_file_piece(peer, row, file, offset, piece) do
    params =
      Map.merge(file, %{
        "message_id" => row.message_id,
        "offset" => offset,
        "data" => Base.encode64(piece)
      })

    from = %{agent: "agent", session_id: row.sender_session_id}

    with {:ok, response} <- call(peer, row.sender_domain, :post, "/messages/file", params, from) do
      case response do
        {:ok, %Req.Response{status: 200, body: %{"have" => have}}} when is_integer(have) ->
          {:ok, have}

        {:ok, %Req.Response{status: 404}} ->
          {:error,
           {:refused, "#{peer.name} runs an Ontic that takes no files yet. Update it there."}}

        {:ok, %Req.Response{status: 422, body: %{"error" => why}}} when is_binary(why) ->
          {:error, {:refused, Answer.named(why, peer.name)}}

        other ->
          with {:ok, _unread} <- answer(other, peer.name, row.sender_domain, :post),
               do: {:error, "#{peer.name} gave no answer that Ontic could read."}
      end
    else
      {_error_or_unsure, why} -> {:error, why}
    end
  end

  defp call(peer, domain, method, path, params, from) do
    with {:closed, why} <- over_open(peer, domain, method, path, params, from, receive_ms()) do
      if Ontic.Instances.connects?(peer),
        do: {:error, cannot_connect(peer.name, why)},
        else: over_new(peer, domain, method, path, params, from)
    end
  end

  defp over_new(peer, domain, method, path, params, from) do
    with {:ok, key} <- read_key(peer.name, domain),
         do: run_isolated(Ontic.Fleet.Transport.impl(), peer, key, method, path, params, from)
  end

  defp cannot_connect(name, :offline),
    do:
      "#{name} is not connected now, and this machine cannot open a connection to it. " <>
        "A message waits until #{name} fetches it."

  defp cannot_connect(name, :outdated),
    do: "#{name} runs an Ontic that cannot answer over the connection it opened. Update it there."

  defp cannot_connect(name, :no_question),
    do:
      "This machine cannot open a connection to #{name}, so that does not work from here. " <>
        "Send a message instead. #{name} fetches it."

  # What is open already: this machine's tunnel, else the stream the peer holds open here.
  defp over_open(peer, domain, method, path, params, from, wait_ms) do
    with :closed <- over_socket(peer, domain, method, path, params, from, wait_ms),
         do: over_line(peer.name, domain, Line.question(method, path, params), wait_ms)
  end

  # Reuse an already-open persistent SSH tunnel Unix socket for `peer` when
  # available so agent RPCs don't spawn a new SSH handshake per call.
  # Auth still uses only the caller's domain agent key. Closed when no live
  # socket exists or connect fails before sending.
  defp over_socket(peer, domain, method, path, params, from, wait_ms) do
    transport = Ontic.Fleet.Transport.impl()

    with {:ok, key} <- read_key(peer.name, domain),
         {:ok, socket} <- find_live_socket(transport, peer) do
      response =
        transport
        |> req(peer.name, %{socket: socket}, key, from, wait_ms)
        |> send_request(method, "/peer/v1/agent" <> path, params)

      if connect_refused?(response), do: :closed, else: {:ok, response}
    else
      _no_key_or_socket -> :closed
    end
  end

  defp over_line(_name, _domain, nil, _wait_ms), do: {:closed, :no_question}

  defp over_line(name, domain, question, wait_ms) do
    case Line.ask(name, domain, question, wait_ms) do
      {:ok, status, body} -> {:ok, {:ok, %Req.Response{status: status, body: body}}}
      {:error, :late} -> {:ok, {:error, %Req.TransportError{reason: :timeout}}}
      {:error, why} -> {:closed, why}
    end
  end

  defp find_live_socket(Ontic.Fleet.Transport.SshTunnel, %{name: name, ssh_target: target})
       when is_binary(name) and is_binary(target) do
    dir = socket_dir()
    expected_uid = current_uid()

    with {:ok, %File.Stat{type: :directory, uid: ^expected_uid}} <- File.lstat(dir),
         {:ok, entries} <- File.ls(dir) do
      prefix = "p-#{peer_hash(name, target)}-"

      entries
      |> Enum.filter(&(String.starts_with?(&1, prefix) and String.ends_with?(&1, ".sock")))
      |> Enum.map(&Path.join(dir, &1))
      |> Enum.flat_map(fn socket ->
        case File.lstat(socket) do
          {:ok, %File.Stat{type: :other, uid: ^expected_uid, mtime: mtime}} ->
            [{mtime, socket}]

          _other ->
            []
        end
      end)
      |> Enum.sort_by(fn {mtime, socket} -> {mtime, socket} end, :desc)
      |> Enum.find_value(:none, fn {_mtime, socket} ->
        if socket_listening?(socket), do: {:ok, socket}
      end)
    else
      _unavailable -> :none
    end
  end

  defp find_live_socket(_transport, _peer), do: :none

  defp peer_hash(name, target) do
    :crypto.hash(:sha256, name <> "\0" <> target)
    |> Base.encode16(case: :lower)
    |> binary_part(0, 8)
  end

  defp socket_dir do
    Keyword.get(Ontic.Env.get(Ontic.Fleet, []), :agent_rpc_socket_dir) ||
      Ontic.Fleet.Transport.SshTunnel.socket_dir()
  end

  defp current_uid do
    "/tmp/ontic-" <> uid = Ontic.Fleet.Transport.SshTunnel.socket_dir()
    String.to_integer(uid)
  end

  defp socket_listening?(socket) do
    case :gen_tcp.connect(
           {:local, String.to_charlist(socket)},
           0,
           [:binary, active: false],
           @probe_ms
         ) do
      {:ok, sock} ->
        :gen_tcp.close(sock)
        true

      {:error, _reason} ->
        false
    end
  end

  defp connect_refused?({:error, %{reason: reason}}) when reason in [:econnrefused, :enoent],
    do: true

  defp connect_refused?(_other), do: false

  # Run the ephemeral SSH tunnel and HTTP request inside an isolated process
  # guarded against caller death, so killing the caller closes the tunnel and
  # stray transport :stderr/:DOWN messages never pollute the caller's mailbox.
  defp run_isolated(transport, peer, key, method, path, params, from) do
    caller = self()
    ref = make_ref()
    test_callers = Ontic.Env.test_callers()
    timeout = receive_ms() + 15_000

    {runner, mon} =
      spawn_monitor(fn ->
        Ontic.Env.adopt_callers(test_callers)

        result =
          with {:ok, handle} <- open(transport, peer) do
            guard = spawn_tunnel_guard(caller, self(), transport, handle, test_callers)

            try do
              response =
                transport
                |> req(peer.name, handle, key, from, receive_ms())
                |> send_request(method, "/peer/v1/agent" <> path, params)

              {:ok, response}
            after
              send(guard, :done)
              transport.close(handle)
            end
          end

        send(caller, {:agent_rpc_result, ref, result})
      end)

    receive do
      {:agent_rpc_result, ^ref, result} ->
        Process.demonitor(mon, [:flush])
        result

      {:DOWN, ^mon, :process, ^runner, reason} ->
        {:unsure, Ontic.Reason.unreachable(peer.name, reason)}
    after
      timeout ->
        Process.demonitor(mon, [:flush])
        Process.exit(runner, :kill)
        {:unsure, "Ontic timed out reaching #{peer.name}."}
    end
  end

  defp spawn_tunnel_guard(caller, runner, transport, handle, test_callers) do
    spawn(fn ->
      Ontic.Env.adopt_callers(test_callers)
      caller_mon = Process.monitor(caller)
      runner_mon = Process.monitor(runner)

      receive do
        :done ->
          :ok

        {:DOWN, ^caller_mon, :process, ^caller, _reason} ->
          _ = safe_close(transport, handle)
          Process.exit(runner, :kill)

        {:DOWN, ^runner_mon, :process, ^runner, _reason} ->
          _ = safe_close(transport, handle)
      end

      Process.demonitor(caller_mon, [:flush])
      Process.demonitor(runner_mon, [:flush])
    end)
  end

  defp safe_close(transport, handle) do
    transport.close(handle)
  catch
    _kind, _reason -> :ok
  end

  defp receive_ms do
    Keyword.get(Ontic.Env.get(Ontic.Fleet, []), :rpc_receive_ms, @receive_ms)
  end

  defp read_key(name, domain) do
    with {:ok, text} <- File.read(key_path(name, domain)),
         key when key != "" <- String.trim(text) do
      {:ok, key}
    else
      _missing -> {:error, no_key(name, domain)}
    end
  end

  # An agent key comes from the shared key the owner saves on both machines, so one
  # machine alone cannot make it (ontic.platform.peer_links).
  defp no_key(name, domain) do
    "This machine has no #{domain} agent key for #{name} yet. Nothing was sent. " <>
      "Ask #{Ontic.Identity.display_name()} to open #{name} in Settings, Instances, press Change this link " <>
      "and save a new shared key, then save the same key on #{name} in its link to #{Ontic.Instances.name()}."
  end

  defp open(transport, peer) do
    case transport.open(peer, :once) do
      {:ok, handle} ->
        {:ok, handle}

      {:error, _kind, why} ->
        {:error, "Ontic could not reach #{peer.name}: #{SshWords.words(why, peer.name)}"}
    end
  end

  defp req(transport, name, handle, key, from, wait_ms) do
    [
      base_url: "http://127.0.0.1",
      retry: false,
      compressed: true,
      # Only once it is unpacked (`decoded/1`).
      decode_body: false,
      headers: [
        {"authorization", "Bearer " <> key},
        {"x-ontic-peer", Ontic.Instances.name()},
        {"x-ontic-agent", from.agent},
        {"x-ontic-session", from.session_id}
        | Served.headers(name)
      ]
    ]
    |> Keyword.merge(transport.req_options(handle, :rpc))
    |> Keyword.put(:receive_timeout, wait_ms)
    |> Keyword.merge(Ontic.Env.get(:req_options, []))
    |> Req.new()
    |> WholeAnswer.limit(name)
    |> Req.Request.append_response_steps(ontic_json: &decoded/1)
    |> Answer.to(name)
  end

  defp decoded({req, %{body: ""} = response}), do: {req, response}

  defp decoded({req, %{body: body} = response}) do
    with ["application/json" <> _ | _] <- Req.Response.get_header(response, "content-type"),
         {:ok, json} <- Jason.decode(body) do
      {req, %{response | body: json}}
    else
      {:error, unreadable} -> {req, unreadable}
      _no_json -> {req, response}
    end
  end

  defp send_request(req, :get, url, params), do: Req.get(req, url: url, params: params)
  defp send_request(req, :post, url, params), do: Req.post(req, url: url, json: params)

  defp answer({:ok, %Req.Response{status: status, body: %{} = body}}, _name, _domain, _method)
       when status in 200..299,
       do: {:ok, body}

  defp answer({:ok, %Req.Response{status: 409, body: %{"domain" => d}}}, _name, _domain, _method)
       when d in ["work", "personal"],
       do: {:cross_domain, String.to_existing_atom(d)}

  defp answer({:ok, %Req.Response{status: status}}, name, domain, _method)
       when status in [401, 403],
       do: {:error, "#{name} refused this machine's #{domain} agent key."}

  # Every agent route answers 409 or 422 when it refuses, so a 404 means
  # the other machine runs an Ontic older than the route.
  defp answer({:ok, %Req.Response{status: 404}}, name, _domain, _method),
    do: {:error, "#{name} runs an Ontic without that request yet. Update it there."}

  defp answer({:ok, %Req.Response{body: %{"error" => why}}}, name, _domain, _method)
       when is_binary(why),
       do: {:error, Answer.named(why, name)}

  defp answer({:ok, %Req.Response{status: status}}, name, _domain, method),
    do: {:error, Answer.words(status, name, method != :get)}

  defp answer({:error, exception}, name, _domain, _method),
    do: {:error, Ontic.Reason.unreachable(name, exception)}
end
