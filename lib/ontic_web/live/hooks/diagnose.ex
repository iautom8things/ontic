defmodule OnticWeb.Live.Diagnose do
  @moduledoc """
  Ask Operator on every page (ontic.web.shell.req.diagnose_thread). Mounted on
  every LiveView in `live_session :ontic`, it takes the "diagnose" click of
  any `OnticWeb.Components.Controls.diagnose/1` button: it reads the signed
  failure, adds the page it showed on, and navigates to the Operator's
  thread with it. `OnticWeb.ThreadLive` sends it there as the
  thread's message, starting the session when none is live, so the owner lands
  with the agent at work. A failure of a linked machine (`:there`) goes to the
  Operator there in the same way. Any other event passes on to the page.

  It also leads the Operator's old address, `diagnose`, to today's: its chat and its
  page here, and its chat on a linked machine that has it under the new one.

  `sign/1` and `verify/1` carry a failure through the button and the URL,
  so what the agent reads is only ever what a page drew.
  """
  import Phoenix.LiveView, only: [attach_hook: 4, push_navigate: 2, push_patch: 2, put_flash: 3]

  alias Ontic.{Agents, Diagnose, Operator, Threads}
  alias Ontic.Agents.Agent
  alias Ontic.Fleet.Remote
  alias OnticWeb.Live.Shell

  @salt "diagnose failure"

  def on_mount(:default, _params, _session, socket) do
    {:cont,
     socket
     |> attach_hook(:diagnose, :handle_event, &handle_event/3)
     |> attach_hook(:operator_address, :handle_params, &handle_params/3)}
  end

  defp handle_params(%{"slug" => "diagnose"}, uri, socket) do
    uri = URI.parse(uri)

    case today(String.split(uri.path, "/", trim: true)) do
      nil -> {:cont, socket}
      path -> {:halt, push_patch(socket, to: path <> query(uri), replace: true)}
    end
  end

  defp handle_params(_params, _uri, socket), do: {:cont, socket}

  defp query(%URI{query: nil}), do: ""
  defp query(%URI{query: query}), do: "?" <> query

  defp today([page, "diagnose" | rest]) when page in ["chat", "agents"] do
    # An agent that has the old address itself keeps it.
    with %Agent{slug: slug} when slug != "diagnose" <- Agents.get("diagnose"),
         do: "/" <> Enum.join([page, slug | rest], "/"),
         else: (_ -> nil)
  end

  defp today(["instances", machine, "chat", "diagnose"]) do
    slugs = for a <- Remote.agents(), a.instance == URI.decode(machine), do: a.slug

    if "operator" in slugs and "diagnose" not in slugs,
      do: Remote.thread_path(URI.decode(machine), "operator")
  end

  defp today(_path), do: nil

  defp handle_event("diagnose", %{"failure" => token}, socket) do
    case verify(token) do
      {:ok, %{there: machine} = failure} -> {:halt, ask_there(socket, machine, failure)}
      _here -> ask_here(socket, token)
    end
  end

  defp handle_event(_event, _params, socket), do: {:cont, socket}

  # What failed on a linked machine goes to the Operator there, on its own thread's page
  # (`OnticWeb.ThreadLive.Remote`).
  defp ask_there(socket, machine, failure) do
    case Operator.asked_from_here?(machine) && Operator.handle(machine) do
      "" <> _ = handle ->
        slug = String.replace_prefix(handle, machine <> "/", "")
        query = URI.encode_query(diagnose: sign(failure))
        push_navigate(socket, to: Remote.thread_path(machine, slug) <> "?" <> query)

      _none ->
        put_flash(socket, :error, "The Operator on #{machine} cannot be asked from here now.")
    end
  end

  defp ask_here(socket, token) do
    with {:ok, failure} <- verify(token),
         %{} <- Operator.agent() || first_agents() do
      failure = Map.put(failure, :page, failure[:page] || socket.assigns[:current_path])
      query = URI.encode_query(diagnose: sign(failure))
      {:halt, push_navigate(socket, to: Operator.path() <> "?" <> query)}
    else
      :error ->
        {:halt, put_flash(socket, :error, "That button is out of date. Reload the page.")}

      {:error, reason} ->
        {:halt, put_flash(socket, :error, Shell.thread_error(reason))}

      nil ->
        {:halt, put_flash(socket, :error, "The Operator is missing. Restart Ontic to add it.")}
    end
  end

  # A new install makes its agents with the first thread, the Operator with them.
  defp first_agents do
    if is_nil(Threads.default_agent()) do
      with {:ok, _agent} <- Threads.with_first_agent(&{:ok, &1}),
           do: Operator.agent()
    end
  end

  @doc "A failure signed for an Ask Operator button or the thread's URL."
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
