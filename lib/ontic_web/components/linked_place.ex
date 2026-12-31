defmodule OnticWeb.LinkedPlace do
  @moduledoc """
  The place of something that a linked machine still has to send, such as the picture of a
  question (ontic.attention.question_shows). A quiet frame in its proportions stands there from
  the first moment, with what is the case in words, so nothing jumps when it comes.

  A page asks again when `state/1` turns to `:up`, by the news of the machines that
  `OnticWeb.Live.Shell` hears, and never in a loop. A small picture does so in the browser, where
  alone its failure is seen (`small/1`).
  """
  use OnticWeb, :html

  alias Ontic.Fleet.{Reach, Remote, Store}
  alias Ontic.Stamp
  alias Ontic.Updates.Everywhere

  @typedoc "What keeps a machine from sending: nothing, its update, or why and since when it is away."
  @type state :: :up | :updating | {:away, DateTime.t() | nil} | {:words, String.t()}

  @typedoc "What a place says: a state, or why nothing came."
  @type said :: state() | {:failed, String.t()}

  # A machine that restarts counts as up for 30 s (`Ontic.Fleet.Peer`), so they last longer.
  @again_ms Enum.map([1, 4, 10, 20], &to_timeout(second: &1))

  @doc "The pauses after which a page asks again for what a machine that is up did not send."
  @spec pauses() :: [pos_integer()]
  def pauses, do: Ontic.Env.get(:linked_again_ms, @again_ms)

  @doc "How the linked machine `name` stands now."
  @spec state(String.t()) :: state()
  def state(name) do
    peer = Store.get(name) || %{}

    cond do
      not Remote.down?(peer) -> :up
      updating?(name) -> :updating
      match?(%{database_gone: %DateTime{}}, peer) -> {:words, Reach.why(peer)}
      true -> {:away, peer[:failed_at] || peer[:last_seen_at]}
    end
  end

  defp updating?(name),
    do: Enum.any?(Everywhere.state().machines, &(&1.peer == name and &1.stage == :updating))

  @doc "The state in words. `name` is nil for this machine."
  @spec words(said(), String.t() | nil) :: String.t()
  def words({:failed, why}, _name), do: why
  def words(_state, nil), do: "Loading"
  def words(:up, name), do: "Loading from #{name}"
  def words(:updating, name), do: "#{name} is updating. This shows as soon as it is back."
  def words({:words, why}, _name), do: "#{why} This shows as soon as it is back."

  def words({:away, since}, name) do
    since = since && " since #{Stamp.stamp(since)}"
    "#{name} is out of reach#{since}. This shows as soon as it is back."
  end

  attr :id, :string, required: true
  attr :name, :string, default: nil, doc: "the machine that sends it, or nil for this one"
  attr :state, :any, default: :up
  attr :icon, :string, default: "hero-photo"
  attr :width, :integer, default: nil
  attr :height, :integer, default: nil
  slot :inner_block, doc: "a button under the words"

  @doc "The frame of what is still to come. Its words are told to a screen reader once per state."
  def place(assigns) do
    assigns = assign(assigns, size: size(assigns.width, assigns.height))

    ~H"""
    <div
      id={@id}
      style={@size}
      class="o-linked-place mx-auto grid place-content-center justify-items-center gap-2 rounded-lg border border-line bg-well p-3 text-center"
    >
      <.icon name={@icon} class="size-6 text-icon" />
      <p role="status" class="flex min-w-0 items-center gap-2 text-body-sm text-pretty text-ink-2">
        <.spinner :if={@state == :up} size="sm" /> {words(@state, @name)}
      </p>
      {render_slot(@inner_block)}
    </div>
    """
  end

  @doc "The style that gives a place, and the large picture after it, the size of the picture."
  @spec size(integer() | nil, integer() | nil) :: String.t() | nil
  def size(width, height) when is_integer(width) and is_integer(height) and height > 0,
    do: "--w: #{width}px; --ratio: #{width / height}"

  def size(_width, _height), do: nil

  attr :id, :string, required: true
  attr :src, :string, required: true

  @doc """
  A small picture over a quiet glyph. One that does not load leaves the glyph, is asked for a few
  more times, and once more when its machine is back.
  """
  def small(assigns) do
    ~H"""
    <span class="relative grid h-20 place-items-center overflow-hidden bg-well">
      <.icon name="hero-photo" class="size-6 text-icon" />
      <img
        id={@id}
        src={@src}
        loading="lazy"
        alt=""
        phx-hook=".LinkedSmall"
        phx-mounted={JS.ignore_attributes(["src", "data-lost"])}
        data-src={@src}
        class="absolute inset-0 size-full bg-well object-cover object-top data-lost:invisible"
      />
      <script :type={Phoenix.LiveView.ColocatedHook} name=".LinkedSmall">
        // Only the browser sees that a picture failed. WebKit keeps the failure of an address, so
        // each try has one of its own.
        const waits = [2, 8, 30]
        export default {
          mounted() {
            this.start()
            this.el.addEventListener("error", () => this.failed())
            this.el.addEventListener("load", () => { this.lost = false; delete this.el.dataset.lost })
            this.handleEvent("linked-pictures", ({name}) => {
              if (this.lost && this.src.startsWith("/instances/" + encodeURIComponent(name) + "/")) this.look()
            })
            if (this.el.currentSrc && this.el.complete && this.el.naturalWidth === 0) this.failed()
          },
          updated() {
            if (this.el.dataset.src === this.src) return
            this.start()
            this.el.src = this.src
          },
          destroyed() { clearTimeout(this.timer) },
          start() {
            clearTimeout(this.timer)
            this.src = this.el.dataset.src
            this.tries = 0
            this.lost = false
          },
          failed() {
            this.lost = true
            this.el.dataset.lost = ""
            clearTimeout(this.timer)
            if (this.tries < waits.length) this.timer = setTimeout(() => this.look(), waits[this.tries] * 1000)
          },
          look() {
            clearTimeout(this.timer)
            this.tries++
            // A hidden picture that is lazy never loads.
            this.el.loading = "eager"
            this.el.src = this.src + (this.src.includes("?") ? "&" : "?") + "r=" + this.tries
          }
        }
      </script>
    </span>
    """
  end
end
