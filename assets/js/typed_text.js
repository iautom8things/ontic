// Text typed into a form stays over a reconnect, and no reload for new assets runs over it.
// After a rejoin LiveView sends typed values back to a form of its first draw only. A page that
// reads what it shows after the join, or asks a linked machine for it, has no form yet, so its
// text goes in again here, once the form is back. All of it lives in this page's memory. The
// composer has its own copies (stored_drafts.js), and secrets are left out.
const FIELDS = "form[phx-change] :is(textarea, input):not([type=search], [type=password], [type=checkbox], [type=radio], [type=hidden], [type=file], [autocomplete=one-time-code])[id]"

// By the field's id: its page, its form, the text before the typing, the text now, and whether it
// waits for its form after a drop.
const typed = new Map()

const here = entry => entry.path === location.pathname
const shown = (id, entry) => {
  const field = document.getElementById(id)
  return field?.form?.id === entry.form ? field : null
}

// Text that differs from the saved one, or where the page names none from what stood there before.
const unsaved = (id, entry) => {
  const field = shown(id, entry)
  return field?.value === entry.text && entry.text !== (field.dataset.saved ?? entry.was)
}

window.addEventListener("beforeinput", ({target}) => {
  if (!target.matches?.(FIELDS)) return
  const entry = typed.get(target.id)
  if (!entry || !here(entry)) typed.set(target.id, {path: location.pathname, form: target.form.id, was: target.value, text: target.value})
}, true)
window.addEventListener("input", ({target}) => {
  const entry = typed.get(target.id)
  if (entry && target.matches?.(FIELDS)) entry.text = target.value
}, true)

// A form that comes back by itself is there soon after the page. Later one with the same ids can
// be about something else, so a tap or a key that may open one ends the wait, and so does time.
const OPENS = "[phx-click], a[href], [role^=menuitem]"
const WAIT = 60000
let back = null

const endWait = () => {
  clearTimeout(back)
  back = null
  for (const [id, entry] of typed) if (entry.waits) typed.delete(id)
}
window.addEventListener("click", ({target}) => {
  if (back !== null && target.closest?.(OPENS)) endWait()
}, true)
window.addEventListener("keydown", ({target, metaKey, ctrlKey}) => {
  if (back !== null && !metaKey && !ctrlKey && !target.matches?.("input, textarea, [contenteditable]")) endWait()
}, true)
export const connectionBack = () => {
  clearTimeout(back)
  back = setTimeout(endWait, WAIT)
}

// The connection is gone: what stands in the page now is what has to be there again. A text that
// was sent or taken back, or whose form was closed, is no longer in it.
export const connectionLost = () => {
  clearTimeout(back)
  back = null
  for (const [id, entry] of typed) {
    if (!here(entry)) typed.delete(id)
    else if (!entry.waits) {
      entry.waits = unsaved(id, entry)
      if (!entry.waits) typed.delete(id)
    }
  }
}

// Runs after each patch, and after LiveView put back what it can.
export const putBack = () => {
  for (const [id, entry] of typed) {
    if (!entry.waits) continue
    if (!here(entry)) { typed.delete(id); continue }
    const field = shown(id, entry)
    if (!field || field.readOnly || field.disabled) continue
    entry.waits = false
    if (field.value === entry.text) continue
    field.value = entry.text
    field.dispatchEvent(new Event("input", {bubbles: true}))
  }
}

// Whether a reload would take typed text away.
export const typedTextOpen = () => [...typed].some(([id, entry]) =>
  here(entry) && (entry.waits || unsaved(id, entry)))
