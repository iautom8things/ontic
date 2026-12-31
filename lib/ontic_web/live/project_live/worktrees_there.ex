defmodule OnticWeb.ProjectLive.WorktreesThere do
  @moduledoc """
  The worktrees that one linked machine has for a project of this machine, below its own on the
  Worktrees tab (ontic.web.project.req.worktrees_there). It asks, draws and acts as the tab of a
  project that lives only there (`OnticWeb.ProjectLive.LinkedWorktrees`), one component for each
  machine, so a tap reaches the machine it stands under.
  """
  use OnticWeb, :live_component

  alias Ontic.Fleet.{Remote, Store}
  alias OnticWeb.ProjectLive.LinkedWorktrees

  @doc "The machines that have `project` as `{name, slug}`, without those that only share it."
  @spec places(Ontic.Projects.Project.t()) :: [{String.t(), String.t()}]
  def places(project),
    do: for({name, slug} <- Remote.places(project), not shared?(name, slug), do: {name, slug})

  defp shared?(name, slug) do
    leads = get_in(Store.get(name) || %{}, [:snapshot, "leads"]) || []
    Enum.any?(leads, &match?(%{"slug" => ^slug, "shared" => true}, &1))
  end

  @doc "Tells the section of each of `places` that a machine sent something new."
  @spec news([{String.t(), String.t()}]) :: :ok
  def news(places), do: Enum.each(places, fn {name, _slug} -> tell_section(name, :news) end)

  @doc "Has the section of the machine `name` read again, which it asked for itself."
  @spec read_again(String.t(), :soon | :later) :: :ok
  def read_again(name, kind), do: tell_section(name, kind)

  defp tell_section(name, again),
    do: send_update(__MODULE__, id: "worktrees-there-" <> name, again: again)

  @impl Phoenix.LiveComponent
  def update(%{again: :news}, socket), do: {:ok, LinkedWorktrees.news(socket)}
  def update(%{again: kind}, socket), do: {:ok, LinkedWorktrees.read_again(socket, kind)}

  def update(%{instance: name, slug: slug} = given, socket) do
    socket = assign(socket, id: given.id, lead: given.lead)

    if socket.assigns[:instance] == name and socket.assigns.slug == slug do
      {:ok, socket}
    else
      # `tab` and `project` are what the page of a project there has.
      {:ok,
       socket
       |> assign(instance: name, slug: slug, tab: "worktrees", project: %{})
       |> assign(worktrees: LinkedWorktrees.new())
       |> LinkedWorktrees.read()}
    end
  end

  @impl Phoenix.LiveComponent
  def handle_event("wt-" <> _ = event, params, socket),
    do: {:noreply, LinkedWorktrees.handle_event(event, params, socket)}

  @impl Phoenix.LiveComponent
  def handle_async(:linked_worktrees, answer, socket),
    do: {:noreply, LinkedWorktrees.answered(socket, answer)}

  def handle_async(:linked_worktree_act, answer, socket),
    do: {:noreply, socket |> LinkedWorktrees.done(answer) |> tell()}

  # A component's flash is its own, and the page draws its toasts from the page's.
  defp tell(%{assigns: %{flash: flash}} = socket) do
    for {kind, words} <- flash, do: send(self(), {:worktrees_there, kind, words})
    clear_flash(socket)
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <section id={@id} aria-labelledby={@id <> "-h"} class="mt-10 grid min-w-0 gap-3">
      <h2 id={@id <> "-h"} class="flex items-center gap-2 text-body font-semibold text-ink">
        Worktrees on <.instance_tag name={@instance} variant={:pill} />
      </h2>
      <LinkedWorktrees.tab
        worktrees={@worktrees}
        instance={@instance}
        slug={@slug}
        lead={@lead}
        at={@instance <> "--"}
        target={@myself}
      />
    </section>
    """
  end
end
