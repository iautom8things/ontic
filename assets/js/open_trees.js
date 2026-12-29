// The branches of the sidebar's trees that this browser keeps unfolded, under the keys
// OnticWeb.Rail.tree_folds/1 draws, each with the time it was unfolded. They stand in
// localStorage for every tab and the next start, and in sessionStorage for this tab. When
// WebKit cannot write its localStorage file, setItem throws nothing and the key is gone a
// moment later, so the tab's own copy keeps the branch from page to page and over a reload.
const PREFIX = "ontic:tree:"
// What OnticWeb.Rail takes: this many keys, each up to 128 characters.
const MOST = 200, LONGEST = PREFIX.length + 128

// Runs `act` on both stores. One that is full or blocked does not stop the other.
const eachStore = act => {
  for (const store of [() => localStorage, () => sessionStorage]) {
    try { act(store()) } catch { /* storage full or blocked */ }
  }
}

const forget = name => eachStore(store => store.removeItem(name))

// The keys, the last unfolded first. Rows end and nothing else removes their keys, so the
// ones past the most are forgotten.
export function openTrees() {
  const at = new Map()
  eachStore(store => {
    for (const name of Object.keys(store)) {
      if (name.startsWith(PREFIX) && name.length <= LONGEST)
        at.set(name, Math.max(at.get(name) || 0, Number(store.getItem(name)) || 0))
    }
  })
  const names = [...at.keys()].sort((a, b) => at.get(b) - at.get(a))
  names.splice(MOST).forEach(forget)
  return names.map(name => name.slice(PREFIX.length))
}

// Another tab folded it.
window.addEventListener("storage", ({storageArea, key, newValue}) => {
  if (newValue !== null || !key?.startsWith(PREFIX)) return
  try { if (storageArea === localStorage) sessionStorage.removeItem(key) } catch { /* storage blocked */ }
})

export const Trees = {
  mounted() { this.tell() },
  // A new epoch says that the server mounted again.
  updated() {
    if (this.el.dataset.epoch !== this.epoch) return this.tell()
    const now = new Set(this.shown())
    const known = new Set(openTrees())
    // One the page told the server of keeps its time.
    for (const key of now) {
      if (!this.kept.has(key) && !known.has(key)) eachStore(store => store.setItem(PREFIX + key, String(Date.now())))
    }
    for (const key of this.kept) if (!now.has(key)) forget(PREFIX + key)
    this.kept = now
  },
  tell() {
    const keys = openTrees()
    this.epoch = this.el.dataset.epoch
    this.kept = new Set(this.shown())
    if (keys.every(key => this.kept.has(key))) return
    if (this.el.dataset.treesTarget) this.pushEventTo(this.el, "open_trees", {keys})
    else this.pushEvent("open_trees", {keys})
  },
  shown() { return JSON.parse(this.el.dataset.unfolded) },
}
