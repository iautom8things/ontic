// The page as it stands, as HTML with no script: open sheets, typed text,
// scroll positions and all. The server draws it in its own Chromium
// (Ontic.Parts.Snap.Browser), so any browser, on the phone too, gets a
// picture of what the owner saw.
const session = ["data-phx-session", "data-phx-static"]
const LEFT_OUT = "script, noscript, meta[name=csrf-token], [data-snap-ui]"

const dataUrl = async src => {
  const blob = await (await fetch(src)).blob()
  return new Promise((done, failed) => {
    const reader = new FileReader()
    reader.onload = () => done(reader.result)
    reader.onerror = failed
    reader.readAsDataURL(blob)
  })
}

function field(el, copy) {
  if (el.matches("textarea")) copy.textContent = el.value
  else if (el.matches("select")) [...copy.options].forEach((o, i) => o.toggleAttribute("selected", el.options[i].selected))
  else if (["checkbox", "radio"].includes(el.type)) copy.toggleAttribute("checked", el.checked)
  else if (["password", "hidden"].includes(el.type)) copy.removeAttribute("value")
  else if (el.type !== "file") copy.setAttribute("value", el.value)
}

function drawn(el, copy) {
  const image = document.createElement("img")
  for (const {name, value} of copy.attributes) image.setAttribute(name, value)
  image.style.width = el.clientWidth + "px"
  image.style.height = el.clientHeight + "px"
  try { image.src = el.toDataURL() } catch (_) {}
  copy.replaceWith(image)
}

// The blank room a thread keeps over its messages while older ones are to come. No picture has it.
export const roomAbove = () => parseFloat(document.getElementById("thread-space")?.style.height) || 0

// Reads the whole page in one go, so nothing moves between two parts of it.
export async function pageCopy() {
  const root = document.documentElement, page = root.cloneNode(true)
  const from = [root, ...root.querySelectorAll("*")], to = [page, ...page.querySelectorAll("*")]
  const images = []
  from.forEach((el, i) => {
    const copy = to[i]
    for (const name of session) copy.removeAttribute(name)
    const top = el.id === "main" ? Math.max(0, el.scrollTop - roomAbove()) : el.scrollTop, left = el.scrollLeft
    if (el.id === "thread-space") copy.style.height = "0px"
    if (top || left) {
      const end = el.scrollTop + el.clientHeight >= el.scrollHeight - 4
      copy.setAttribute("data-copy-scroll", Math.round(left) + " " + (end ? "end" : Math.round(top)))
    }
    for (const name of ["src", "href"]) {
      const url = copy.getAttribute(name)
      if (url?.startsWith(location.origin + "/")) copy.setAttribute(name, url.slice(location.origin.length))
      if (name === "src" && url?.startsWith("blob:")) images.push([copy, url])
    }
    copy.removeAttribute("loading")
    if (el.matches("input, textarea, select")) field(el, copy)
    else if (el.matches("canvas")) drawn(el, copy)
    else if (el.matches("dialog[open]") && el.matches(":modal")) {
      copy.removeAttribute("open")
      copy.setAttribute("data-copy-modal", "")
    }
  })
  for (const el of page.querySelectorAll(LEFT_OUT)) el.remove()
  await Promise.all(images.map(async ([copy, url]) => {
    try { copy.setAttribute("src", await dataUrl(url)) } catch (_) { copy.removeAttribute("src") }
  }))
  const html = new Blob(["<!doctype html>" + page.outerHTML], {type: "text/html"})
  if (!window.CompressionStream) return html
  return new Response(html.stream().pipeThrough(new CompressionStream("gzip"))).blob()
}
