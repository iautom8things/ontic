defmodule OnticWeb.WidgetController do
  @moduledoc """
  Each LiveView registers the validated HTML it shows under its browser
  session and the item's domain. Registry drops the references when the view exits.
  Only the frame request builds the document, without rereading a file or
  asking a harness for history a second time.
  """
  use OnticWeb, :controller

  alias Ontic.Fleet.Contents
  alias Ontic.Parts.Html
  alias OnticWeb.DomainFocus

  @registry Ontic.Presence.Registry

  def bind_session(session) do
    Process.put(__MODULE__, login(session))
  end

  # UserAuth keeps the socket ID when a GET renews a week-old token.
  defp login(session) do
    :crypto.hash(:sha256, session["live_socket_id"] || Map.fetch!(session, "user_token"))
  end

  def domain(slug, nil, domain) do
    if slug in DomainFocus.own_agents(), do: nil, else: domain
  end

  def domain(_slug, _project_id, domain), do: domain

  def prune(scope) do
    keys = Process.delete({__MODULE__, scope}) || []
    Enum.each(keys, &Registry.unregister(@registry, &1))
  end

  def src(id, widget, %{scope: scope, domain: domain, owner: owner}) do
    # An ignored iframe keeps its URL across reconnects. Tabs displaying the
    # same bytes can share a key, but each owns its registration independently.
    session = Process.get(__MODULE__)

    key =
      :crypto.mac(:hmac, :sha256, session, [
        :erlang.term_to_binary({scope, owner, domain, id, widget.inherit_theme}),
        with({:kept, hash} <- widget.html, do: hash)
      ])
      |> Base.url_encode64(padding: false)

    registration = {__MODULE__, session, key}

    if Registry.values(@registry, :page, self()) != [] and
         Registry.values(@registry, registration, self()) == [] do
      value = Map.take(widget, [:html, :inherit_theme]) |> Map.put(:domain, domain)
      {:ok, _} = Registry.register(@registry, registration, value)
      Process.put({__MODULE__, scope}, [registration | Process.get({__MODULE__, scope}, [])])
    end

    ~p"/files/widgets/#{key}"
  end

  def show(conn, %{"key" => key}) do
    conn =
      conn
      |> put_resp_header("cache-control", "private, no-store")
      |> put_resp_header("referrer-policy", "no-referrer")
      |> put_resp_header("x-content-type-options", "nosniff")
      |> put_resp_header(
        "content-security-policy",
        "sandbox allow-scripts; frame-ancestors 'self'; " <> Html.csp()
      )

    # A top-level document has no parent frame-src policy.
    with dest when dest in [[], ["iframe"]] <- get_req_header(conn, "sec-fetch-dest"),
         {:ok, widget} <- fetch(get_session(conn), key) do
      send_widget(conn, widget)
    else
      _ -> send_resp(conn, 404, "")
    end
  end

  # One of a linked machine goes to the frame from its file, in pieces.
  defp send_widget(conn, %{html: {:kept, hash}} = widget) do
    case Contents.path(hash) do
      nil ->
        send_resp(conn, 404, "")

      path ->
        {head, foot} = Html.around(widget)
        conn = conn |> put_resp_content_type("text/html") |> send_chunked(200)

        [[head], File.stream!(path, 65_536), [foot]]
        |> Stream.concat()
        |> Enum.reduce_while(conn, fn piece, conn ->
          case chunk(conn, piece) do
            {:ok, conn} -> {:cont, conn}
            {:error, _closed} -> {:halt, conn}
          end
        end)
    end
  end

  defp send_widget(conn, widget), do: html(conn, Html.document(widget))

  def fetch(session, key) do
    with [{_, widget} | _] <- Registry.lookup(@registry, {__MODULE__, login(session), key}),
         true <- DomainFocus.matches?(widget.domain, DomainFocus.get()) do
      {:ok, widget}
    else
      _ -> :error
    end
  end
end
