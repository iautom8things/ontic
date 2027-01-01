// The terminal, a bundle of its own: no page names it, and a terminal that opens loads
// it with terminal.css beside it. app.js never imports this file or xterm.js
// (test/ontic_web/terminal_bundle_test.exs).
import "../vendor/xterm/xterm.css"
import {Terminal} from "../vendor/xterm/xterm.mjs"
import {FitAddon} from "../vendor/xterm/addon-fit.mjs"
import {WebLinksAddon} from "../vendor/xterm/addon-web-links.mjs"

// What a program prints can hold any address, so a link opens http and https only, with no way back here.
const follow = (_event, address) => {
  if (/^https?:\/\//i.test(address)) window.open(address, "_blank", "noopener,noreferrer")
}

// Draws a terminal in `host` and answers xterm's own object with its `fit`.
const open = (host, options = {}) => {
  const term = new Terminal({
    lineHeight: 1,
    minimumContrastRatio: 4.5,
    linkHandler: {activate: follow},
    ...options,
  })
  const fit = new FitAddon()
  term.loadAddon(fit)
  term.loadAddon(new WebLinksAddon(follow))
  term.open(host)
  // xterm.js 6.0 draws no cursor before a first focus, and an agent's terminal may never have one.
  term._core.coreService.isCursorInitialized = true
  fit.fit()
  return {term, fit}
}

window.OnticTerminal = {open}
