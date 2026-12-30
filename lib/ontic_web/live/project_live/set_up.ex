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
  alias OnticWeb.ProjectLive.{FactsLine, Form}

  # The owner still types: a machine hears of the new project after a rest.
  @rest_ms 400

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

  ## The new project's form (ontic.web.project.req.set_up_from_form)

  @doc """
  Reads the project the form would make. When it changed, the machines are asked again once
  the owner stops typing, and until then the rows stay as they were.
  """
  def draft(socket, changeset) do
    draft = if changeset.valid?, do: struct(Project, Form.create_attrs(changeset))
    key = draft && Map.take(draft, [:name, :slug, :domain, :workdir])

    cond do
      key == socket.assigns.set_up_key ->
        socket

      is_nil(draft) ->
        assign(socket, set_up_key: nil, set_up_draft: nil, set_up_online: [], set_up_places: %{})

      true ->
        online = Remote.thread_machines(draft.domain)
        if online != [], do: Process.send_after(self(), {:set_up_ask, key}, @rest_ms)
        assign(socket, set_up_key: key, set_up_draft: draft, set_up_online: online)
    end
  end

  @doc "Asks every machine about the draft, unless the owner typed on."
  def ask_draft(%{assigns: %{set_up_key: key, set_up_draft: draft}} = socket, key)
      when draft != nil do
    Enum.reduce(socket.assigns.set_up_online, socket, fn instance, socket ->
      start_async(socket, {:draft_offer, instance}, fn ->
        {key, Remote.project_offer(instance, draft)}
      end)
    end)
  end

  def ask_draft(socket, _typed_on), do: socket

  @doc "Keeps the answer about the draft, unless the form holds another one by now."
  def draft_answered(socket, instance, {:ok, {key, answer}}) do
    if key == socket.assigns.set_up_key,
      do: put(socket, instance, place(:project_offer, answer, instance)),
      else: socket
  end

  def draft_answered(socket, instance, {:exit, _reason}), do: put(socket, instance, @quiet)

  @doc "The machines the owner ticked, from the form's params."
  def ticked(%{"set_up" => %{} = ticks}), do: for({name, "true"} <- ticks, do: name)
  def ticked(_params), do: []

  @doc """
  Sets the project the form just made up on the ticked machines, and says whether one of
  them is asked. `set_up_waits` holds those that have not answered.
  """
  def run_ticked(socket, project) do
    online = Remote.thread_machines(project.domain)

    machines =
      for name <- socket.assigns.set_up_ticked, name in online, do: name

    socket = assign(socket, set_up_waits: machines)

    {machines != [],
     Enum.reduce(machines, socket, fn instance, socket ->
       start_async(socket, {:set_up_new, instance, project.slug}, fn ->
         Remote.set_up_project(instance, project)
       end)
     end)}
  end

  @doc """
  Sets the project the form just made up on `machine`, which makes its PM since none is here,
  and picks that machine to run it.
  """
  def run_pm(socket, project, machine) do
    socket
    |> assign(set_up_waits: [machine], set_up_ticked: socket.assigns.set_up_ticked -- [machine])
    |> start_async({:new_pm_there, machine, project}, fn ->
      with {:ok, _there, note} <- Remote.set_up_project(machine, project),
           {:ok, project} <- Remote.take_lead(machine, project),
           do: {:ok, project, note}
    end)
  end

  @doc "One ticked machine answered: the sentence to show, when it did not all work."
  def new_answered(socket, instance, result) do
    answer = with {:exit, _reason} <- result, do: {:ok, {:error, :offline}}
    {:ok, answer} = answer
    # With no lead there and no note it all worked, since the new project is led from here.
    say =
      if not match?({:ok, %{lead: nil}, nil}, answer),
        do: place(:set_up_project, answer, instance).say

    {update(socket, :set_up_waits, &List.delete(&1, instance)), say}
  end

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

  @doc """
  The rows with a sentence, by machine. The one that gets the new PM (`pm_there`) is set up
  with it, so it has nothing left to tick.
  """
  def rows(assigns, pm_there \\ nil) do
    for {instance, %{say: say} = place} when say != nil <- shown(assigns),
        not (place.button? and instance == pm_there),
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
