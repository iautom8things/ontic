defmodule OnticWeb.SnapController do
  @moduledoc """
  The three requests behind Annotate page (`OnticWeb.PageSnap`).

  `page/2` answers the picture of the page the owner has open, drawn in
  headless Chromium from the copy their browser sent
  (ontic.web.shell.req.page_snap_capture), for a browser that cannot take its
  own. `enter/2` is where that Chromium comes in: a ticket from
  `Ontic.Parts.Snap.page/4`, good once, for 30 seconds and from this machine
  alone, answers the copy signed in, with no script allowed on it.
  `create/2` keeps an annotated snapshot for another thread's composer and
  answers the link that takes it there (ontic.web.shell.req.page_snap_handoff).
  """
  use OnticWeb, :controller

  alias Ontic.{Attachments, Composer, Snaps}
  alias OnticWeb.{PageSnap, UserAuth}
  alias OnticWeb.Plugs.{LoopbackOnly, ThemeCookie}
  alias OnticWeb.ThreadLive.Thread

  # A copy arrives gzipped and holds at most this much once open.
  @max_copy 64_000_000
  @copy_policy "default-src 'none'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; " <>
                 "font-src 'self' data:; frame-src 'self'; script-src 'none'; base-uri 'none'; " <>
                 "form-action 'none'; frame-ancestors 'none'"

  def page(conn, params) do
    with {:ok, html} <- copy(params["copy"]),
         {:ok, shot} <- shot(params["shot"]) do
      copy = %{html: html, live_socket_id: get_session(conn, :live_socket_id)}

      case Ontic.Parts.Snap.page(conn.assigns.current_scope.user, base(), copy, shot) do
        {:ok, png} ->
          conn
          |> put_resp_header("cache-control", "private, no-store")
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
         {:ok, %{token: token, html: html, theme: theme} = copy} <- Snaps.take(ticket) do
      conn
      |> UserAuth.enter(token)
      |> shows_widgets(copy.live_socket_id)
      |> put_resp_cookie(ThemeCookie.cookie(), theme)
      |> put_resp_header("content-security-policy", @copy_policy)
      |> html(html)
    else
      _ -> conn |> put_resp_content_type("text/plain") |> send_resp(404, "Not found")
    end
  end

  # A widget's frame answers only the browser session that shows it
  # (OnticWeb.WidgetController), so the copy keeps that session's name.
  defp shows_widgets(conn, nil), do: conn
  defp shows_widgets(conn, id), do: put_session(conn, :live_socket_id, id)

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

  defp copy(%Plug.Upload{path: path}) do
    case File.read!(path) do
      <<0x1F, 0x8B, _::binary>> = packed -> unpack(packed)
      html -> {:ok, html}
    end
  end

  defp copy(_none), do: :error

  # Stops at the limit, so a small upload never grows into all the memory.
  defp unpack(packed) do
    z = :zlib.open()

    try do
      :zlib.inflateInit(z, 31)
      inflate(z, :zlib.safeInflate(z, packed), [], 0)
    rescue
      ErlangError -> :error
    after
      :zlib.close(z)
    end
  end

  defp inflate(z, {state, chunk}, html, size) do
    size = size + IO.iodata_length(chunk)

    cond do
      size > @max_copy -> :error
      state == :finished -> {:ok, IO.iodata_to_binary([html | chunk])}
      true -> inflate(z, :zlib.safeInflate(z, []), [html | chunk], size)
    end
  end

  defp shot(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, %{"width" => w, "height" => h, "theme" => theme} = shot}
      when w in 200..4000 and h in 200..4000 and theme in ["light", "dark"] ->
        {:ok, %{width: w, height: h, dpr: 2, theme: theme, full: shot["full"] == true}}

      _ ->
        :error
    end
  end

  defp shot(_none), do: :error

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

  # Their words go without a picture when none could be taken.
  defp image(%{"comment" => comment} = params, _thread, chip)
       when not is_map_key(params, "png") and (comment != "" or chip.kind == :element),
       do: {:ok, nil}

  defp image(_params, _thread, _chip), do: :error

  defp thumb(%Plug.Upload{path: path}), do: File.read!(path)
  defp thumb(_none), do: nil

  defp comment(text) when is_binary(text), do: text |> String.trim() |> String.slice(0, 8_192)
  defp comment(_text), do: ""

  defp thread_path(%{slug: "chief-of-staff"}), do: ~p"/"
  defp thread_path(%{slug: slug}), do: ~p"/chat/#{slug}"
end
