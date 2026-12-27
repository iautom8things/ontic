defmodule OnticWeb.Live.Diagnose do
  @moduledoc """
  Diagnose on every page (ontic.web.shell.req.diagnose_thread). Mounted on
  every LiveView in `live_session :ontic`, it takes the "diagnose" click of
  any `OnticWeb.Components.Controls.diagnose/1` button: it reads the signed
  failure, adds the page it showed on, and navigates to the Diagnose
  agent's thread with it. `OnticWeb.ThreadLive` sends it there as the
  thread's message, starting the session when none is live, so the owner lands
  with the agent at work. Any other event passes on to the page.

  `sign/1` and `verify/1` carry a failure through the button and the URL,
  so what the agent reads is only ever what a page drew.
  """
  import Phoenix.LiveView, only: [attach_hook: 4, push_navigate: 2, put_flash: 3]

  alias Ontic.{Agents, Diagnose, Threads}
  alias OnticWeb.Live.Shell

  @salt "diagnose failure"

  def on_mount(:default, _params, _session, socket),
    do: {:cont, attach_hook(socket, :diagnose, :handle_event, &handle_event/3)}

  defp handle_event("diagnose", %{"failure" => token}, socket) do
    with {:ok, failure} <- verify(token),
         %{} <- Agents.get(Diagnose.slug()) || first_agents() do
      failure = Map.put(failure, :page, failure[:page] || socket.assigns[:current_path])
      query = URI.encode_query(diagnose: sign(failure))
      {:halt, push_navigate(socket, to: Diagnose.path() <> "?" <> query)}
    else
      :error ->
        {:halt,
         put_flash(socket, :error, "That Diagnose button is out of date. Reload the page.")}

      {:error, reason} ->
        {:halt, put_flash(socket, :error, Shell.thread_error(reason))}

      nil ->
        {:halt,
         put_flash(socket, :error, "The Diagnose agent is missing. Restart Ontic to add it.")}
    end
  end

  defp handle_event(_event, _params, socket), do: {:cont, socket}

  # A new install makes its agents with the first thread, Diagnose with them.
  defp first_agents do
    if is_nil(Threads.default_agent()) do
      with {:ok, _agent} <- Threads.with_first_agent(&{:ok, &1}),
           do: Agents.get(Diagnose.slug())
    end
  end

  @doc "A failure signed for a Diagnose button or the thread's URL."
  @spec sign(map()) :: String.t()
  def sign(failure), do: Phoenix.Token.sign(OnticWeb.Endpoint, @salt, Diagnose.failure(failure))

  @doc "The failure a token carries, or :error for anything this page did not sign."
  @spec verify(term()) :: {:ok, Diagnose.failure()} | :error
  def verify(token) when is_binary(token) do
    case Phoenix.Token.verify(OnticWeb.Endpoint, @salt, token, max_age: :infinity) do
      {:ok, %{what: _, error: _} = failure} -> {:ok, failure}
      _invalid -> :error
    end
  end

  def verify(_token), do: :error
end
