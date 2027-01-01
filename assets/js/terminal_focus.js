// Whose a key is while a terminal has the keyboard (ontic.terminals.page_keys). The program gets
// all of them, also Escape, Ctrl+K and Ctrl+D. With Cmd on a Mac they stay the page's, since no
// program sees those. Elsewhere the page keeps two, with Shift: Search, and the one that leaves.
// Every module that hears keys before the terminal asks terminalHas first.
import {actionOf, keyOf, mac} from "./shortcuts.js"

const inside = ({target}) => !!target?.closest?.(".o-terminal")

export const terminalHas = e => inside(e) && !(mac() && e.metaKey)

const searches = key => mac() ? actionOf(key) === "search" : /shift\+/.test(key) && actionOf(key.replace("shift+", "")) === "search"

// This module loads before the hooks that import it, so it hears each key before they do.
window.addEventListener("keydown", e => {
  if (e.isComposing || !inside(e)) return
  const key = keyOf(e) || "", leaves = key === "mod+shift+x"
  if (!leaves && !searches(key)) return
  e.preventDefault()
  e.stopImmediatePropagation()
  if (e.repeat) return
  if (!leaves) return window.dispatchEvent(new Event("ontic:search"))
  const sheet = e.target.closest(".o-sheet")
  sheet ? sheet.focus({preventScroll: true}) : e.target.blur()
}, true)
