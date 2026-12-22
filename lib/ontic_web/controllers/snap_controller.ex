defmodule OnticWeb.SnapController do
  @moduledoc """
  The three requests behind Annotate page (`OnticWeb.PageSnap`).

  `page/2` answers the picture of one of Ontic's own pages, drawn fresh in
  headless Chromium (ontic.web.shell.req.page_snap_capture), for a browser
  that cannot take its own. `enter/2` is where that Chromium comes in: a
  ticket from `Ontic.Parts.Snap.page/4`, good once, for 30 seconds and from
  this machine alone, opens its page signed in. `create/2` keeps an
  annotated snapshot for another thread's composer and answers the link
  that takes it there (ontic.web.shell.req.page_snap_handoff).
  """
  use OnticWeb, :controller

  alias Ontic.{Attachments, Composer, Snaps}
  alias OnticWeb.{PageSnap, UserAuth}
  alias OnticWeb.Plugs.{LoopbackOnly, ThemeCookie}
  alias OnticWeb.ThreadLive.Thread

  # Params that act on the thread they open, so a fresh render leaves them out.
  @acts ~w(snap diagnose)
  @overlays ~w(artifacts diff info tickets)

  def page(conn, params) do
    with {:ok, path} <- page_path(params["path"]),
         true <- params["overlay"] in [nil | @overlays],
         {:ok, shot} <- shot(params) do
      case Ontic.Parts.Snap.page(conn.assigns.current_scope.user, base(), path, shot) do
        {:ok, %{png: png, rect: rect}} ->
          conn
          |> put_resp_header("cache-control", "private, no-store")
          |> put_resp_header("x-snap-rect", Jason.encode!(rect))
          |> put_resp_header("content-type", "image/png")
          |> send_resp(200, png)

        {:error, reason} ->
          conn |> put_status(503) |> json(%{error: reason})
      end
    else
      _ -> conn |> put_status(422) |> json(%{error: :invalid})
    end
  end

  def enter(conn, %{"ticket" => ticket}) do
    with :ok <- LoopbackOnly.check_conn(conn),
         {:ok, %{token: token, path: path, theme: theme}} <- Snaps.take(ticket) do
      conn
      |> UserAuth.enter(token)
      |> put_resp_cookie(ThemeCookie.cookie(), theme)
      |> redirect(to: path)
    else
      _ -> conn |> put_resp_content_type("text/plain") |> send_resp(404, "Not found")
    end
  end

  def create(conn, params) do
    with %Thread{kind: :chat} = thread <- Thread.load(params["target"]),
         {:ok, chip} <- chip(params["chip"]),
         {:ok, image} <- image(params, thread, chip) do
      id =
        Snaps.put(
          %{slug: thread.slug, image: image, chip: chip, comment: comment(params["comment"])},
          to_timeout(second: PageSnap.max_age())
        )

      json(conn, %{path: thread_path(thread) <> "?" <> URI.encode_query(snap: PageSnap.sign(id))})
    else
      _ -> conn |> put_status(422) |> json(%{error: :invalid})
    end
  end

  defp base do
    port =
      case OnticWeb.Endpoint.server_info(:http) do
        {:ok, {_ip, port}} -> port
        _not_serving -> OnticWeb.Endpoint.config(:http)[:port]
      end

    "http://127.0.0.1:#{port}"
  end

  # One of the signed-in pages, as a path on this server and nothing else.
  defp page_path("/" <> _ = path) when byte_size(path) <= 2_000 do
    with false <- String.match?(path, ~r{\A//|[\\\x00-\x20\x7f]}),
         %URI{scheme: nil, host: nil, path: "/" <> _ = page, query: query} <- URI.parse(path),
         %{phoenix_live_view: {_view, _action, _opts, %{name: :ontic}}} <-
           Phoenix.Router.route_info(OnticWeb.Router, "GET", page, "") do
      case (query || "") |> URI.decode_query() |> Map.drop(@acts) do
        none when none == %{} -> {:ok, page}
        query -> {:ok, page <> "?" <> URI.encode_query(query)}
      end
    else
      _ -> :error
    end
  end

  defp page_path(_path), do: :error

  defp shot(%{"width" => w, "height" => h, "theme" => theme} = params)
       when w in 200..4000 and h in 200..4000 and theme in ["light", "dark"] do
    {:ok,
     %{
       width: w,
       height: h,
       dpr: 2,
       theme: theme,
       full: params["full_page"] == true,
       scroll: scroll(params["scroll"]),
       overlay: params["overlay"],
       pick: pick(params["pick"])
     }}
  end

  defp shot(_params), do: :error

  defp scroll("end"), do: :end
  defp scroll(top) when is_integer(top) and top > 0, do: top
  defp scroll(_top), do: 0

  defp pick(selector) when is_binary(selector) and byte_size(selector) <= 1_200, do: selector
  defp pick(_selector), do: nil

  defp chip(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, %{"kind" => kind, "path" => _} = params} -> Composer.Chip.new(kind, params)
      _ -> :error
    end
  end

  defp chip(_json), do: :error

  defp image(%{"png" => %Plug.Upload{path: path, filename: name}} = params, thread, _chip) do
    with {:ok, bytes} <- File.read(path),
         {:ok, "png", _width, _height} <- Attachments.inspect_image(bytes),
         scope = Thread.image_scope(thread, Ontic.Runtime.lookup(thread.key)),
         {:ok, ref} <- Attachments.put(scope, bytes, name, thumb(params["thumb"])),
         do: {:ok, Map.put(ref, :bytes, byte_size(bytes))}
  end

  # A picked part can go without a picture, when none could be taken.
  defp image(params, _thread, %{kind: :element}) when not is_map_key(params, "png"),
    do: {:ok, nil}

  defp image(_params, _thread, _chip), do: :error

  defp thumb(%Plug.Upload{path: path}), do: File.read!(path)
  defp thumb(_none), do: nil

  defp comment(text) when is_binary(text), do: text |> String.trim() |> String.slice(0, 8_192)
  defp comment(_text), do: ""

  defp thread_path(%{slug: "chief-of-staff"}), do: ~p"/"
  defp thread_path(%{slug: slug}), do: ~p"/chat/#{slug}"
end
