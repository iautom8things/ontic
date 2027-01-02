defmodule OnticWeb.Peer.PeerAuth do
  @moduledoc """
  The bearer check on every `/peer/v1` route of the agent endpoint
  (ontic.access.req.peer_bearer). A request names the calling machine in
  `x-ontic-peer` and carries `Authorization: Bearer <key>`. The key is
  compared in constant time with the files kept for that machine under
  the config directory (`Ontic.Fleet.Peer.key_path/2`):
  `peers/<peer>.key` for the operator scope, `peers/<peer>.agent_work.key`
  and `peers/<peer>.agent_personal.key` for agents'.

  A match binds `peer_name`, `peer_scope` and `peer_domains` (the
  allowed domains peers.json gives that machine, none when it lists it
  not, which is logged once), and `peer_shares`, what its link gets of the projects that the
  owner shared (`Ontic.Instances.shared_projects/1`). For an agent key the domains are those that
  the entry of the calling machine has too (`Ontic.Fleet.Served`). While peers.json cannot be read, nobody passes. What a link
  with one domain reaches is `OnticWeb.Peer.Scope`'s.

  A missing or wrong name or key, the ops key and the browser
  cookie get 401; a key whose scope the route does not take gets 403.
  A machine this one calls but that never calls back
  (`Ontic.Instances.may_call_here?/1`) gets the wrong key's 401 for the operator
  scope, even with the right key, and one whose agents may do nothing here gets it for
  theirs. So does a retired machine (`Ontic.Fleet.Copies.Retire.at/1`) for every scope.
  What they may do is `OnticWeb.Peer.AgentMay`'s. The agent key for a domain that a
  listed machine's link does not have gets 422 in words. Every key file is read on each request, so a
  rotated key works at once.

  A quiet boot (`Ontic.Application.quiet?/0`) answers 503 to every request, so
  the other machine keeps what it has to send and asks again later. While this
  machine's database is gone (`Ontic.Repo.Watch`) every request but the event
  stream gets a 503 that says so.
  """
  @behaviour Plug

  import Plug.Conn

  require Logger

  alias Ontic.Fleet.{Answer, Peer, Served}
  alias Ontic.Fleet.Copies.Retire
  alias Ontic.Repo.Watch

  @scopes [:operator, :agent_work, :agent_personal]
  @peer_name ~r/\A[a-z0-9][a-z0-9-]*\z/

  @impl Plug
  def init(opts), do: Keyword.get(opts, :allow, [:operator])

  @impl Plug
  def call(conn, allow) do
    if Ontic.Application.quiet?(),
      do: refuse(conn, 503, "Ontic runs quiet and answers no other machine"),
      else: check(conn, allow)
  end

  defp check(conn, allow) do
    with {:ok, name} <- peer_name(conn),
         {:ok, presented} <- bearer(conn),
         {:ok, scope} <- scope(name, digest(presented)),
         {:ok, own, shares} <- domains(name, scope) do
      # From here on that machine is who it says it is.
      :ok = Served.learn(name, get_req_header(conn, "x-ontic-serves"))
      :ok = Served.learn_keeps(name, get_req_header(conn, "x-ontic-keeps-copies"))
      :ok = Served.learn_temporary(name, get_req_header(conn, "x-ontic-temporary"))
      # Read as the answer leaves, since the owner can change the entry while it is made.
      conn = register_before_send(conn, &merge_resp_headers(&1, Served.headers(name)))
      domains = reached(scope, name, own)

      cond do
        scope not in allow ->
          refuse(conn, 403, "this key may not read #{conn.request_path}")

        own != [] and unticked?(scope, own) ->
          refuse(conn, 422, unticked(name, scope))

        own != [] and unticked?(scope, domains) ->
          refuse(conn, 422, uneven(name, scope))

        # The event stream needs no database, and says when it is back.
        conn.path_info != ["peer", "v1", "events"] and Watch.gone_since() != nil ->
          conn
          |> put_resp_header("x-ontic-database", "gone")
          |> refuse(503, Answer.database(Ontic.Instances.name()))

        true ->
          conn
          |> assign(:peer_name, name)
          |> assign(:peer_scope, scope)
          |> assign(:peer_domains, domains)
          |> assign(:peer_shares, shares)
      end
    else
      {:error, reason} -> refuse(conn, 401, reason)
      :unreadable -> refuse(conn, 503, "This machine cannot read which domains your link has")
    end
  end

  @typedoc "The link a request came over, as it was then. It holds a digest of the key and no key."
  @type link :: %{
          name: String.t(),
          scope: :operator | :agent_work | :agent_personal,
          domains: [:work | :personal],
          shares: Ontic.Instances.shares(),
          digest: binary()
        }

  @doc "The link of `conn`, which passed this plug, to ask `stands?/1` about later."
  @spec link(Plug.Conn.t()) :: link()
  def link(%{assigns: assigns} = conn) do
    {:ok, presented} = bearer(conn)

    %{
      name: assigns.peer_name,
      scope: assigns.peer_scope,
      domains: assigns.peer_domains,
      shares: assigns.peer_shares,
      digest: digest(presented)
    }
  end

  @doc """
  Whether `link` is still as it was: its machine may call here and is not retired, its key is the
  one in the file, and its domains and what it gets of shared projects are the same. Reads the
  files each time.
  """
  @spec stands?(link()) :: boolean()
  def stands?(%{name: name, scope: scope, domains: domains, shares: shares} = link) do
    with {:ok, ^scope} <- scope(name, link.digest),
         {:ok, own, ^shares} <- domains(name, scope),
         ^domains <- reached(scope, name, own) do
      true
    else
      _changed -> false
    end
  end

  @doc """
  Whether the machine of `link` may still call here with its key, also when its domains or what it
  gets of shared projects changed. For a stream that only says what to ask for again.
  """
  @spec calls?(link()) :: boolean()
  def calls?(%{name: name, scope: scope, digest: digest}),
    do: match?({:ok, ^scope}, scope(name, digest))

  defp digest(key), do: :crypto.hash(:sha256, key)

  # The owner's pages there see what the entry here allows. Agents get the domains that both
  # machines give the link (ontic.domains.req.uneven_link).
  defp reached(:operator, _name, own), do: own
  defp reached(_agents, name, own), do: Served.both(name, own)

  # A machine peers.json does not list has no domains and passes.
  defp unticked?(:operator, _domains), do: false
  defp unticked?(scope, domains), do: domain(scope) not in domains

  defp domain(:agent_work), do: :work
  defp domain(:agent_personal), do: :personal

  defp unticked(name, scope) do
    here = Ontic.Instances.name()

    "#{here} does not let #{name} see anything #{domain(scope)}. The owner can tick it in #{here}'s link to #{name}."
  end

  defp uneven(name, scope),
    do:
      "#{name} does not let #{Ontic.Instances.name()} see anything #{domain(scope)}, so agents get nothing #{domain(scope)} over this link."

  defp peer_name(conn) do
    case get_req_header(conn, "x-ontic-peer") do
      [name] ->
        if Regex.match?(@peer_name, name) and not String.contains?(name, "--"),
          do: {:ok, name},
          else: {:error, "x-ontic-peer is not a peer name"}

      _missing ->
        {:error, "send x-ontic-peer with the calling machine's name"}
    end
  end

  defp bearer(conn) do
    with [header] <- get_req_header(conn, "authorization"),
         [scheme, token] when scheme in ["Bearer", "bearer"] <-
           String.split(header, " ", parts: 2),
         token when byte_size(token) > 0 <- String.trim(token) do
      {:ok, token}
    else
      _missing -> {:error, "send Authorization: Bearer <peer key>"}
    end
  end

  # Every scope's key is compared and the peer's entry is read before either
  # counts, so neither the answer nor the time taken says which file matched
  # or that a refused machine holds the right key.
  defp scope(name, presented) do
    matches =
      for scope <- @scopes,
          {:ok, key} <- [read_key(name, scope)],
          Plug.Crypto.secure_compare(presented, digest(key)),
          do: scope

    may_call? = Ontic.Instances.may_call_here?(name)
    may_act? = Ontic.Instances.agents_may_act_here?(name)
    retired? = retired?(name)

    case matches do
      _any when retired? -> {:error, "wrong peer key"}
      [:operator | _] when may_call? -> {:ok, :operator}
      [scope | _] when scope in [:agent_work, :agent_personal] and may_act? -> {:ok, scope}
      _none_or_refused -> {:error, "wrong peer key"}
    end
  end

  # Without the database nobody knows, and then only the event stream is answered. Its switched-off
  # entry refuses a retired machine all the same (`Ontic.Fleet.Links.switch_off/1`).
  defp retired?(name), do: is_nil(Watch.gone_since()) and Retire.at(name) != nil

  defp read_key(name, scope) do
    with {:ok, text} <- File.read(Peer.key_path(name, scope)),
         key when byte_size(key) > 0 <- String.trim(text) do
      {:ok, key}
    else
      _missing -> :none
    end
  end

  # A file that broke after the key was checked must not read as a machine it does not list,
  # which has no domains and gets nothing.
  defp domains(name, scope) do
    with {:ok, %{peers: peers, refused: refused}} <- Ontic.Instances.read_peers(),
         false <- List.keymember?(refused, name, 0) do
      case Enum.find(peers, &match?(%{name: ^name}, &1)) do
        %{allowed_domains: domains, shared_projects: shares} ->
          {:ok, domains, shares}

        nil ->
          warn_unlisted(name, scope)
          {:ok, [], :messages}
      end
    else
      _unreadable_or_refused -> :unreadable
    end
  end

  # Once for each start of Ontic.
  defp warn_unlisted(name, :operator) do
    told = {__MODULE__, :unlisted, name}

    unless :persistent_term.get(told, false) do
      :persistent_term.put(told, true)

      Logger.warning(
        "#{name} calls with an operator key, but peers.json does not list it, so its link has no domains and gets nothing here"
      )
    end
  end

  defp warn_unlisted(_name, _agents), do: :ok

  defp refuse(conn, status, reason) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(%{error: reason}))
    |> halt()
  end
end
