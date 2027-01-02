defmodule OnticWeb.NewProjectLive.Places do
  @moduledoc """
  The linked machines a new project can be set up on too (ontic.web.project.req.set_up_from_form).

  Once the wizard holds a project it could make, each machine in reach that serves its domain is asked
  what it has of it, a moment after the last change and in a task of its own. An answer about an earlier
  draft is dropped. A machine with a checkout starts switched on. One that would clone the repo first
  waits for the owner.
  """
  import Phoenix.Component, only: [update: 3]
  import Phoenix.LiveView, only: [start_async: 3]

  alias Ontic.Fleet.{Protocol, Reach, Remote, Shown, Store}
  alias Ontic.Projects.{Clones, Project}
  alias OnticWeb.LinkedFolders
  alias OnticWeb.NewProjectLive.Wizard

  # How long the owner rests before the machines are asked.
  @rest_ms 400

  @typedoc """
  What a machine has of the project: a checkout (`:ready`), the project itself (`:there`), the folder
  it starts in (`:folder`), a PM for it (`:led`), room for a clone (`:clone`), no copy of it
  (`:bare`), or a reason against it (`:no`). `nil` until it answered.
  """
  @type place :: %{
          kind: :ready | :there | :folder | :led | :clone | :bare | :no,
          say: String.t(),
          extra: map(),
          lead: map() | nil
        }

  @type t :: %{
          key: term(),
          draft: Project.t() | nil,
          machines: [String.t()],
          closed: [{String.t(), atom()}],
          found: %{String.t() => place()}
        }

  @spec new() :: t()
  def new, do: %{key: nil, draft: nil, machines: [], closed: [], found: %{}}

  @doc "Reads the machines for the picked domain, and has them asked when the project changed."
  def draft(%{assigns: %{wizard: wizard}} = socket) do
    domain = Wizard.domain(wizard)
    attrs = Wizard.attrs(wizard)
    key = attrs && {Map.take(attrs, [:name, :slug, :domain, :workdir, :repo_key]), there(wizard)}

    update(socket, :places, fn places ->
      places = %{places | machines: machines(domain), closed: closed(domain)}

      cond do
        key == places.key ->
          places

        attrs == nil ->
          %{places | key: nil, draft: nil, found: %{}}

        true ->
          if places.machines != [], do: Process.send_after(self(), {:ask_places, key}, @rest_ms)
          %{places | key: key, draft: struct(Project, attrs)}
      end
    end)
  end

  @doc "Asks again without waiting, when a machine came into reach or left."
  def refresh(socket) do
    before = socket.assigns.places.machines
    socket = draft(socket)
    %{machines: machines, key: key} = socket.assigns.places
    if key, do: ask(socket, key, machines -- before), else: socket
  end

  defp machines(nil), do: []
  defp machines(domain), do: Remote.thread_machines(domain)

  # Machines in reach that take projects of the other domain alone.
  defp closed(nil), do: []

  defp closed(domain) do
    for %{enabled: true, status: :online, allowed_domains: [only]} = peer <- Shown.list(),
        only != domain and not Store.reads_only?(peer),
        do: {peer.name, only}
  end

  @doc "Asks every machine about the draft, unless the owner typed on."
  def ask(socket, key), do: ask(socket, key, socket.assigns.places.machines)

  defp ask(
         %{assigns: %{places: %{key: key, draft: %{} = draft}, wizard: wizard}} = socket,
         key,
         machines
       ) do
    there = there(wizard)

    Enum.reduce(machines, socket, fn machine, socket ->
      start_async(socket, {:place, machine}, fn ->
        {key, read(machine, draft, wizard.source, there)}
      end)
    end)
  end

  defp ask(socket, _typed_on, _machines), do: socket

  @doc "Keeps what a machine said, unless the draft is another one by now."
  def answered(socket, machine, {:ok, {key, place}}) do
    if key == socket.assigns.places.key,
      do: update(socket, :places, &put_in(&1.found[machine], place)),
      else: socket
  end

  def answered(socket, _machine, {:exit, _reason}), do: socket

  @doc "What `machine` is told beside the project: its folder there, when no repository says which one."
  @spec extra(Wizard.t(), t(), String.t()) :: map()
  def extra(wizard, places, machine) do
    known = with(%{extra: extra} <- places.found[machine], do: extra, else: (_none -> %{}))
    no_pm = if wizard.pm == "none", do: %{"no_pm" => true}, else: %{}
    known |> Map.merge(folder(there(wizard), machine)) |> Map.merge(no_pm)
  end

  defp folder({machine, path}, machine), do: %{"folder" => path}
  defp folder(_elsewhere, _machine), do: %{}

  # The folder on a linked machine that the project starts in, when no repository says which one it is.
  defp there(%{source: %{here?: false, machine: machine, path: path, key: nil}}),
    do: {machine, path}

  defp there(_here_or_known), do: nil

  ## What a machine has

  defp read(machine, draft, source, there) do
    extra = folder(there, machine)

    case Remote.project_offer(machine, draft, extra) do
      {:ok, :can} when extra != %{} ->
        place(:folder, "The folder is there.", extra)

      {:ok, :can} ->
        can(machine, source)

      {:ok, {:there, %{lead: nil}}} ->
        place(:there, "It has this project without a PM.", extra)

      {:ok, {:there, %{lead: lead}}} ->
        Map.put(place(:led, "#{lead.name} runs it there."), :lead, lead)

      {:ok, {:cannot, why}} ->
        clone(machine, draft, why)

      {:error, {:refused, why}} ->
        place(:no, why)

      {:error, :updating} ->
        place(:no, "Update Ontic on #{machine} to set up projects there.")

      {:error, :timeout} ->
        place(:no, "#{machine} did not answer in time.")

      {:error, _offline} ->
        place(:no, Reach.why(machine, "#{machine} is offline. Check its connection."))
    end
  end

  defp can(machine, %{key: "" <> _} = source),
    do: place(:ready, "Checkout found" <> at(machine, source))

  defp can(_machine, nil),
    do: place(:bare, "No folder to copy. Its PM and threads can work there.")

  defp can(_machine, source),
    do: place(:bare, "The folder stays on #{source.machine}. Threads can work there without it.")

  # Most people keep a repo in the same place on every machine. Elsewhere it has no path here.
  defp at(machine, %{shown: shown, key: key}) do
    with true <- String.starts_with?(shown, "~"),
         {:ok, %{folder: folder}} <- LinkedFolders.read(machine, shown),
         ^key <- Wizard.key(folder) do
      " at " <> folder.display_path
    else
      _elsewhere -> ""
    end
  end

  # Only a machine without a checkout makes Git here say where the repo comes from and how big it is.
  defp clone(machine, draft, why) do
    with true <- Protocol.knows?(Store.get(machine), :project_clone),
         %{url: url, bytes: bytes} <- Clones.source(draft),
         extra = %{"clone_url" => url, "clone_bytes" => bytes},
         {:ok, :clone} <- Remote.project_offer(machine, draft, extra) do
      extra = Map.put(extra, "clone_id", Ecto.UUID.generate())
      place(:clone, "Will clone repo · ~#{Clones.size(bytes)}", extra)
    else
      {:ok, {:cannot, why}} -> place(:no, why)
      _no_clone -> place(:no, why)
    end
  end

  defp place(kind, say, extra \\ %{}), do: %{kind: kind, say: say, extra: extra, lead: nil}

  ## What the owner picked

  @doc "The machine that runs the PM, when the wizard makes one: the picked one, else the folder's, else this one."
  @spec host(Wizard.t(), t()) :: String.t()
  def host(wizard, places) do
    can = hosts(wizard, places)
    folder = wizard.source && wizard.source.machine

    cond do
      wizard.pm != "new" -> wizard.here
      wizard.host in can -> wizard.host
      folder in can -> folder
      true -> wizard.here
    end
  end

  @doc "The machines that can run the PM. One that would not take the project is none of them."
  @spec hosts(Wizard.t(), t()) :: [String.t()]
  def hosts(wizard, places) do
    [wizard.here | Enum.reject(places.machines, &match?(%{kind: :no}, places.found[&1]))]
  end

  @doc "The machine whose PM runs the project already, so that none is made, or nil."
  @spec led(t()) :: %{machine: String.t(), lead: map()} | nil
  def led(places) do
    Enum.find_value(places.machines, fn machine ->
      case places.found[machine] do
        %{kind: :led, lead: lead} -> %{machine: machine, lead: lead}
        _not_led -> nil
      end
    end)
  end

  @doc "Whether the project is set up on `machine` too. The machine with its folder always gets it."
  @spec on?(Wizard.t(), t(), String.t()) :: boolean()
  def on?(wizard, places, machine) do
    kind = (places.found[machine] || %{kind: nil}).kind

    knows?(wizard, machine) and
      (folder?(wizard, machine) or
         (kind in [:ready, :there, :clone, :bare] and
            Map.get(wizard.ticks, machine, kind in [:ready, :there])))
  end

  @doc "Whether the picked folder is on `machine`."
  @spec folder?(Wizard.t(), String.t()) :: boolean()
  def folder?(%{source: %{machine: machine}}, machine), do: true
  def folder?(_wizard, _machine), do: false

  @doc "Why the project cannot be made on the machine with its folder, in a few words, or nil."
  @spec blocked(Wizard.t(), t()) :: String.t() | nil
  def blocked(wizard, places) do
    with %{here?: false, machine: machine} <- wizard.source do
      if match?(%{kind: :no}, places.found[machine]) or not knows?(wizard, machine),
        do: "#{machine} cannot take it",
        else: nil
    else
      _here_or_none -> nil
    end
  end

  @doc "Whether `machine` can set a project up that has no PM."
  @spec knows?(Wizard.t(), String.t()) :: boolean()
  def knows?(%{pm: "none"}, machine), do: Protocol.knows?(Store.get(machine), :project_folder)
  def knows?(_wizard, _machine), do: true

  @doc "The machines the project is set up on beside the one that runs its PM."
  @spec ticked(Wizard.t(), t()) :: [String.t()]
  def ticked(wizard, places) do
    host = host(wizard, places)
    for machine <- places.machines, machine != host and on?(wizard, places, machine), do: machine
  end
end
