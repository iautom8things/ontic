defmodule OnticWeb.NewProjectLive.Launch do
  @moduledoc """
  Makes the project that the wizard holds (ontic.web.project.req.new_project): its folder, the project
  with its PM, then the same project on the picked machines. The page shows each step as it goes, and
  the project's page opens once the last machine answered.

  What was made stays when a later step fails, and the project's page says what did not work.
  """
  import Phoenix.Component, only: [assign: 2, update: 3]
  import Phoenix.LiveView, only: [push_navigate: 2, put_flash: 3, start_async: 3]

  require Logger

  alias Ontic.{Bw, Handover, Projects}
  alias Ontic.Fleet.Remote
  alias Ontic.Projects.{BoardLinks, Lead}
  alias OnticWeb.NewProjectLive.{Folders, Places, Wizard}
  alias OnticWeb.ProjectLive.{Leading, SetUp}

  # How often a machine that clones is asked whether it is done.
  @clone_ms to_timeout(second: 2)

  @typedoc "One line of the list that the owner sees while it runs."
  @type step :: %{key: term(), title: String.t(), detail: String.t() | nil}
  @type t :: %{
          steps: [step()],
          done: [term()],
          project: Projects.Project.t() | nil,
          waits: [String.t()],
          said: [String.t()],
          failed: [String.t()]
        }

  @doc "Starts. A second call meanwhile does nothing."
  def start(%{assigns: %{run: nil, wizard: wizard}} = socket) do
    socket =
      assign(socket,
        error: nil,
        run: %{
          steps: steps(socket.assigns),
          done: [],
          project: nil,
          waits: [],
          said: [],
          failed: []
        }
      )

    case wizard.source do
      %{new?: true} = source ->
        %{entry: parent} = wizard.parent
        opts = [git: source.git?, bw: source.bw?]
        name = Wizard.folder_name(wizard)

        start_async(socket, :make_folder, fn ->
          Folders.make(source.machine, parent.path, name, opts)
        end)

      _there_or_none ->
        project(socket)
    end
  end

  def start(socket), do: socket

  defp steps(%{wizard: wizard, places: places}) do
    name = wizard.fields["name"]
    host = Places.host(wizard, places)
    source = wizard.source

    [
      if(match?(%{new?: true}, source),
        do: %{
          key: :folder,
          title: "Making the folder",
          detail: "#{source.shown} on #{source.machine}"
        }
      ),
      %{key: :project, title: "Creating #{name}", detail: "/projects/" <> wizard.fields["slug"]},
      if(host != wizard.here,
        do: %{
          key: :pm,
          title: "Starting #{Wizard.pm_name(wizard)} on #{host}",
          detail: if(match?(%{kind: :clone}, places.found[host]), do: "It clones the repo first.")
        }
      )
      | for(
          machine <- Places.ticked(wizard, places),
          do: %{
            key: machine,
            title: "Setting up on #{machine}",
            detail: (places.found[machine] || %{say: nil}).say
          }
        )
    ]
    |> Enum.reject(&is_nil/1)
  end

  @doc "The folder is there, or it could not be made."
  def folder_made(socket, {:ok, {:ok, entry, note}}) do
    machine = socket.assigns.wizard.source.machine
    board? = socket.assigns.wizard.source.bw?

    # The folder stands from now on, so a second try picks it and makes no other.
    socket
    |> update(:wizard, &Wizard.pick(&1, :source, %{machine: machine, entry: entry}, []))
    |> done(:folder)
    |> failed(note)
    |> project(board? and note == nil)
  end

  def folder_made(socket, result) do
    why =
      with {:ok, {:error, why}} <- result,
           do: why,
           else: (_exit -> "The folder was not made. Try again.")

    socket |> refuse(why) |> update(:wizard, &Wizard.go(&1, 1))
  end

  ## The project here

  defp project(%{assigns: %{wizard: wizard, places: places}} = socket, board? \\ false) do
    host = Places.host(wizard, places)

    # Each write is its own change, in order: the project, its PM, then the Handover items.
    with {:ok, project} <- Projects.create(:owner, Wizard.attrs(wizard)),
         {:ok, project} <- picked_lead(project, wizard),
         pm = new_pm(project, wizard.pm == "new" and host == wizard.here),
         {:ok, _items} <- Handover.open_items(:owner, project) do
      socket = if board?, do: failed(socket, board(project)), else: socket

      socket
      |> update(:run, &%{&1 | project: project})
      |> done(:project)
      |> said_pm(project, pm, wizard)
      |> run_pm(host)
    else
      {:error, %Ecto.Changeset{errors: errors}} ->
        socket
        |> refuse(Enum.map_join(errors, " ", fn {field, {why, _opts}} -> "#{field} #{why}." end))
        |> update(:wizard, &Wizard.go(&1, 2))

      {:error, reason} ->
        Logger.warning("new project: #{inspect(reason)}")
        refuse(socket, "The project was not saved. Try again.")
    end
  end

  defp refuse(socket, why), do: assign(socket, run: nil, error: why)

  defp picked_lead(project, %{pm: "agent", agent: agent}),
    do: Projects.update(:owner, project, %{lead_agent_id: agent})

  defp picked_lead(project, _new_or_none), do: {:ok, project}

  # A project whose PM runs on a linked machine needs none here.
  defp new_pm(_project, false), do: :none

  defp new_pm(project, true) do
    with {:error, {:led_elsewhere, machine}} <- Lead.ensure(:owner, project), do: {:on, machine}
  end

  defp said_pm(socket, project, pm, wizard) do
    case pm do
      {:ok, pm} ->
        said(socket, "Created #{project.name} with #{pm.name} as its PM.")

      {:on, machine} ->
        said(socket, "Created #{project.name}. Its PM runs on #{machine}.")

      {:error, {:no_allowed_profile, _domain}} ->
        why = OnticWeb.Live.Shell.thread_error(:no_agent)
        failed(socket, "Created #{project.name}, but not its PM. #{why}")

      {:error, reason} ->
        Logger.warning("new project: no PM for #{project.slug}: #{inspect(reason)}")
        failed(socket, "Created #{project.name}, but not its PM. Making it failed.")

      # What its machine answers says the rest.
      :none when wizard.pm == "new" ->
        socket

      :none ->
        said(socket, "Created #{project.name}.")
    end
  end

  # The board that was just made in the new folder.
  defp board(%{workdir: "" <> _ = path} = project) do
    with {:ok, _board} <- Bw.add_board_path(:owner, path, project.domain, watch_on_home: false),
         {:ok, _link} <- BoardLinks.link(project, path, by: :owner) do
      Bw.Store.warm()
      nil
    else
      _refused ->
        "Its ticket board is in the folder, but not on Tickets yet. Add it on the Board tab."
    end
  end

  defp board(_on_a_linked_machine), do: nil

  ## The linked machines

  # That machine makes the PM. The others come after it, so that none of them makes a second one.
  defp run_pm(%{assigns: %{wizard: %{here: here}}} = socket, here), do: set_up(socket)

  defp run_pm(%{assigns: %{run: run, places: places, wizard: wizard}} = socket, host) do
    extra = Places.extra(wizard, places, host)

    socket
    |> assign(run: %{run | waits: [host]})
    |> start_async({:start_pm, host}, fn ->
      with {:ok, _there, note} <- wait_for(host, run.project, extra),
           {:ok, project} <- Remote.take_lead(host, run.project),
           do: {:ok, project, note}
    end)
  end

  defp wait_for(machine, project, extra) do
    with :cloning <- Remote.set_up_project(machine, project, extra) do
      Process.sleep(@clone_ms)
      wait_for(machine, project, extra)
    end
  end

  @doc "The machine that runs the PM answered."
  def pm_started(socket, host, result) do
    name = socket.assigns.run.project.name

    case result do
      {:ok, {:ok, project, note}} ->
        socket
        |> update(:run, &%{&1 | project: project, waits: []})
        |> done(:pm)
        |> said("Created #{name}. Its PM runs on #{host}.")
        |> said(note)
        |> set_up()

      _not_there ->
        reason = with {:ok, {:error, reason}} <- result, do: reason
        why = Leading.failed(reason, host)

        socket
        |> update(:run, &%{&1 | waits: []})
        |> failed("Created #{name}, but its PM did not start on #{host}. #{why}")
        |> finish()
    end
  end

  defp set_up(%{assigns: %{run: run, places: places, wizard: wizard}} = socket) do
    machines = Places.ticked(wizard, places)

    machines
    |> Enum.reduce(assign(socket, run: %{run | waits: machines}), fn machine, socket ->
      extra = Places.extra(wizard, places, machine)

      start_async(socket, {:set_up, machine}, fn ->
        Remote.set_up_project(machine, run.project, extra)
      end)
    end)
    |> finish()
  end

  @doc "One of the other machines answered."
  def set_up_there(socket, machine, result) do
    socket = update(socket, :run, &%{&1 | waits: List.delete(&1.waits, machine)})

    case result do
      {:ok, :cloning} ->
        said(socket, "#{machine} clones the repo. The project is there once that is done.")

      {:ok, {:ok, %{lead: nil}, note}} ->
        said(socket, note)

      _not_there ->
        failed(socket, SetUp.refused(result, machine))
    end
    |> done(machine)
    |> finish()
  end

  # The project's page opens once nobody is waited for.
  defp finish(%{assigns: %{run: %{waits: [_ | _]}}} = socket), do: socket

  defp finish(%{assigns: %{run: run}} = socket) do
    {kind, words} = if run.failed == [], do: {:info, run.said}, else: {:error, run.failed}

    socket
    |> put_flash(kind, Enum.join(words, " "))
    |> push_navigate(to: "/projects/" <> run.project.slug)
  end

  defp done(socket, key), do: update(socket, :run, &%{&1 | done: [key | &1.done]})

  defp said(socket, nil), do: socket
  defp said(socket, words), do: update(socket, :run, &%{&1 | said: &1.said ++ [words]})

  defp failed(socket, nil), do: socket
  defp failed(socket, words), do: update(socket, :run, &%{&1 | failed: &1.failed ++ [words]})

  @doc "Whether the step is done, runs now or waits."
  @spec state(t(), step()) :: :done | :now | :later
  def state(run, %{key: key}) do
    first = Enum.find(run.steps, &(&1.key not in run.done))

    cond do
      key in run.done -> :done
      key in run.waits or (first && first.key == key) -> :now
      true -> :later
    end
  end
end
