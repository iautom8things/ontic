// The shortcuts as they are now (OnticWeb.Shortcuts), read from the page on each press, so a
// change on the settings page holds in every open window at once.
import {keyOf, mac} from "../../priv/parts/keys.js"

export {keyOf, mac}
const holder = () => document.getElementById("shortcut-keys")
let text = null, actions = {}, taken = new Map()
const read = () => {
  const now = holder()?.dataset.keys || "{}"
  if (now === text) return
  text = now
  actions = JSON.parse(now)
  taken = new Map(Object.entries(actions).map(([id, {key}]) => [key, id]))
}

// The action a key runs, or undefined.
export const actionOf = key => {
  read()
  return key ? taken.get(key) : undefined
}
// A hint's words for an action's key on this keyboard.
export const wordsOf = id => {
  read()
  return actions[id]?.[mac() ? "mac" : "pc"]
}

// The settings page takes every key while it waits for a new one. This module loads before the
// hooks that listen for keys, so it hears each press first.
let recorder = null
export const record = listen => { recorder = listen }
window.addEventListener("keydown", e => {
  if (!recorder || e.isComposing) return
  if (recorder(e) === false) return
  e.preventDefault()
  e.stopImmediatePropagation()
}, true)

// Ontic.app from before it followed the setting keeps Annotate Page on its first key. The page
// takes that key from its menu once it is no longer the one for Annotate page.
const app = () => window.webkit?.messageHandlers
const stale = () => {
  read()
  const first = holder()?.dataset.appKey
  return app()?.onticMenu && !app().onticShortcuts && first && actions.annotate?.key !== first ? first : null
}
export const staleMenuKey = e => !!stale() && keyOf(e) === stale()

// What a widget's frame passes on, by key (priv/parts/bridge.js).
export const frameKeys = () => {
  read()
  const keys = stale() ? {[stale()]: "nothing"} : {}
  for (const [id, says] of [["search", "search"], ["annotate", "snap"], ["shortcuts", "shortcuts"]])
    if (actions[id]) keys[actions[id].key] = says
  return keys
}

export const ShortcutKeys = {
  mounted() { this.tell() },
  updated() { this.tell() },
  tell() {
    read()
    if (this.told === text) return
    this.told = text
    window.dispatchEvent(new CustomEvent("ontic:shortcuts-changed"))
    app()?.onticShortcuts?.postMessage({annotate: actions.annotate.key})
  },
}

// A tooltip names its key when the pointer comes, so it is never an old one.
document.addEventListener("pointerover", e => {
  const el = e.target.closest?.("[data-key-hint]")
  if (!el) return
  const label = el.dataset.keyLabel || el.getAttribute("aria-label"), words = wordsOf(el.dataset.keyHint)
  el.title = words ? label + " (" + words + ")" : label
})
