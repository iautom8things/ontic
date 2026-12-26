defmodule OnticWeb.UsageStrip do
  @moduledoc """
  The shell pushes one focused usage reading to both navigation layouts.
  While a linked machine's thread is open, `linked` holds that thread's
  login there (or nothing) and stands in for this machine's rings.
  """
  use OnticWeb, :live_component

  @impl Phoenix.LiveComponent
  def mount(socket), do: {:ok, assign(socket, profiles: [], linked: nil)}

  @impl Phoenix.LiveComponent
  def render(assigns) do
    assigns = assigns |> Map.put_new(:active, nil) |> Map.put_new(:linked, nil) |> linked()

    ~H"""
    <div
      id={@id}
      class={[
        @placement != :more && "mt-auto flex min-h-0 w-full flex-col items-center",
        @placement != :more && @profiles != [] &&
          "max-h-84 gap-1 overflow-y-auto overscroll-contain border-y border-line py-1.5 scrollbar-hidden",
        @placement == :more && "flex min-w-0 shrink-0 overflow-x-auto overscroll-contain px-2",
        @placement == :more && @profiles != [] && "pb-2"
      ]}
    >
      <.icon_button
        :if={@placement != :more && @profiles == []}
        id="toolbar-usage"
        label="Usage"
        title="Usage"
        icon={OnticWeb.Nav.place(:usage).icon}
        navigate="/usage"
        tone={if @current, do: :primary, else: :quiet}
      />
      <OnticWeb.Inspector.rings
        profiles={@profiles}
        placement={@placement}
        active={if @placement == :thread, do: @active}
      />
    </div>
    """
  end

  defp linked(%{linked: nil} = assigns), do: assigns

  # More's rings open this machine's Usage page, so it shows none of theirs.
  defp linked(%{placement: :more} = assigns), do: assign(assigns, profiles: [])

  defp linked(%{linked: profiles} = assigns) do
    active = for p <- profiles, do: {p.harness, p.profile}
    assign(assigns, profiles: profiles, placement: :thread, active: List.first(active))
  end
end
