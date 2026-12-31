defmodule OnticWeb.Peer.PageLink do
  @moduledoc """
  Which linked machine may show the setup pages of this one, and the pass its browser holds
  (ontic.decision.peer_ui_embed).

  A setup page names every login and project here and filters nothing. So the link has to manage
  this machine and hide nothing of it. A machine that serves work alone gets a page only when all
  that is here is work: nothing personal opens there, also when its link has both domains.

  The pass is the session of the page, a signed cookie. It names the link, lasts 15 minutes and is
  renewed by each request. It is worth nothing without the operator key of the same link.
  """
  import Plug.Conn

  alias Ontic.Instances
  alias OnticWeb.Peer.Scope

  @life_s 15 * 60
  @domains %{"work" => :work, "personal" => :personal}

  @type domain :: :work | :personal

  @doc "The domains that the asking machine serves itself, as it says them."
  @spec serves(Plug.Conn.t()) :: [domain()]
  def serves(conn) do
    for said <- get_req_header(conn, "x-ontic-domains"),
        name <- String.split(said, ","),
        domain = @domains[String.trim(name)],
        do: domain
  end

  @doc """
  Whether the machine `name`, which serves the domains `serves`, may show the pages here. It reads
  the entry of the link each time, so what the owner takes away counts at once.
  """
  @spec may?(String.t(), [domain()]) :: boolean()
  def may?(name, serves) do
    with {:ok, %{peers: peers}} <- Instances.read_peers(),
         %{whole_machine: true, may_call_here: true} = peer <-
           Enum.find(peers, &(&1.name == name)) do
      Scope.sees_all?(peer.allowed_domains) and
        (:personal in serves or Scope.sees_all?([:work]))
    else
      _not_over_this_link -> false
    end
  end

  @doc "Puts a pass for the link `name` in the session, or gives the one that is there more time."
  @spec renew(Plug.Conn.t(), String.t(), [domain()]) :: Plug.Conn.t()
  def renew(conn, name, serves) do
    conn = if of?(get_session(conn), name), do: conn, else: fresh(conn, name)

    conn
    |> put_session("page_serves", Enum.map(serves, &to_string/1))
    |> put_session("page_until", System.system_time(:second) + @life_s)
  end

  # Its sockets listen on this id, so they can be closed.
  defp fresh(conn, name) do
    conn
    |> clear_session()
    |> put_session("page_link", name)
    |> put_session("live_socket_id", "page:" <> Ecto.UUID.generate())
  end

  @doc "Whether `session` holds a pass for the link `name`, also one that ran out."
  @spec of?(map(), String.t()) :: boolean()
  def of?(session, name), do: session["page_link"] == name

  @doc "Whether `session` holds a pass for the link `name` that has not run out."
  @spec valid?(map(), String.t()) :: boolean()
  def valid?(session, name),
    do: of?(session, name) and session["page_until"] > System.system_time(:second)

  @doc "Whether the link that `session` names may still show the pages."
  @spec still?(map()) :: boolean()
  def still?(%{"page_link" => name, "page_serves" => serves}),
    do: may?(name, for(domain <- serves, do: @domains[domain]))

  def still?(_session), do: false
end
