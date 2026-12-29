defmodule OnticWeb.AnswerFileController do
  @moduledoc """
  Takes a picture or a file the owner puts into the field of a card that waits for them
  (ontic.attention.own_words): its bytes are the body, its name a parameter. It answers the line
  that stands for it in the words (`Ontic.Holds.Words`). The machine of the card keeps the file,
  so one for a linked machine goes on to its thread there.
  """
  use OnticWeb, :controller

  alias Ontic.{Attachments, Holds, Repo}
  alias Ontic.Fleet.{Remote, Store}
  alias Ontic.Holds.{Hold, Words}
  alias Ontic.Sessions.Session

  def create(conn, %{"hold" => id, "name" => name}) when is_binary(name) do
    with %Hold{session_id: "" <> sid} <- Holds.get(id),
         %Session{} = session <- Repo.get(Session, sid) do
      take(conn, &Attachments.receive_file(Attachments.scope(session), &1, name))
    else
      _gone -> refuse(conn, "This card is no longer here.")
    end
  end

  def linked(conn, %{"instance" => instance, "slug" => slug, "name" => name})
      when is_binary(name) do
    if Remote.own_words?(Store.get(instance)),
      do: take(conn, &send_on(instance, slug, &1, name)),
      else: refuse(conn, "#{instance} runs an older Ontic that takes no files here.")
  end

  defp send_on(instance, slug, path, name) do
    case Remote.put_files(instance, slug, [%{path: path, name: name}]) do
      {:ok, [%{"id" => id, "name" => name}]} -> {:ok, %{id: id, name: name}}
      {:error, {:refused, words}} -> {:refused, words}
      _none -> {:refused, "#{instance} did not take the file. Try again."}
    end
  end

  defp take(conn, store) do
    path = Path.join(System.tmp_dir!(), "ontic-answer-" <> Ecto.UUID.generate())

    try do
      with {:ok, {:ok, conn}} <- File.open(path, [:write, :binary, :exclusive], &save(conn, &1)),
           {:ok, %{id: id, name: name}} <- store.(path) do
        json(conn, %{name: name, line: Words.attached_line(name, id)})
      else
        {:refused, words} -> refuse(conn, words)
        {:ok, {:error, reason}} -> refuse(conn, Attachments.file_message(reason))
        {:error, reason} -> refuse(conn, Attachments.file_message(reason))
      end
    after
      File.rm(path)
    end
  end

  # Any size goes, as in the message field of a thread. A full disk ends it with words.
  defp save(conn, device) do
    with {read, bytes, conn} when read in [:ok, :more] <- read_body(conn, length: 1_000_000),
         :ok <- IO.binwrite(device, bytes) do
      if read == :more, do: save(conn, device), else: {:ok, conn}
    end
  end

  defp refuse(conn, words), do: conn |> put_status(422) |> json(%{error: words})
end
