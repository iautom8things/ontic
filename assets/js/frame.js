import {connectionBack, connectionLost} from "./typed_text.js"

// A setup page of a linked machine, in the frame of OnticWeb.SetupPageLive
// (ontic.decision.peer_ui_embed). What it tells the page around it goes to the frame's own element.
const tell = detail => window.frameElement?.dispatchEvent(new CustomEvent("ontic:frame", {detail, bubbles: true}))
const tellPlace = () => {
  const {content: prefix} = document.querySelector("meta[name='prefix']")
  tell({at: location.pathname.slice(prefix.length) + location.search})
}

// A route has parts such as :id, which stand for anything but a slash.
const fits = (route, path) => {
  const parts = route.split("/"), given = path.split("/")
  return parts.length === given.length && parts.every((part, n) => part.startsWith(":") ? given[n] !== "" : part === given[n])
}

// Where a link in the frame leads: to a page that stands in the frame too, out of it with the path
// that the other machine means, or away from Ontic. A path without the prefix is one of that
// machine as well.
export const placeOf = (href, {prefix, pages, base}) => {
  const url = new URL(href, base)
  if (url.origin !== new URL(base).origin) return {away: url.href}
  const path = url.pathname.startsWith(prefix + "/") ? url.pathname.slice(prefix.length) : url.pathname
  const rest = path + url.search + url.hash
  return pages.some(route => fits(route, path)) ? {here: prefix + rest} : {leave: rest}
}

// `mayLeave` asks before typed text goes with the page.
export const inFrame = (prefix, liveSocket, mayLeave) => {
  const pages = document.querySelector("meta[name='frame-pages']").content.split(" ")
  const place = href => placeOf(href, {prefix, pages, base: location.href})

  // Before LiveView reads the link.
  window.addEventListener("click", event => {
    const link = event.target.closest?.("a[href]")
    if (!link || link.getAttribute("href").startsWith("#")) return
    const to = place(link.href)
    if (to.here) return link.setAttribute("href", to.here)
    if (to.away) return Object.assign(link, {target: "_blank", rel: "noopener"})
    event.preventDefault()
    event.stopImmediatePropagation()
    if (mayLeave()) tell({leave: to.leave})
  }, true)

  // A move that the server asks for.
  const move = liveSocket.historyRedirect.bind(liveSocket)
  liveSocket.historyRedirect = (event, href, ...more) => {
    const to = place(href)
    return to.here ? move(event, to.here, ...more) : tell({leave: to.leave})
  }

  // The same within one page, such as the address after a sheet closed.
  const patch = liveSocket.historyPatch.bind(liveSocket)
  liveSocket.historyPatch = (href, ...more) => patch(place(href).here || href, ...more)

  window.addEventListener("phx:navigate", tellPlace)
}

export const FrameLink = {
  mounted() {
    tell({live: true})
    // A page can have led to another one before it was live.
    tellPlace()
  },
  disconnected() {
    connectionLost()
    tell({live: false})
  },
  reconnected() {
    connectionBack()
    tell({live: true})
  },
}
