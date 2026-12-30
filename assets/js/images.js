// Copy image (ontic.web.threads.req.image_copy): in the viewer, in the menu of a right click on
// an image and as Cmd+C in the open viewer. An image says with data-image where its whole file
// is, whatever smaller one it draws.
export const imageAt = target => {
  const el = target.closest?.("[data-image]")
  return el ? {src: el.dataset.image, name: el.dataset.imageName, open: el.matches("button") ? el.id : null} : null
}

// The clipboard takes PNG only, so any other picture is drawn into one.
const png = async src => {
  const response = await fetch(src)
  if (!response.ok) throw new Error("No image at " + src)
  const blob = await response.blob()
  if (blob.type === "image/png") return blob
  const image = await createImageBitmap(blob)
  const canvas = document.createElement("canvas")
  canvas.width = image.width
  canvas.height = image.height
  canvas.getContext("2d").drawImage(image, 0, 0)
  image.close()
  return new Promise((done, failed) => canvas.toBlob(made => made ? done(made) : failed(new Error("Too large to draw")), "image/png"))
}

// WebKit wants the write inside the tap, so the bytes follow as a promise.
const copy = src => navigator.clipboard.write([new ClipboardItem({"image/png": png(src)})])

// Every button with data-copy-image, and Cmd+C in the open viewer. One beside a
// [data-copy-label] says there how it went, and a menu's, which is gone by then, on a toast.
export const copyImages = ({signal, toast, off}) => {
  const timers = new WeakMap()
  const say = (label, words, ms) => {
    clearTimeout(timers.get(label))
    label.textContent = words
    if (ms) timers.set(label, setTimeout(() => { label.textContent = "" }, ms))
  }
  const run = async button => {
    const label = button.closest("[data-image-actions]")?.querySelector("[data-copy-label]")
    let ok = false
    try {
      const written = copy(button.dataset.copyImage)
      if (label) say(label, "Copying")
      await written
      ok = true
    } catch (error) {
      console.warn("Copy image:", error)
    }
    if (label) say(label, ok ? "Copied" : "Could not copy", ok ? 1400 : 4000)
    else toast(ok ? "image" : "image_failed")
  }
  document.addEventListener("click", e => {
    const button = e.target.closest?.("[data-copy-image]")
    if (button) run(button)
  }, {signal, capture: true})
  window.addEventListener("keydown", e => {
    if (e.key.toLowerCase() !== "c" || !(e.metaKey || e.ctrlKey) || e.shiftKey || e.altKey || e.repeat || off()) return
    if (e.target.closest?.("input, textarea, select, [contenteditable]") || window.getSelection()?.toString()) return
    const button = [...document.querySelectorAll(".o-sheet[data-state=open] [data-copy-image]")].at(-1)
    if (!button) return
    e.preventDefault()
    run(button)
  }, {signal})
}
