defmodule OnticWeb.UsageStrip do
  @moduledoc "The shell pushes one focused usage reading to both navigation layouts."
  use OnticWeb, :live_component

  @impl Phoenix.LiveComponent
  def mount(socket), do: {:ok, assign(socket, profiles: [])}

  @impl Phoenix.LiveComponent
  def render(assigns) do
    assigns = Map.put_new(assigns, :active, nil)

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
end
