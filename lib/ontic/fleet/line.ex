defmodule Ontic.Fleet.Line do
  @moduledoc """
  A question to a linked machine over the event stream it holds open here
  (ontic.platform.open_line). Some machines can be reached from one side only. The side that
  cannot open a connection writes the question on the stream the other one follows
  (`GET /peer/v1/events`), and the other one sends the answer to
  `POST /peer/v1/answers/:id`.

  Its questions are reads and nothing else: `kinds/0` names them all. The owner's pages send
  whole requests over the same stream (`Ontic.Fleet.Transport.Line`). One that asks for events says
  with it what it wants to hear (`Ontic.Events.Linked`). An agent's call becomes one
  through `question/3`. The owner's /tickets asks for the tickets itself
  (`Ontic.Fleet.Tickets`), Cmd+K for what was said (`Ontic.Fleet.Remote.search_messages/4`),
  a card what the machine says of itself (`Ontic.Fleet.Asked`), and no agent's call does. The
  machine that answers checks the question as its own agent routes would, since none of its keys
  was shown: the link is on, agents of the asking machine may ask here, and the link serves the
  domain.

  The reader of a stream says which kinds it answers (`?asks=`). An older Ontic says none,
  so it is never asked and nobody waits for it. The reader also names its Operator
  (`?operator=`), the id of its machine (`?id=`) and how new it is (`?protocol=`), since this one
  may have no snapshot of a machine that only connects here.

  Agents' tools reach this module, so it names no part of the fleet that holds the operator
  key (ontic.tools.agent_key_only).
  """
  require Logger

  alias Ontic.{Bw, Instances}
  alias Ontic.Events.Linked, as: Events
  alias Ontic.Fleet.Served
  alias Ontic.Memory.Linked
  alias Ontic.Tools.{Conversations, ForLink, Status}
  alias Ontic.Workers
  alias OnticWeb.Peer.{AgentMay, Brief, WorkerStatus}

  @registry Ontic.Runtime.Registry
  @tickets Bw.Linked.kinds()
  @reads Map.new(ForLink.tools(), &{"tools/" <> &1, &1})
  @status %{
    "waiting" => :waiting,
    "worker-sessions" => :workers,
    "sessions" => :sessions,
    "usage" => :usage
  }
  # An older Ontic asks these of a machine that keeps a login. They are refused.
  @keeping ~w(events-offer events-page events-ready)
  @kinds ~w(machine threads session worker-status worker-read recall swarm events events-check events-read messages) ++
           @keeping ++
           Map.keys(@status) ++ @tickets ++ Map.keys(@reads)
  @max_question 16 * 1024
  @max_answer 512 * 1024

  @type kind :: String.t()
  @type domain :: :work | :personal

  @doc "The reads this machine answers, as it names them when it opens a stream."
  @spec kinds() :: [kind()]
  def kinds, do: @kinds

  @doc "The kind and parameters that stand for a call to an agent route, or nil when none does."
  @spec question(:get | :post, String.t(), map()) :: {kind(), map()} | nil
  def question(:get, "/threads", params), do: {"threads", params}
  def question(:get, "/sessions/" <> id, _params), do: {"session", %{"id" => URI.decode(id)}}
  # What became of a start is no question here, since none goes over the stream.
  def question(:get, "/workers/status", params) when not is_map_key(params, "start_id"),
    do: {"worker-status", params}

  def question(:get, "/workers/read", params), do: {"worker-read", params}

  def question(:get, "/" <> kind, params) when is_map_key(@status, kind), do: {kind, params}
  def question(:get, "/tools/" <> _ = path, params), do: {String.trim_leading(path, "/"), params}
  def question(:get, "/recall", params), do: {"recall", params}
  def question(:get, "/swarms/" <> id, params), do: {"swarm", Map.put(params, "id", id)}
  def question(:get, "/events", params), do: {"events", params}
  def question(:post, "/events/check", params), do: {"events-check", params}
  def question(:post, "/events/read", params), do: {"events-read", params}
  def question(_method, _path, _params), do: nil

  ## The machine that asks

  @doc """
  Notes that this process writes the event stream of `peer`, which answers `kinds` and has
  its Operator at `:operator`, the id of its machine in `:id` and the number of its Ontic in
  `:protocol`, or said none of them.
  """
  @spec open(String.t(), [kind()],
          operator: String.t() | nil,
          id: Ecto.UUID.t() | nil,
          protocol: pos_integer() | nil
        ) :: :ok
  def open(peer, kinds, who \\ []) do
    said = %{
      at: System.monotonic_time(),
      kinds: kinds,
      operator: who[:operator],
      id: who[:id],
      protocol: who[:protocol] || 0
    }

    {:ok, _} = Registry.register(@registry, stream_key(peer, self()), said)

    :ok
  end

  @doc "The stream ended. Its process can go on with another request."
  @spec close(String.t()) :: :ok
  def close(peer), do: Registry.unregister(@registry, stream_key(peer, self()))

  @doc "Whether `peer` follows this machine's events now."
  @spec open?(String.t()) :: boolean()
  def open?(peer), do: newest(peer) != nil

  @doc "Whether `peer` answers `kind` on its open stream, or nil without one."
  @spec answers?(String.t(), kind()) :: boolean() | nil
  def answers?(peer, kind) do
    with {_stream, %{kinds: kinds}} <- newest(peer), do: kind in kinds
  end

  @doc "The Operator's slug that `peer` named when it opened its stream, or nil."
  @spec operator(String.t()) :: String.t() | nil
  def operator(peer), do: with({_stream, %{operator: slug}} <- newest(peer), do: slug)

  @doc "The id of its machine that `peer` named when it opened its stream, or nil."
  @spec id(String.t()) :: Ecto.UUID.t() | nil
  def id(peer), do: with({_stream, %{id: id}} <- newest(peer), do: id)

  @doc """
  The number of `Ontic.Fleet.Protocol` that `peer` named when it opened its stream, 0 for an older
  Ontic that names none, or nil without a stream.
  """
  @spec protocol(String.t()) :: non_neg_integer() | nil
  def protocol(peer), do: with({_stream, %{protocol: number}} <- newest(peer), do: number)

  @doc """
  Asks `peer` and waits at most `wait_ms`. Answers the status and body its agent route would
  give, or why there is none: `:offline` with no open stream, `:outdated` when that Ontic does
  not know the kind, `:late` when it did not answer in time.
  """
  @spec ask(String.t(), domain(), {kind(), map()}, timeout()) ::
          {:ok, pos_integer(), map()} | {:error, :offline | :outdated | :late}
  def ask(peer, domain, {kind, params}, wait_ms) do
    id = Ecto.UUID.generate()
    text = Jason.encode!(%{id: id, kind: kind, domain: domain, params: params})

    case newest(peer) do
      nil ->
        {:error, :offline}

      {stream, %{kinds: kinds}} ->
        cond do
          kind not in kinds ->
            {:error, :outdated}

          byte_size(text) > @max_question ->
            {:ok, 422, %{"error" => "That question is too long."}}

          true ->
            put(peer, stream, id, text, wait_ms)
        end
    end
  end

  @doc """
  Writes the request `text` on the stream of `peer`, which has to have named `group`
  (`Ontic.Fleet.Transport.Line`). `register` gets the reference that pieces of the answer come
  with, and answers the function that waits for them. A stream that ends sends `:DOWN` with it.
  """
  @spec request(String.t(), String.t(), String.t(), (reference() -> (-> answer))) ::
          answer | {:error, :offline | :outdated}
        when answer: term()
  def request(peer, group, text, register) do
    case newest(peer) do
      nil ->
        {:error, :offline}

      {stream, %{kinds: kinds}} ->
        if group in kinds do
          ref = Process.monitor(stream, alias: :demonitor)
          wait = register.(ref)
          send(stream, {:line_request, text})

          try do
            wait.()
          after
            Process.demonitor(ref, [:flush])
          end
        else
          {:error, :outdated}
        end
    end
  end

  # The alias ends with the monitor, so an answer that comes too late reaches nobody. The
  # process that asked can live long, and hears no more of this stream either.
  defp put(peer, stream, id, text, wait_ms) do
    ref = Process.monitor(stream, alias: :demonitor)
    {:ok, _} = Registry.register(@registry, question_key(id), {peer, ref})
    send(stream, {:line_question, text})

    try do
      receive do
        {:line_answer, ^ref, status, body} -> {:ok, status, body}
        {:DOWN, ^ref, :process, _pid, _why} -> {:error, :offline}
      after
        wait_ms -> {:error, :late}
      end
    after
      Registry.unregister(@registry, question_key(id))
      Process.demonitor(ref, [:flush])

      receive do
        {:line_answer, ^ref, _status, _body} -> :ok
      after
        0 -> :ok
      end
    end
  end

  @doc "Hands the answer of `peer` to the process that asked, or says that nobody waits for it."
  @spec take(String.t(), String.t(), pos_integer(), map()) :: :ok | :gone
  def take(peer, id, status, body) do
    case Registry.lookup(@registry, question_key(id)) do
      [{_pid, {^peer, ref}}] ->
        send(ref, {:line_answer, ref, status, body})
        :ok

      _nobody_or_another_machine ->
        :gone
    end
  end

  # For a moment after a reconnect a machine has two streams.
  defp newest(peer) do
    @registry
    |> Registry.select([{{stream_key(peer, :"$1"), :_, :"$2"}, [], [{{:"$2", :"$1"}}]}])
    |> Enum.max_by(fn {said, _pid} -> said.at end, fn -> nil end)
    |> case do
      nil -> nil
      {said, pid} -> {pid, said}
    end
  end

  defp stream_key(peer, pid), do: Ontic.Runtime.registry_key({__MODULE__, :stream, peer, pid})
  defp question_key(id), do: Ontic.Runtime.registry_key({__MODULE__, :question, id})

  ## The machine that answers

  @doc "Reads what `peer` asked for: the status and the JSON body to send back."
  @spec answer(String.t(), map()) :: {pos_integer(), String.t()}
  def answer(peer, question) do
    {status, body} =
      case checked(peer, question) do
        {:ok, answer} -> {200, Jason.encode!(answer)}
        {:cross_domain, domain} -> {409, Jason.encode!(%{domain: domain})}
        {:error, why} -> refuse(why)
      end

    if byte_size(body) > @max_answer,
      do: refuse("That answer is over 512 KiB. Read it on #{Instances.name()}."),
      else: {status, body}
  rescue
    error ->
      Logger.warning("Could not answer a question of #{peer}: #{Exception.message(error)}")
      refuse("#{Instances.name()} could not read that.")
  end

  @doc "The answer that says in words why there is none."
  @spec refuse(String.t()) :: {422, String.t()}
  def refuse(why), do: {422, Jason.encode!(%{error: why})}

  defp checked(peer, %{"kind" => kind, "domain" => domain, "params" => %{} = params})
       when kind in @kinds and domain in ["work", "personal"] do
    domain = String.to_existing_atom(domain)

    cond do
      not (Instances.may_ask_here?(peer) or own?(kind, peer, params)) ->
        leads =
          if kind == "threads" and domain in domains(peer, kind), do: AgentMay.leads(peer, domain)

        {:error, "#{Instances.refusal(peer, :ask)}#{leads}"}

      domain not in domains(peer, kind) ->
        {:error, "#{Instances.name()} does not let #{peer} see anything #{domain}."}

      true ->
        read(kind, peer, domain, params)
    end
  end

  defp checked(peer, _other), do: {:error, "#{Instances.name()} does not answer that to #{peer}."}

  # As on its route, a machine that may do anything here hears of a worker it started itself.
  defp own?(kind, peer, %{"ticket_ref" => "" <> _ = ref})
       when kind in ["worker-status", "worker-read"],
       do: Instances.agents_may_act_here?(peer) and Workers.started_from?(ref, peer)

  defp own?(_kind, _peer, _params), do: false

  # The owner's pages ask for tickets and for what was said, agents for the rest.
  defp domains(peer, kind \\ nil) do
    with {:ok, %{peers: peers}} <- Instances.read_peers(),
         %{enabled: true, allowed_domains: domains} <- Enum.find(peers, &(&1.name == peer)) do
      if kind in ["messages" | @tickets], do: domains, else: Served.both(peer, domains)
    else
      _unlisted_or_off -> []
    end
  end

  defp reader(peer, domain) do
    only = only(peer)
    whole? = only != nil and Instances.shared_projects(peer) == :full
    %{domain: domain, only: only, whole?: whole?}
  end

  defp only(peer), do: with([only] <- domains(peer), do: only, else: (_both_or_none -> nil))

  # What `OnticWeb.Peer.AgentController` answers on the route of the same name.
  defp read("threads", peer, domain, params) do
    params
    |> Map.take(~w(q status project agent limit))
    |> Status.list_threads(DateTime.utc_now(), work_only: domain == :work, link: only(peer))
  end

  defp read(kind, peer, domain, params) when is_map_key(@status, kind) do
    args = Map.take(params, ~w(q status project agent limit))
    opts = [work_only: domain == :work, link: only(peer)]
    Status.for_link(@status[kind], args, DateTime.utc_now(), opts)
  end

  defp read(kind, peer, domain, params) when is_map_key(@reads, kind) do
    opts = [work_only: domain == :work, link: only(peer)]
    ForLink.read(@reads[kind], params, DateTime.utc_now(), opts)
  end

  defp read("worker-status", peer, domain, params),
    do: {:ok, WorkerStatus.answer(params, reader(peer, domain))}

  # The question names no agent and no session, and a read keeps neither.
  defp read("worker-read", peer, domain, params),
    do:
      WorkerStatus.read(params, {:remote_agent, peer, "agent", "", domain}, reader(peer, domain))

  defp read("session", peer, domain, %{"id" => id}) when is_binary(id) do
    if OnticWeb.Peer.Scope.session?(only(peer), id),
      do: Conversations.read_session(id, domain == :work),
      else: {:error, "No session has the id #{id}."}
  end

  defp read("machine", peer, domain, _params),
    do: {:ok, Brief.answer(domains(peer, "machine"), domain)}

  defp read("recall", peer, domain, params), do: {:ok, Linked.answer(peer, domain, params)}
  defp read("events", _peer, domain, _params), do: {:ok, Events.tell_logins(domain)}
  defp read("events-check", peer, domain, params), do: Events.tell_check(peer, domain, params)
  defp read("events-read", peer, domain, params), do: Events.tell(peer, domain, params)
  defp read(kind, _peer, _domain, _params) when kind in @keeping, do: Events.tell_own_login()
  defp read("swarm", peer, domain, params), do: Ontic.Swarms.Linked.board(peer, domain, params)

  # A search names its domain in `params`, or means all that the link serves.
  defp read("messages", peer, _domain, params),
    do: {:ok, Ontic.Search.Linked.answer(peer, domains(peer, "messages"), params)}

  defp read(kind, _peer, domain, params) when kind in @tickets,
    do: Bw.Linked.answer(kind, domain, params)

  defp read(_kind, peer, _domain, _params),
    do: {:error, "#{Instances.name()} could not read the question of #{peer}."}
end
