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
  answers the link that takes it there (ontic.web.shell.req.page_snap_handoff),
  or with `send` sends it at once (ontic.web.shell.req.annotation_send).
  """
  use OnticWeb, :controller

  alias Ontic.{Attachments, Composer, Holds, Repo, Runtime, Snaps, Threads}
  alias Ontic.Agents.Presence
  alias Ontic.Attention.Row
  alias Ontic.Fleet.{Remote, Store}
  alias Ontic.Holds.{Hold, Words}
  alias Ontic.Sessions.Session
  alias OnticWeb.{PageSnap, UserAuth}
  alias OnticWeb.Plugs.{LoopbackOnly, ThemeCookie}
  alias OnticWeb.ThreadLive.{Delivery, Home, Kept, Thread}
  alias OnticWeb.ThreadLive.Remote, as: LinkedThread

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

  def create(conn, %{"send" => "true"} = params) do
    comment = comment(params["comment"])

    with {:ok, chip} <- sent_chip(params["chip"]),
         {:ok, chip} <- screened(chip),
         {:ok, picture} <- picture(params),
         true <- picture != nil or comment != "" or chip.kind == :element,
         {:ok, place} <- place(params["target"]),
         {:ok, to} <-
           send_to(place, message_id(params["id"]), chip, comment, picture, params["choice"]) do
      json(conn, %{sent: to})
    else
      {:error, words} when is_binary(words) ->
        conn |> put_status(422) |> json(%{error: words})

      _ ->
        conn |> put_status(422) |> json(%{error: "Draw or write something first."})
    end
  end

  def create(conn, params) do
    with {:ok, slug, scope, path} <- composer(params["target"]),
         {:ok, chip} <- chip(params["chip"]),
         {:ok, image} <- image(params, scope, chip) do
      id =
        Snaps.put(
          %{slug: slug, image: image, chip: chip, comment: comment(params["comment"])},
          to_timeout(second: PageSnap.max_age())
        )

      json(conn, %{path: path <> "?" <> URI.encode_query(snap: PageSnap.sign(id))})
    else
      _ -> conn |> put_status(422) |> json(%{error: :invalid})
    end
  end

  # The message field it goes to: the thread's name there, where its files are kept until they
  # send, and its page. A linked machine's thread has its field here too.
  defp composer("peer:" <> _ = target) do
    with {:ok, {instance, slug}} <- place(target),
         true <- Remote.thread_takes_files?(instance, slug) do
      key = Remote.key(instance, slug)
      scope = LinkedThread.file_scope(key, Remote.domain(Store.get(instance)) || :work)
      {:ok, "peer:" <> key, scope, Remote.thread_path(instance, slug)}
    end
  end

  defp composer(slug) do
    with %Thread{kind: :chat} = thread <- Thread.load(slug),
         do:
           {:ok, thread.slug, Thread.image_scope(thread, Runtime.lookup(thread.key)),
            thread_path(thread)}
  end

  # The drawing's own id, so a second try after a lost answer sends it once.
  defp message_id(id) do
    if is_binary(id) and id =~ ~r/\A[a-z0-9]{8,40}\z/,
      do: "drawing-" <> id,
      else: Ecto.UUID.generate()
  end

  # Where it goes: a thread here, a new one, one on a linked machine by
  # peer:<machine>/<slug>, or the decision an agent asked for, one on a linked machine by its
  # row here.
  defp place("new"), do: {:ok, :new}

  defp place("peer:" <> address) do
    with [instance, slug] when slug != "" <- String.split(address, "/", parts: 2),
         %{} <- Store.get(instance) do
      {:ok, {instance, slug}}
    else
      _ -> {:error, "This machine is no longer linked."}
    end
  end

  defp place("decision:peer-" <> _ = target) do
    "decision:" <> id = target

    case Remote.open_decision(id) do
      %Row{} = row -> {:ok, row}
      nil -> {:error, "Already decided elsewhere. Nothing was sent."}
    end
  end

  defp place("decision:" <> id) do
    case Holds.get(id) do
      %Hold{kind: :decision_ask, status: :pending} = hold -> {:ok, hold}
      _ -> {:error, "Already decided elsewhere. Nothing was sent."}
    end
  end

  defp place(slug) when is_binary(slug) do
    case Thread.load(slug) do
      %Thread{} = thread -> {:ok, thread}
      nil -> {:error, "This thread is gone. Pick another one."}
    end
  end

  defp place(_none), do: {:error, "Pick where it goes."}

  defp send_to(:new, mid, chip, comment, picture, _choice) do
    case Threads.create_standalone(%{}, by: :owner) do
      {:ok, thread} -> send_to(Thread.load(thread.id), mid, chip, comment, picture, nil)
      {:error, _reason} -> {:error, "Could not start a thread. Pick one that exists."}
    end
  end

  defp send_to(%Thread{} = thread, mid, chip, comment, picture, _choice) do
    # An untitled thread is named after their words, not after the page.
    if thread.record && comment != "",
      do: Threads.name_from_message(thread.record, comment)

    with {:ok, refs} <- store(Thread.image_scope(thread, Runtime.lookup(thread.key)), picture),
         text = Composer.compose([chip], comment),
         {:ok, _outcome, _session} <- Delivery.send(thread, mid, text, refs),
         do: {:ok, Thread.title(thread)}
  end

  # The machine keeps its own copy of the picture. One out of reach gets the
  # message once it is back, as the composer's own do.
  defp send_to({instance, slug} = place, mid, chip, comment, picture, _choice) do
    peer = Store.get(instance)
    picture = if Remote.pictures?(peer), do: picture
    text = Composer.compose([chip], comment)

    with {:ok, refs} <- store({Remote.domain(peer) || :work, Ecto.UUID.generate()}, picture) do
      body = Map.merge(%{"text" => text, "message_id" => mid}, Kept.picture(refs))

      case Remote.thread_action(instance, slug, :send, body) do
        {:ok, _answer} ->
          {:ok, instance}

        {:error, reason} when reason in [:offline, :timeout, :updating] ->
          Kept.keep(place, mid, text, refs)
          {:ok, "#{instance} once it is back"}

        {:error, {why, words}} when why in [:refused, :closed] ->
          {:error, words}

        {:error, _reason} ->
          {:error, "#{instance} did not take it. Try again."}
      end
    end
  end

  # Their comment is the answer when they picked none, else the note with it.
  # The agent reads the picture from disk.
  defp send_to(%Hold{} = hold, _mid, chip, comment, picture, choice) do
    choice = if is_binary(choice), do: String.trim(choice), else: ""

    if choice == "" and comment == "" do
      {:error, "Pick an answer or write one."}
    else
      key = for {key, %{id: id}} when id == hold.id <- Presence.pending_holds(:all), do: key
      session = hold.session_id && Repo.get(Session, hold.session_id)

      with {:ok, refs} <- store(session && Attachments.scope(session), picture) do
        paths = for %{path: path} <- refs, do: "Their drawing is the picture at `#{path}`."

        note =
          Enum.join(
            [Composer.compose([chip], if(choice == "", do: "", else: comment)) | paths],
            "\n\n"
          )

        answer = if choice == "", do: comment, else: choice

        case Holds.answer_decision(hold.id, answer, note) do
          {:ok, answered} ->
            for key <- key, do: Thread.tell_hold(key, answered)
            {:ok, hold.payload["topic"] || "the decision"}

          {:error, :decided} ->
            {:error, "Already decided elsewhere. Nothing was sent."}

          {:error, _reason} ->
            {:error, "Could not save that decision. Try again."}
        end
      end
    end
  end

  # Its machine keeps the picture and answers the line that stands for it in the words, as for
  # one put into the card's field (ontic.attention.own_words).
  defp send_to(
         %Row{data: %{instance: instance} = data} = row,
         _mid,
         chip,
         comment,
         picture,
         choice
       ) do
    choice = if is_binary(choice), do: String.trim(choice), else: ""

    with true <- (choice != "" or comment != "") || {:error, "Pick an answer or write one."},
         {:ok, files} <- put_picture(instance, data.thread.slug, picture) do
      words = [comment, Composer.compose([chip], "")]
      lines = for %{"id" => id, "name" => name} <- files, do: Words.attached_line(name, id)
      note = Enum.join(Enum.reject(words, &(&1 == "")) ++ lines, "\n\n")
      answer = [decision: "decide", choice: choice, note: note, digest: data.digest]

      case Remote.decide_approval(instance, {row.kind, data.remote_id}, answer) do
        {:ok, "already"} -> {:error, "Already decided elsewhere. Nothing was sent."}
        {:ok, _decided} -> {:ok, data.hold.payload["topic"] || "the decision"}
        {:error, why} -> {:error, Home.remote_refusal(why, "decide", instance)}
      end
    else
      {:error, words} when is_binary(words) -> {:error, words}
      {:error, why} -> {:error, Home.remote_refusal(why, "decide", instance)}
    end
  end

  defp put_picture(_instance, _slug, nil), do: {:ok, []}
  defp put_picture(instance, slug, picture), do: Remote.put_files(instance, slug, [picture])

  defp store(_scope, nil), do: {:ok, []}
  defp store(nil, _picture), do: {:ok, []}

  defp store(scope, %{bytes: bytes, name: name, thumb: thumb}) do
    case Attachments.put(scope, bytes, name, thumb) do
      {:ok, ref} -> {:ok, [ref]}
      _error -> {:error, "The picture could not be saved. Try again."}
    end
  end

  defp picture(%{"png" => %Plug.Upload{path: path, filename: name}} = params) do
    with {:ok, bytes} <- File.read(path),
         {:ok, "png", _width, _height} <- Attachments.inspect_image(bytes),
         do: {:ok, %{path: path, bytes: bytes, name: name, thumb: thumb(params["thumb"])}}
  end

  defp picture(_none), do: {:ok, nil}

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

  # Only Send takes words they selected, and screens them.
  defp sent_chip(json) do
    case is_binary(json) and Jason.decode(json) do
      {:ok, %{"kind" => "quote"} = params} -> Composer.Chip.new("quote", params)
      _ -> chip(json)
    end
  end

  # Words they selected on a page may hold what no message should keep.
  defp screened(%{kind: kind, body: body} = chip) when kind in [:quote, :diff_line] do
    case Ontic.Secrets.screen(body) do
      :clean -> {:ok, chip}
      {:found, findings} -> {:ok, %{chip | body: Ontic.Secrets.redact(body, findings)}}
      {:error, _reason} -> {:error, "The words could not be checked for secrets. Try again."}
    end
  end

  defp screened(chip), do: {:ok, chip}

  defp chip(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, %{"kind" => kind, "path" => _} = params} -> Composer.Chip.new(kind, params)
      _ -> :error
    end
  end

  defp chip(_json), do: :error

  defp image(%{"png" => %Plug.Upload{path: path, filename: name}} = params, scope, _chip) do
    with {:ok, bytes} <- File.read(path),
         {:ok, "png", _width, _height} <- Attachments.inspect_image(bytes),
         {:ok, ref} <- Attachments.put(scope, bytes, name, thumb(params["thumb"])),
         do: {:ok, Map.put(ref, :bytes, byte_size(bytes))}
  end

  # Their words go without a picture when none could be taken.
  defp image(%{"comment" => comment} = params, _scope, chip)
       when not is_map_key(params, "png") and (comment != "" or chip.kind == :element),
       do: {:ok, nil}

  defp image(_params, _scope, _chip), do: :error

  defp thumb(%Plug.Upload{path: path}), do: File.read!(path)
  defp thumb(_none), do: nil

  defp comment(text) when is_binary(text), do: text |> String.trim() |> String.slice(0, 8_192)
  defp comment(_text), do: ""

  defp thread_path(%{slug: slug}), do: ~p"/chat/#{slug}"
end
