defmodule OnticWeb.DrawerToggle do
  @moduledoc """
  A header button for a drawer mounted in the shell. The drawer sends
  its open state here so keyboard and phone opens update the same button.
  """
  use OnticWeb, :live_component
  alias OnticWeb.ShellComponents
  alias Phoenix.LiveView.JS

  @impl Phoenix.LiveComponent
  def mount(socket),
    do:
      {:ok,
       assign(socket,
         open: false,
         count: 0,
         over?: false,
         more: false,
         size: "md",
         look: :icon,
         quiet: false,
         class: nil
       )}

  @impl Phoenix.LiveComponent
  def render(%{id: "diff-trigger", look: :button} = assigns) do
    ~H"""
    <div id={@id} class="contents">
      <.button
        id="diff-drawer-toggle"
        data-key-hint="diff"
        data-key-label="Diff"
        intent={:tertiary}
        class="w-full justify-start gap-2"
        phx-click={close_sheet("thread-more") |> JS.push("toggle_diff")}
        aria-controls="diff-sheet"
        aria-expanded={to_string(@open)}
      >
        <.icon name="hero-code-bracket-square" class="size-4" /> Diff
      </.button>
    </div>
    """
  end

  def render(%{id: "diff-trigger"} = assigns) do
    ~H"""
    <div id={@id} class="contents">
      <.icon_button
        id="diff-drawer-toggle"
        icon="hero-code-bracket-square"
        label="Diff"
        phx-click={if(@open, do: "close", else: "open")}
        phx-target="#diff-drawer"
        aria-controls="diff-sheet"
        expanded={@open}
      />
    </div>
    """
  end

  def render(assigns) do
    ~H"""
    <div id={@id} class="contents">
      <span :if={@look == :icon} class={["relative inline-flex shrink-0", @class]}>
        <.icon_button
          id="artifacts-toggle"
          icon="hero-window"
          label={if(@count > 0, do: "Artifacts, #{number(assigns)}", else: "Artifacts")}
          phx-click={if(@open, do: "close", else: "open")}
          phx-target="#artifacts-drawer"
          aria-controls="artifacts-sheet"
          expanded={@open}
        />
        <span :if={@count > 0} class="pointer-events-none absolute -top-1.5 -right-2 inline-flex">
          <ShellComponents.badge id="artifacts-count" tone={:quiet}>
            {number(assigns)}
          </ShellComponents.badge>
        </span>
      </span>
      <.button
        :if={@look == :button}
        id="artifacts-toggle"
        type="button"
        size={@size}
        intent={if @more or @quiet, do: :tertiary, else: :secondary}
        phx-click={
          if @more,
            do:
              close_sheet("thread-more")
              |> JS.push(if(@open, do: "close", else: "open"), target: "#artifacts-drawer"),
            else: if(@open, do: "close", else: "open")
        }
        phx-target="#artifacts-drawer"
        aria-controls="artifacts-sheet"
        aria-expanded={to_string(@open)}
        class={@class}
      >
        <.icon name="hero-window-mini" class="size-4 text-icon" />
        <span class={@quiet && "max-desk:sr-only"}>Artifacts</span>
        <ShellComponents.badge :if={@count > 0} id="artifacts-count" tone={:quiet}>
          {number(assigns)}
        </ShellComponents.badge>
      </.button>
    </div>
    """
  end

  # A linked machine counts only its first page, so there may be more.
  defp number(%{count: count, over?: over?}), do: if(over?, do: "#{count}+", else: count)
end
