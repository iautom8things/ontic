// The frames of opened widgets, which run on while something else is shown
// (ontic.web.threads.req.workbench_frames). A frame that moves in the page or leaves it loads
// again, so each stands in a holder of its own that never moves, in a root that LiveView
// leaves alone (phx-update="ignore"). One is shown, and the others are parked.
//
// A parked holder stands off screen (app.css, .o-frames). Hidden by `visibility` alone a widget
// goes on drawing 60 times a second, and in WebKit under `display: none` too. Off screen both
// browsers stop its drawing, and it keeps its size, its state and what was typed. `inert` keeps
// Tab and a screen reader out.
const SMALL = "(max-width: 760px), (pointer: coarse)"
// Each costs 10 to 25 MB.
export const most = () => matchMedia(SMALL).matches ? 2 : 4

export class KeptFrames {
  // `gone` hears the id of one that was taken away to make room.
  constructor(root, {limit = most, gone = () => {}} = {}) {
    this.root = root
    this.limit = limit
    this.gone = gone
    // By when each was last shown, the oldest first.
    this.holders = new Map()
    this.shown = null
  }

  has(id) { return this.holders.has(id) }
  holder(id) { return this.holders.get(id) }

  // Shows the frame of `id`. `fill` puts it into its holder, and is asked once for each life.
  show(id, fill) {
    let holder = this.holders.get(id)
    if (this.shown !== id) this.park()
    if (!holder) {
      this.room()
      holder = document.createElement("div")
      holder.dataset.frame = id
      fill(holder)
      this.root.append(holder)
    }
    this.holders.delete(id)
    this.holders.set(id, holder)
    holder.inert = false
    delete holder.dataset.parked
    this.shown = id
    return holder
  }

  park() {
    const holder = this.holders.get(this.shown)
    this.shown = null
    if (!holder) return
    holder.inert = true
    holder.dataset.parked = ""
  }

  // Its frame ends. Opened again, it starts from its beginning.
  drop(id) {
    const holder = this.holders.get(id)
    if (!holder) return
    if (this.shown === id) this.shown = null
    this.holders.delete(id)
    holder.remove()
  }

  // Makes room for one more. The one shown longest ago goes, and one in which they typed goes
  // only when all the others are typed in too.
  room() {
    while (this.holders.size && this.holders.size >= this.limit()) {
      const ids = [...this.holders.keys()].filter(id => id !== this.shown)
      const id = ids.find(id => !this.holders.get(id).querySelector("iframe[data-typed]")) ?? ids[0]
      if (id === undefined) return
      this.drop(id)
      this.gone(id)
    }
  }
}
