// Reads a press as OnticWeb.Shortcuts writes a key: "mod+shift+s", "mod+?", "j". mod is Cmd on
// a Mac and Ctrl elsewhere. The page's script imports it, and a widget's frame carries it too.
const onMac = /mac|iphone|ipad|ios/i.test(navigator.userAgentData?.platform || navigator.platform || "")
export function mac() { return onMac }
// What a key types on a US keyboard, alone and with Shift.
const SIGNS = {Minus: "-_", Equal: "=+", BracketLeft: "[{", BracketRight: "]}", Backslash: "\\|", Semicolon: ";:",
  Quote: "'\"", Backquote: "`~", Comma: ",<", Period: ".>", Slash: "/?"}
const pair = code => SIGNS[code] || (/^Key[A-Z]$/.test(code) ? code[3].toLowerCase() + code[3] : null) ||
  (/^Digit\d$/.test(code) ? code[5] + ")!@#$%^&*("[code[5]] : null)
const named = {" ": "space", "+": "plus"}
// Null for a key held to change another one, and for Cmd's counterpart: Control on a Mac.
export function keyOf(e) {
  if (!e.key || ["Shift", "Control", "Alt", "Meta", "CapsLock"].includes(e.key)) return null
  // AltGr types a character, and Windows reports it as Ctrl and Alt.
  const types = e.getModifierState?.("AltGraph")
  if (!types && (onMac ? e.ctrlKey : e.metaKey)) return null
  const mod = !types && (onMac ? e.metaKey : e.ctrlKey), alt = !types && e.altKey
  const us = pair(e.code || "")
  let key = e.key
  // With Option, or on a keyboard without Latin letters, the key's place names it.
  if (us && (alt || key === "Dead" || (key.length === 1 && !/[ -~]/.test(key)))) key = us[e.shiftKey ? 1 : 0]
  // With Cmd held a Mac can name Shift and / as /.
  else if (us && mod && e.shiftKey && key === us[0]) key = us[1]
  const sign = key.length === 1 && !/[a-z]/i.test(key)
  key = key.toLowerCase()
  return (mod ? "mod+" : "") + (alt ? "alt+" : "") + (e.shiftKey && !sign ? "shift+" : "") + (named[key] || key)
}
