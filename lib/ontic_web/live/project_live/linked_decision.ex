defmodule OnticWeb.ProjectLive.LinkedDecision do
  @moduledoc """
  Add decision for a project on a linked machine (ontic.web.project.req.linked_decide), which saves
  it there once. What was typed stays until that machine took it. Then the page gets
  `{:linked_decision, said}`, with what the list says and its Undo. Closing sends it the event
  `close-decide`.
  """
  use OnticWeb, :live_component

  alias OnticWeb.LinkedTruth

  @impl Phoenix.LiveComponent
  def mount(socket),
    do:
      {:ok,
       assign(socket, form: typed_form(%{"title" => "", "text" => ""}), busy?: false, error: nil)}

  defp typed_form(typed), do: to_form(typed, as: :decision)

  @impl Phoenix.LiveComponent
  def handle_event("typed", %{"decision" => typed}, socket),
    do: {:noreply, assign(socket, form: typed_form(typed))}

  def handle_event("save", %{"decision" => typed}, %{assigns: %{busy?: false}} = socket) do
    %{instance: instance, slug: slug} = socket.assigns
    params = Map.take(typed, ~w(title text))

    {:noreply,
     socket
     |> assign(form: typed_form(typed), busy?: true, error: nil)
     |> start_async(:save, fn -> LinkedTruth.decide(instance, slug, params) end)}
  end

  def handle_event("save", _twice, socket), do: {:noreply, socket}

  @impl Phoenix.LiveComponent
  def handle_async(:save, {:ok, {:ok, %{change: change} = made}}, socket) do
    text = "Added on #{socket.assigns.instance}."
    send(self(), {:linked_decision, %{text: text, undo: change && made}})
    {:noreply, assign(socket, busy?: false)}
  end

  def handle_async(:save, {:ok, {:error, why}}, socket),
    do: {:noreply, assign(socket, busy?: false, error: why)}

  # That machine may have saved it by then, so the list behind is read again.
  def handle_async(:save, {:exit, _reason}, socket) do
    send(self(), :linked_fact_changed)
    error = "That did not finish. Look at the list before you try again."
    {:noreply, assign(socket, busy?: false, error: error)}
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div>
      <.sheet
        id="linked-decision"
        width={:panel}
        desk={:drawer}
        close="close-decide"
        detents={[:large]}
        pad={false}
        role="dialog"
        aria-labelledby="linked-decision-title"
      >
        <header class="flex shrink-0 items-center justify-between gap-2 border-b border-line px-4 pt-2 pb-3 desk:pt-3.5">
          <h2 id="linked-decision-title" class="text-lead font-semibold text-ink">Add decision</h2>
          <.icon_button
            id="linked-decision-close"
            icon="hero-x-mark-mini"
            label="Close"
            size="sm"
            phx-click="close-decide"
          />
        </header>
        <div class="min-h-0 flex-1 overflow-y-auto overscroll-contain px-4 pt-4 pb-6">
          <.refusal :if={@error} id="linked-decision-error" class="mb-3">{@error}</.refusal>
          <.form
            for={@form}
            id="linked-decision-form"
            phx-change="typed"
            phx-submit="save"
            phx-target={@myself}
            class="grid gap-3"
          >
            <.input
              id="linked-decision-topic"
              field={@form[:title]}
              label="Topic (optional)"
              placeholder="Release freeze policy"
              autocomplete="off"
            />
            <.input
              id="linked-decision-text"
              field={@form[:text]}
              type="textarea"
              rows="4"
              label="Decision"
              placeholder="Write the decision in plain language"
              required
            />
            <p class="text-meta text-graphite">It is saved in {@name} on {@instance}.</p>
          </.form>
        </div>
        <footer class="flex shrink-0 items-center justify-end gap-2 border-t border-line bg-raised px-4 pt-3 pb-safe-sheet desk:pb-3">
          <.button
            id="linked-decision-cancel"
            type="button"
            intent={:tertiary}
            phx-click="close-decide"
          >
            Cancel
          </.button>
          <.button
            id="linked-decision-save"
            type="submit"
            form="linked-decision-form"
            disabled={@busy?}
          >
            Add decision
          </.button>
        </footer>
      </.sheet>
    </div>
    """
  end
end
