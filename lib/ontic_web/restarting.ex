defmodule OnticWeb.Restarting do
  @moduledoc """
  What a browser gets while Ontic stops, or while its database does not answer
  (ontic.web.shell.req.restart_page).

  Ontic's sessions take their time to end, and the web server stops after them. The
  database can be gone before that, since the machine may end it by itself. So
  `stopping/0`, the first thing a stop does, has `OnticWeb.Endpoint` answer every
  request with a page that waits. Open pages hear it (`topic/0`) and say so. Then they lose
  their connection and connect again by themselves, with what was typed in them.

  The waiting page asks `GET /up` and loads itself again once that answers 204.
  """
  import Plug.Conn

  alias Ontic.Ops.Quiet
  alias Ontic.Presence
  alias Ontic.Repo.Watch

  @doc "The topic of `{:restarting, update?}`, the last thing an open page hears."
  @spec topic() :: String.t()
  def topic, do: Ontic.Env.test_topic("restarting")

  @doc "From now on this Ontic takes no more requests from a browser."
  @spec stopping() :: :ok
  def stopping do
    # Not the application's settings, since they take no change while it stops.
    :persistent_term.put(__MODULE__, true)
    announce()
    Presence.drain()
  end

  @doc "Tells the open pages. An update leaves its drain file in place when it stops Ontic."
  @spec announce() :: :ok | {:error, term()}
  def announce,
    do: Phoenix.PubSub.local_broadcast(Ontic.PubSub, topic(), {:restarting, Quiet.updating?()})

  @spec stopping?() :: boolean()
  def stopping?, do: Ontic.Env.get(:web_stopping, :persistent_term.get(__MODULE__, false))

  @doc "Answers `/up`, and every request while Ontic stops. Leaves any other `conn` as it is."
  @spec call(Plug.Conn.t()) :: Plug.Conn.t()
  def call(%{path_info: ["up"], method: method} = conn) when method in ["GET", "HEAD"] do
    conn
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_header("connection", "close")
    |> then(fn conn ->
      cond do
        stopping?() -> send_resp(conn, 503, "restarting")
        Watch.answers?(1_000) -> send_resp(conn, 204, "")
        Watch.needs_hand?() -> send_resp(conn, 503, "database needs a hand")
        true -> send_resp(conn, 503, "database")
      end
    end)
    |> halt()
  end

  def call(conn), do: hold(conn)

  @doc """
  Refuses `conn` with 503 while Ontic stops. A linked machine gets it too: no session starts
  any more, and that machine keeps a message until this one is back.
  """
  @spec hold(Plug.Conn.t()) :: Plug.Conn.t()
  def hold(conn), do: if(stopping?(), do: refuse(conn), else: conn)

  defp refuse(conn) do
    # An idle connection would hold up the web server's own stop.
    conn =
      conn
      |> put_resp_header("cache-control", "no-store")
      |> put_resp_header("connection", "close")
      |> put_resp_header("retry-after", "5")

    if conn |> get_req_header("accept") |> Enum.any?(&(&1 =~ "text/html")) do
      page = OnticWeb.ErrorHTML.render("503.html", %{conn: conn})

      conn
      |> put_resp_content_type("text/html")
      |> send_resp(503, Phoenix.HTML.Safe.to_iodata(page))
      |> halt()
    else
      conn |> send_resp(503, "Ontic is restarting.") |> halt()
    end
  end

  @doc "Why a page broke: Ontic stops, its database does not answer, or the page itself."
  @spec cause(term()) :: :stopping | :database | :page
  def cause(reason) do
    cond do
      stopping?() -> :stopping
      database?(reason) -> :database
      true -> :page
    end
  end

  defp database?(%DBConnection.ConnectionError{}), do: true

  # What Postgres says while it stops or starts.
  defp database?(%{postgres: %{code: code}}),
    do: code in [:admin_shutdown, :crash_shutdown, :cannot_connect_now]

  defp database?(_reason), do: false
end
