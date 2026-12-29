defmodule OnticWeb.HoldStill do
  @moduledoc """
  A list whose rows keep their places while the owner uses it
  (ontic.web.shell.req.hold_still).

  `watch/1` stands beside the list and tells the page when that begins and ends, with the
  event `hold_still`. The page keeps the order it drew with `split/3` and draws what is new
  last, under New, until the owner is done.
  """
  use Phoenix.Component

  attr :id, :string, required: true
  attr :list, :string, required: true, doc: "the id of the list"
  attr :target, :any, default: nil, doc: "the component that holds the list, or none for the page"

  @doc """
  An empty element that watches the list. It pushes the event itself: LiveView locks the
  element that pushes until the reply, and a locked list that is drawn again stands empty.
  """
  def watch(assigns) do
    ~H"""
    <span id={@id} phx-hook=".HoldStill" data-list={@list} phx-target={@target} hidden></span>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".HoldStill">
      export default {
        // The owner uses the list while the mouse on it moved in the last 2 minutes, a field in
        // it has the caret, or a finger touched it in the last 30 seconds.
        hold() {
          const list = document.getElementById(this.el.dataset.list)
          const typing = document.activeElement
          const on = !!list && !document.hidden && !!(this.mouse || this.finger ||
            (list.contains(typing) && typing.matches("input, textarea")))
          if (on === !!this.held) return
          this.held = on
          this.pushEventTo(this.el, "hold_still", {on})
        },
        touched() {
          clearTimeout(this.lifted)
          this.finger = true
          this.lifted = setTimeout(() => { this.finger = false; this.hold() }, 30000)
          this.hold()
        },
        // A mouse that rests holds nothing for good, since its owner may be away.
        moused(on) {
          clearTimeout(this.resting)
          this.mouse = on
          if (on) this.resting = setTimeout(() => this.moused(false), 120000)
          this.hold()
        },
        // The server forgot it with the connection.
        reconnected() {
          this.held = false
          this.hold()
        },
        destroyed() {
          clearTimeout(this.lifted)
          clearTimeout(this.resting)
          this.listeners.abort()
        },
        mounted() {
          const inside = el => !!document.getElementById(this.el.dataset.list)?.contains(el)
          this.listeners = new AbortController()
          const on = (event, act) =>
            document.addEventListener(event, act, {capture: true, passive: true, signal: this.listeners.signal})
          // The list can be drawn anew, so the page is watched and not the list.
          on("pointerover", ({pointerType, target}) => {
            if (pointerType !== "mouse" && inside(target)) this.touched()
          })
          // The browser also tells of a mouse that rests, when what is under it changes.
          on("pointermove", ({pointerType, target, screenX, screenY}) => {
            const at = screenX + " " + screenY
            if (pointerType !== "mouse" || at === this.at) return
            this.at = at
            this.moused(inside(target))
          })
          on("wheel", ({target}) => this.moused(inside(target)))
          // The mouse left the window.
          on("pointerout", ({relatedTarget}) => {
            if (!relatedTarget) this.moused(false)
          })
          on("focusin", () => this.hold())
          on("focusout", () => setTimeout(() => this.hold()))
          // They read on while they scroll, wherever the finger is.
          on("scroll", () => { if (this.finger) this.touched() })
          on("visibilitychange", () => this.hold())
        },
      }
    </script>
    """
  end

  @doc """
  `rows` as {those drawn before, in the order they were drawn, the new ones in their own
  order}. `drawn` holds the ids, and `id` reads a row's.
  """
  @spec split([row], [term()], (row -> term())) :: {[row], [row]} when row: term()
  def split(rows, drawn, id) do
    at = drawn |> Enum.with_index() |> Map.new()
    {old, new} = Enum.split_with(rows, &is_map_key(at, id.(&1)))
    {Enum.sort_by(old, &at[id.(&1)]), new}
  end
end
