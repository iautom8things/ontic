// Where the Update button stands (ontic.web.shell.req.update_button): the corner, the free row
// over the composer, or above that. Its hook keeps it there, and boot.js puts it there while the
// page is not connected yet, so an early tap on Send or a tab is no tap on Update.
const GAP = 8
// What the button never lies on.
const taken = "#composer, #dock-band button, #ask-pill button, #tabbar, [data-band=bottom]:not(#composer-dock)"
const shown = r => r.width > 0 && r.height > 0

// `set` takes the button and its style. Answers what it looked at.
export function placeUpdateButton(set) {
  const button = document.getElementById("update-button")
  const main = document.getElementById("main")
  if (!button || !main) return []
  // Jump to latest comes and goes as they scroll a thread, so its place there is never
  // free, and this button stays where it is.
  const jump = document.querySelector(
    document.getElementById("composer") ? "#thread-return" : "#thread-return:not([inert])")
  const things = [...document.querySelectorAll(taken), ...(jump ? [jump] : [])]
  const side = document.getElementById("thread-inspector")
  const {width, height} = button.getBoundingClientRect()
  const view = window.visualViewport
  const floor = view ? view.offsetTop + view.height : window.innerHeight
  const edge = width => (width < 761 ? 12 : 16)
  let right = window.innerWidth - edge(window.innerWidth)
  const beside = side?.getBoundingClientRect()
  // The Inspector beside the thread keeps its corner. A sheet over the page covers the button.
  if (beside && shown(beside) && beside.left > main.getBoundingClientRect().left + width) right = beside.left - edge(window.innerWidth)
  const boxes = things.map(el => el.getBoundingClientRect()).filter(shown)
  const free = (right, bottom) => boxes.every(b =>
    b.right + GAP <= right - width || b.left - GAP >= right || b.bottom + GAP <= bottom - height || b.top >= bottom)
  const band = document.getElementById("dock-band")?.getBoundingClientRect()
  const tops = boxes.map(b => b.top).filter(top => top < floor)
  const spots = [[right, floor - edge(window.innerWidth)]]
  if (band && shown(band) && band.height >= height) {
    const end = [...document.querySelectorAll("#dock-band button")].map(el => el.getBoundingClientRect()).filter(shown)
    spots.push([Math.min(right, band.right, ...end.map(b => b.left - GAP)), band.bottom])
  }
  const at = jump?.getBoundingClientRect()
  if (at && shown(at)) spots.push([Math.min(right, at.left - GAP), Math.min(floor, at.bottom)])
  const spot = spots.find(([r, b]) => r - width > main.getBoundingClientRect().left && free(r, b)) ||
    [right, Math.min(floor, band && shown(band) ? band.top : floor, ...tops) - GAP]
  set(button, "right: " + Math.round(window.innerWidth - spot[0]) + "px; bottom: " + Math.round(window.innerHeight - spot[1]) + "px")
  return [button, main, side, ...things].filter(Boolean)
}
