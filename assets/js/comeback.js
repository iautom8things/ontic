// The way back to a dialog the palette, or Back and Forward, led away from. They look
// something up in another thread while a decision waits, and #comeback in the top stack takes
// them back to that page with the dialog open and what they had typed in it.
// One dialog, this tab, half an hour.
const KEY = "ontic:comeback", AGE = 30 * 60 * 1000
const PICK = "#palette a[data-phx-link], #palette [data-rail-target], button[data-history]:enabled"
const FIELDS = "input:not([type=hidden], [type=password], [type=file]), textarea, select"
const here = () => location.pathname + location.search
const forget = () => { try { sessionStorage.removeItem(KEY) } catch { /* storage blocked */ } }
const read = () => {
  try {
    const kept = JSON.parse(sessionStorage.getItem(KEY))
    return kept && Date.now() - kept.at < AGE ? kept : null
  } catch { return null }
}
const label = el => {
  const by = el.getAttribute("aria-labelledby")
  const words = el.getAttribute("aria-label") || (by && document.getElementById(by)?.textContent) || ""
  return words.replace(/\s+/g, " ").trim() || "what you had open"
}
const typed = el => [...el.querySelectorAll(FIELDS)].filter(f => f.id)
  .map(f => /^(checkbox|radio)$/.test(f.type) ? {id: f.id, checked: f.checked} : {id: f.id, value: f.value})
const until = async find => {
  for (const end = Date.now() + 5000; Date.now() < end; await new Promise(done => setTimeout(done, 50))) {
    const found = find()
    if (found) return found
  }
}

// Sheets still open once the next page shows: a thread opened from a thread
// keeps the page, and the dialog would cover what they went to read.
let leaving = []
window.addEventListener("click", e => {
  if (e.metaKey || e.ctrlKey || e.shiftKey || !e.target.closest?.(PICK)) return
  leaving = []
  window.dispatchEvent(new CustomEvent("ontic:open-layers", {detail: leaving}))
  // A sheet the address holds goes with the address, and its close would add a visit.
  leaving = leaving.filter(layer => !(layer.el.dataset.close || "").includes('"patch"'))
  const top = leaving.findLast(layer => !layer.floating())
  if (!top) return
  const kept = {
    at: Date.now(), path: here(), label: label(top.el), layer: top.el.id,
    opener: top.backId, replay: top.el.dataset.comeback, fields: typed(top.el),
  }
  try { sessionStorage.setItem(KEY, JSON.stringify(kept)) } catch { /* storage blocked */ }
}, true)
window.addEventListener("phx:navigate", () => {
  for (const layer of leaving.splice(0)) if (layer.isOpen && layer.el.isConnected) layer.close()
})

export const Comeback = {
  mounted() {
    this.check = () => this.show()
    window.addEventListener("phx:navigate", this.check)
    this.el.querySelector("#comeback-close").addEventListener("click", () => { forget(); this.show() })
    this.show()
  },
  destroyed() { window.removeEventListener("phx:navigate", this.check) },
  show() {
    const kept = read()
    const away = kept && kept.path !== here()
    this.el.hidden = !away
    if (away) {
      this.el.querySelector("#comeback-go").setAttribute("href", kept.path)
      this.el.querySelector("[data-comeback-label]").textContent = kept.label
    } else if (kept) this.restore(kept)
  },
  async restore(kept) {
    forget()
    const open = () => {
      const el = document.getElementById(kept.layer)
      return el?.dataset.state === "open" ? el : null
    }
    if (!open()) {
      if (kept.replay) this.js().exec(kept.replay)
      else if (kept.opener) (await until(() => document.getElementById(kept.opener)))?.click()
      else return
    }
    const el = await until(open)
    for (const {id, value, checked} of el ? kept.fields : []) {
      const field = document.getElementById(id)
      if (!field || !el.contains(field)) continue
      if (checked === undefined ? field.value === value : field.checked === checked) continue
      if (checked === undefined) field.value = value
      else field.checked = checked
      field.dispatchEvent(new Event("input", {bubbles: true}))
    }
  },
}
