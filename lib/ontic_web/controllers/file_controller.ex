defmodule OnticWeb.FileController do
  @moduledoc """
  /files/:source_id on the browser endpoint, behind the login and read only
  (ontic.web.project.req.files_login_read_only): it serves the file
  `Ontic.Files` resolves for a source and writes nothing. Every response
  carries `Content-Security-Policy: sandbox; frame-ancestors 'self'`, so a served page runs no
  script and reaches nothing of Ontic's (ontic.web.project.req.files_sandbox).
  The router answers only GET, and Plug.Head turns HEAD into it. A read of
  the file that macOS refuses answers 403, and one that stalls or fails
  otherwise answers 503, each with what could not be read and why
  (ontic.platform.stalled_read_shown, ontic.platform.refused_read_shown),
  never a hang or a 404.
  """
  use OnticWeb, :controller

  alias Ontic.{Artifacts, Attachments, Files}
  alias Ontic.Fleet.Remote
  alias OnticWeb.LinkedSources

  def show(conn, %{"source_id" => source_id}) do
    conn = file_headers(conn)

    case Files.resolve(source_id) do
      {:ok, file} -> page(conn, file)
      {:error, {why, message}} -> said(conn, status(why), message)
      :error -> said(conn, 404, "Not found")
    end
  end

  # The file of a source of a project on a linked machine, made into a page here as one of this
  # machine is (ontic.web.project.req.linked_sources). Its link names the file.
  def linked_source(conn, %{"instance" => instance, "slug" => slug, "source_id" => id} = params) do
    conn = file_headers(conn)
    name = if is_binary(params["name"]), do: Path.basename(params["name"]), else: "file"
    path = Path.join(System.tmp_dir!(), "ontic-file-" <> Ecto.UUID.generate() <> extension(name))

    offset =
      with "" <> at <- params["at"],
           {at, ""} when at >= 0 <- Integer.parse(at),
           do: at,
           else: (_ -> nil)

    try do
      case LinkedSources.fetch(instance, slug, id, path) do
        :ok -> page(conn, %{path: path, name: name, offset: offset})
        {:error, :not_found} -> said(conn, 404, "Not found")
        {:error, :too_large} -> said(conn, 413, "#{name} is over 16 MB. Open it on #{instance}.")
        {:error, _away} -> said(conn, 503, "#{instance} did not send this file. Try again.")
      end
    after
      File.rm(path)
    end
  end

  defp extension(name),
    do: ~r/\.[A-Za-z0-9]{1,8}\z/ |> Regex.run(name) |> List.wrap() |> Enum.join()

  defp page(conn, file) do
    case Files.page(file) do
      {:ok, {type, body, disposition}} ->
        conn =
          conn
          |> put_resp_content_type(type)
          |> put_resp_header("content-disposition", disposition(disposition, file.name))

        case body do
          {:file, path} -> send_file(conn, 200, path)
          body -> send_resp(conn, 200, body)
        end

      {:error, {why, message}} ->
        said(conn, status(why), message)
    end
  end

  defp said(conn, status, words),
    do: conn |> put_resp_content_type("text/plain") |> send_resp(status, words)

  # A raster image renders inline. An SVG and any file attached by name only
  # downloads, under that name (ontic.web.threads.req.file_attachments), and is
  # sent from disk, so a video of any size never passes through memory.
  def attachment(conn, %{"id" => id} = params) do
    conn = file_headers(conn)

    case Attachments.locate(id, params["thumb"] == "1") do
      {:ok, path, mime} ->
        conn
        |> served_as(mime, params["name"], path)
        |> send_file(200, path)

      {:error, _reason} ->
        conn |> put_resp_content_type("text/plain") |> send_resp(404, "Not found")
    end
  end

  # The same from another of the owner's machines, through this one.
  def remote_attachment(conn, %{"instance" => instance, "id" => id} = params) do
    through(conn, id, params["name"], fn path ->
      Remote.get_file(instance, id, params["thumb"] == "1", path)
    end)
  end

  # An image a linked machine's thread made (ontic.web.threads.req.linked_artifacts).
  def remote_artifact(conn, %{"instance" => instance, "slug" => slug, "key" => key} = params) do
    conn
    |> put_resp_header("cache-control", "private, no-cache")
    |> through(key, nil, &Remote.get_artifact_image(instance, slug, key, params["v"], &1))
  end

  # The same of any thread there, for /artifacts (ontic.artifacts.linked_library).
  def linked_artifact(conn, %{"instance" => instance, "key" => key} = params) do
    conn
    |> put_resp_header("cache-control", "private, no-cache")
    |> through(key, nil, &Remote.get_library_image(instance, key, params["v"], &1))
  end

  def linked_thumb(conn, %{"instance" => instance, "key" => key} = params) do
    theme = if params["theme"] == "dark", do: "dark", else: "light"

    conn
    |> put_resp_header("cache-control", "private, no-cache")
    |> through(key, nil, &Remote.get_library_thumb(instance, key, theme, &1))
  end

  defp through(conn, id, name, read) do
    conn = file_headers(conn)
    path = Path.join(System.tmp_dir!(), "ontic-file-" <> Ecto.UUID.generate() <> Path.extname(id))

    try do
      case read.(path) do
        # A picture that is kept here lies elsewhere.
        {:ok, kept, mime} ->
          conn |> served_as(mime, name, kept) |> send_file(200, kept)

        {:ok, mime} ->
          conn |> served_as(mime, name, path) |> send_file(200, path)

        {:error, _reason} ->
          conn |> put_resp_content_type("text/plain") |> send_resp(404, "Not found")
      end
    after
      File.rm(path)
    end
  end

  # A validated raster image artifact, read only behind the login and keyed
  # strictly by its active artifact node id (ontic.artifacts.file_preview).
  def artifact(conn, %{"id" => id}) do
    conn = file_headers(conn)

    case Artifacts.read_image(id) do
      {:ok, %{bytes: bytes, mime: mime}} ->
        conn
        |> put_resp_header("content-type", mime)
        |> put_resp_header("cache-control", "private, no-cache")
        |> send_resp(200, bytes)

      {:error, _reason} ->
        conn |> put_resp_content_type("text/plain") |> send_resp(404, "Not found")
    end
  end

  # A small picture of an artifact (ontic.artifacts.thumbs). Its address names the
  # version of what it shows, so the browser may keep it.
  def artifact_thumb(conn, %{"id" => id} = params) do
    conn = file_headers(conn)

    case Artifacts.Thumbs.locate(id, params["theme"], params["v"]) do
      {:ok, path} ->
        conn
        |> put_resp_header("content-type", "image/png")
        |> put_resp_header("cache-control", "private, max-age=86400")
        |> send_file(200, path)

      {:error, :not_found} ->
        conn |> put_resp_content_type("text/plain") |> send_resp(404, "Not found")
    end
  end

  @inline ~w(image/png image/jpeg image/gif image/webp)

  # Only `Attachments.href/1` of a file carries a name.
  defp served_as(conn, mime, nil, _path) when mime in @inline,
    do: put_resp_header(conn, "content-type", mime)

  defp served_as(conn, mime, name, path) do
    type =
      case mime do
        "text/plain" -> "text/plain; charset=utf-8"
        "image/svg+xml" when name == nil -> mime
        _ -> "application/octet-stream"
      end

    name =
      if is_binary(name) and String.trim(name) != "",
        do: Path.basename(name),
        else: "attachment" <> Path.extname(path)

    conn
    |> put_resp_header("content-type", type)
    |> put_resp_header("content-disposition", disposition("attachment", name))
  end

  defp file_headers(conn) do
    conn
    |> put_resp_header("content-security-policy", "sandbox; frame-ancestors 'self'")
    |> put_resp_header("x-content-type-options", "nosniff")
  end

  defp status(why) when why in [:eacces, :eperm], do: 403
  defp status(_why), do: 503

  defp disposition(kind, name) do
    ascii = String.replace(name, ~r/[^\x20-\x7e]|["\\]/, "_")

    ~s(#{kind}; filename="#{ascii}"; filename*=UTF-8''#{URI.encode(name, &URI.char_unreserved?/1)})
  end
end
