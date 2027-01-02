defmodule OnticWeb.ProjectLive.SetUp do
  @moduledoc """
  Sets the project up on a linked machine from its page (ontic.web.project.req.set_up_there).

  The page asks each online machine that serves the project's domain once, unless its
  snapshot already names a lead there. Each answer comes from its own task, so a slow
  machine holds up nobody. A click sets the project up once. Nothing here retries.
  """
  import Phoenix.Component, only: [assign: 2, update: 3]
  import Phoenix.LiveView, only: [connected?: 1, start_async: 3]

  alias Ontic.Fleet.{Reach, Remote}
  alias Ontic.Projects.{LeadPin, Project}
  alias OnticWeb.ProjectLive.FactsLine

  @typedoc "What a machine said: whether the button shows, its lead's chat and one sentence."
  @type place :: %{
          button?: boolean(),
          busy?: boolean(),
          lead: Remote.there() | nil,
          say: String.t() | nil
        }

  @quiet %{button?: false, busy?: false, lead: nil, say: nil}

  @doc "Asks the machines the page has not asked yet. `peer_leads` must be set."
  def ask(socket, %Project{archived_at: nil} = project) do
    online = Remote.thread_machines(project.domain)
    socket = assign(socket, set_up_online: online)

    if connected?(socket) do
      led = Enum.map(socket.assigns.peer_leads, & &1.instance)
      asked = Map.keys(socket.assigns.set_up_places)
      Enum.reduce(online -- (led ++ asked), socket, &ask(&2, &1, project))
    else
      socket
    end
  end

  def ask(socket, _archived), do: assign(socket, set_up_online: [])

  defp ask(socket, instance, project) do
    socket
    |> put(instance, @quiet)
    |> start_async({:project_offer, instance}, fn -> Remote.project_offer(instance, project) end)
  end

  @doc "One click on Set up. A machine that offered nothing, or works on it already, gets no call."
  def run(%{assigns: %{project: project, set_up_places: places}} = socket, instance) do
    case places do
      %{^instance => %{button?: true, busy?: false} = place} ->
        socket
        |> put(instance, %{place | busy?: true})
        |> FactsLine.await(instance)
        |> start_async({:set_up_project, instance}, fn ->
          Remote.set_up_project(instance, project)
        end)

      _no_offer ->
        socket
    end
  end

  @doc "Keeps the answer of one machine."
  def answered(socket, {kind, instance}, {:ok, answer}) do
    place =
      case {answer, LeadPin.read(socket.assigns.project)} do
        # This machine leads it, so that one needs no lead and nothing is left to set up.
        {{:ok, {:there, %{lead: nil}}}, %{here?: true}} -> @quiet
        _to_say -> place(kind, answer, instance)
      end

    put(socket, instance, place)
  end

  def answered(socket, {kind, instance}, {:exit, _reason}),
    do: put(socket, instance, place(kind, {:error, :offline}, instance))

  @doc """
  Why `instance` did not set up a project that was just made (`OnticWeb.NewProjectLive.Launch`), or nil
  when nothing is left to say.
  """
  @spec refused({:ok, term()} | {:exit, term()}, String.t()) :: String.t() | nil
  def refused({:ok, answer}, instance), do: place(:set_up_project, answer, instance).say
  def refused({:exit, _reason}, instance), do: refused({:ok, {:error, :offline}}, instance)

  defp put(socket, instance, place),
    do: update(socket, :set_up_places, &Map.put(&1, instance, place))

  defp place(:project_offer, answer, name) do
    case answer do
      {:ok, :can} -> offer("#{name} does not have this project yet.")
      {:ok, {:there, there}} -> there(there, name)
      {:ok, {:cannot, why}} -> %{@quiet | say: why}
      {:error, {:refused, why}} -> %{@quiet | say: why}
      {:error, :updating} -> %{@quiet | say: updating(name)}
      {:error, :timeout} -> %{@quiet | say: "#{name} did not answer in time."}
      {:error, _offline} -> @quiet
    end
  end

  defp place(:set_up_project, answer, name) do
    case answer do
      {:ok, %{lead: nil}, note} ->
        %{@quiet | say: note || "#{name} has this project now."}

      {:ok, there, nil} ->
        there(there, name)

      {:ok, there, note} ->
        %{there(there, name) | say: note}

      {:error, {:refused, why}} ->
        offer(why)

      {:error, :updating} ->
        %{@quiet | say: updating(name)}

      {:error, :timeout} ->
        offer("#{name} did not answer in time. It may have worked. A second click is safe.")

      {:error, _offline} ->
        offer(Reach.why(name, "#{name} is offline. Check its connection."))
    end
  end

  defp there(%{lead: nil}, name), do: offer("#{name} has this project without a PM.")
  defp there(there, _name), do: %{@quiet | lead: there}

  defp offer(say), do: %{@quiet | button?: true, say: say}
  defp updating(name), do: "Update Ontic on #{name} to set up projects there."

  @doc """
  Every lead the linked machines have for the project: from their snapshots, then those a
  machine named in its answer before its snapshot does. Of these the state is not known yet.
  """
  def leads(assigns) do
    named =
      for {instance, %{lead: %{lead: lead} = there}} <- shown(assigns) do
        %{
          key: Remote.key(instance, lead.slug),
          instance: instance,
          name: lead.name,
          path: lead.path,
          project_slug: there.slug,
          mark: nil,
          presence: nil,
          harness: nil,
          unread_reply?: false,
          down: false,
          heard_at: nil
        }
      end

    assigns.peer_leads ++ named
  end

  @doc "The rows with a sentence, by machine."
  def rows(assigns) do
    for {instance, %{say: say} = place} when say != nil <- shown(assigns),
        do: Map.put(place, :instance, instance)
  end

  # A note about the board stays when the snapshot names the new lead.
  defp shown(%{set_up_places: places, set_up_online: online, peer_leads: leads}) do
    led = Enum.map(leads, & &1.instance)

    for name <- online, place = places[name] do
      if name in led, do: {name, %{place | lead: nil, button?: false}}, else: {name, place}
    end
  end
end
