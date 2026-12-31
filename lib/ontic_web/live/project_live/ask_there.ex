defmodule OnticWeb.ProjectLive.AskThere do
  @moduledoc """
  What Handover and Backfill ask of a PM that runs on another machine
  (ontic.web.project.req.ask_pm_there).

  The text goes into the PM's thread there as the owner's own message, once and in its own task.
  A PM there has none of the archives and lists of this machine, so what it is asked says where
  they are and that it answers in its thread.
  """
  import Phoenix.LiveView, only: [put_flash: 3, put_private: 3, start_async: 3]

  alias Ontic.Fleet.Remote
  alias OnticWeb.ProjectLive.{Leading, SetUp}
  alias OnticWeb.ThreadLive.Remote, as: Thread

  @type pm :: %{name: String.t(), path: String.t(), machine: String.t() | nil}

  @doc "The PM of the page's project, here or on a machine in reach, with the page of its chat."
  @spec pm(map()) :: pm() | nil
  def pm(%{led_there: nil} = assigns) do
    if lead = assigns.lead_chat || assigns.lead,
      do: %{name: lead.name, path: "/chat/" <> lead.slug, machine: nil}
  end

  def pm(%{led_there: led_there} = assigns) do
    case Leading.there(led_there, SetUp.leads(assigns)) do
      %{path: path, name: name, machine: machine} when path != nil ->
        %{name: name || "The PM", path: path, machine: machine}

      _away ->
        nil
    end
  end

  @doc """
  Sends `text` to the PM there. `said` is what the page says once it arrived, and `before` what
  stands in front of a refusal. The same text again does nothing while it is on its way.
  """
  @spec ask(Phoenix.LiveView.Socket.t(), String.t(), String.t(), String.t()) ::
          Phoenix.LiveView.Socket.t()
  def ask(%{assigns: %{led_there: %{machine: machine}} = assigns} = socket, text, said, before) do
    case pm(assigns) do
      %{path: path} = pm ->
        sent = on_its_way(socket)
        slug = path |> String.split("/") |> List.last() |> URI.decode()
        body = %{"text" => text, "message_id" => Ecto.UUID.generate()}

        if text in sent do
          socket
        else
          socket
          |> put_private(:asked_there, [text | sent])
          |> start_async({:ask_there, pm, said, before, text}, fn ->
            Remote.thread_action(machine, slug, :send, body)
          end)
        end

      nil ->
        its = if before == "", do: "Its", else: "its"
        put_flash(socket, :error, "#{before}#{its} PM runs on #{machine}, which is out of reach.")
    end
  end

  defp on_its_way(socket), do: socket.private[:asked_there] || []

  @doc "What became of it."
  @spec answered(Phoenix.LiveView.Socket.t(), tuple(), term()) :: Phoenix.LiveView.Socket.t()
  def answered(socket, {:ask_there, pm, said, before, text}, result) do
    socket
    |> put_private(:asked_there, List.delete(on_its_way(socket), text))
    |> say(pm, said, before, result)
  end

  defp say(socket, _pm, said, _before, {:ok, {:ok, _took}}), do: put_flash(socket, :info, said)

  # Nobody knows whether it arrived.
  defp say(socket, pm, _said, _before, {:ok, {:error, :timeout}}) do
    words =
      "#{pm.machine} did not answer in time. Look in the thread of #{pm.name} before you ask again."

    put_flash(socket, :error, words)
  end

  defp say(socket, pm, _said, before, result) do
    why =
      case result do
        {:ok, {:error, reason}} -> Thread.act_words(reason, pm.machine)
        _exit -> "Try again."
      end

    put_flash(socket, :error, "#{before}#{pm.name} did not get it. #{why}")
  end
end
