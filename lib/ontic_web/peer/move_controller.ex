defmodule OnticWeb.Peer.MoveController do
  @moduledoc """
  A thread that moves between two of the owner's machines
  (ontic.runtime.session.req.thread_away), behind the operator key.

    * `GET /peer/v1/operator/threads/:slug/conversation` answers the file the thread's harness
      keeps its conversation in, with its size in `x-ontic-size`, or 204 for none.
    * `POST /peer/v1/operator/moves/:id/conversation` keeps such a file for the move `id`.
    * `POST /peer/v1/operator/moves/:id` makes the thread here (`Ontic.Threads.Away.arrive/5`)
      and answers its slug. The same move asked twice answers the same thread.

  A thread and a project outside the domains the calling machine may see get 403.
  """
  use OnticWeb, :controller

  alias Ontic.{Projects, Threads}
  alias Ontic.Threads.{Away, Place}
  alias OnticWeb.Live.Shell
  alias OnticWeb.Peer.Scope
  alias OnticWeb.ThreadLive.Thread

  @outside "This thread is outside the domains this machine shares with yours."

  def conversation(conn, %{"slug" => slug}) do
    with %Thread{record: %Threads.Thread{} = record} = thread <- Thread.load(slug),
         {:domain, true} <- {:domain, Scope.shared?(conn, Thread.domain(thread))},
         {:ok, path} <- Away.conversation(Place.last(record)) do
      size = File.stat!(path).size

      conn
      |> put_resp_content_type("application/x-ndjson", nil)
      |> put_resp_header("x-ontic-size", to_string(size))
      |> send_file(200, path, 0, size)
    else
      {:domain, false} -> refuse(conn, 403, @outside)
      :none -> send_resp(conn, 204, "")
      _none -> refuse(conn, 404, "No thread is called #{slug} here.")
    end
  end

  def keep(conn, %{"id" => id}) do
    case kept(id) do
      {:ok, path} ->
        File.mkdir_p!(Path.dirname(path))
        Away.sweep_arriving()

        conn
        |> save(path, "#{path}.#{System.unique_integer([:positive])}")
        |> json(%{"kept" => true})

      :error ->
        refuse(conn, 422, "This move has no id.")
    end
  end

  def arrive(conn, %{"id" => id, "pack" => %{} = pack} = params) do
    with {:ok, path} <- kept(id),
         file = if(params["file"] == true, do: path),
         true <- file == nil or File.regular?(file),
         {:ok, project} <- project(conn, params["project"]),
         from = conn.assigns.peer_name,
         {:ok, thread} <- Away.arrive(id, pack, project, file, name(params["from"]) || from) do
      if file, do: File.rm(file)
      Shell.moved(thread)
      json(conn, %{"slug" => thread.id})
    else
      {:error, words} -> conn |> forget(id) |> refuse(422, words)
      :outside -> conn |> forget(id) |> refuse(403, @outside)
      _incomplete -> refuse(conn, 422, "The conversation did not arrive. Move the thread again.")
    end
  end

  def arrive(conn, _params), do: refuse(conn, 422, "This move brings no thread.")

  defp project(conn, nil) do
    if Threads.standalone_domain() in conn.assigns.peer_domains, do: {:ok, nil}, else: :outside
  end

  defp project(conn, slug) when is_binary(slug) do
    case Projects.get_by_slug(slug, as: :owner) do
      %{domain: domain} = project ->
        if domain in conn.assigns.peer_domains, do: {:ok, project}, else: :outside

      nil ->
        {:error, "There is no project #{slug} here any more."}
    end
  end

  defp project(_conn, _other), do: :outside

  defp name(name) when is_binary(name) and name != "", do: String.slice(name, 0, 60)
  defp name(_none), do: nil

  defp kept(id) do
    with {:ok, id} <- Ontic.UUID.cast_text(id), do: {:ok, Away.arriving(id)}
  end

  # A refused move ends, so nothing asks for its conversation again.
  defp forget(conn, id) do
    with {:ok, path} <- kept(id), do: File.rm(path)
    conn
  end

  # The same move can be sent twice at once, so each is written to a file of its own first.
  defp save(conn, path, part) do
    {:ok, conn} = File.open(part, [:write, :binary], &write(conn, &1))
    File.rename!(part, path)
    conn
  after
    File.rm(part)
  end

  defp write(conn, device) do
    case read_body(conn, length: 1_000_000) do
      {:more, bytes, conn} ->
        :ok = IO.binwrite(device, bytes)
        write(conn, device)

      {:ok, bytes, conn} ->
        :ok = IO.binwrite(device, bytes)
        conn

      {:error, reason} ->
        raise "the other machine stopped sending: #{inspect(reason)}"
    end
  end

  defp refuse(conn, status, words),
    do: conn |> put_status(status) |> json(%{error: words})
end
