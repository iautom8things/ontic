// Whether the workbench has room beside the text (ontic.web.threads.req.workbench_place): "both" with
// the Inspector, "one" alone, "over" when it would cover the thread. app.css reckons it. On the
// phone all of the panel is one sheet ("phone").
// data-pair says that they asked for two cards (ontic.web.threads.req.two_cards): "wide", or "tight"
// with narrower cards and no margin for the marks of the turns. data-cards="one" is their choice of
// one card in a window with room for two.
const ONE = 359, BOTH = 719, TIGHT = 651, CARDS = "ontic:panel-cards"
const root = document.documentElement
const left = () => parseFloat(getComputedStyle(root).getPropertyValue("--o-wb-left"))

export const workbenchRoom = () => {
  if (matchMedia("(width < 47.5625rem)").matches) return "phone"
  const px = left()
  if (px >= (root.dataset.pair === "tight" ? TIGHT : BOTH) && root.dataset.cards !== "one") return "both"
  return px >= ONE ? "one" : "over"
}

// Makes the cards as wide as the room allows, and says whether two fit.
export const fitPair = () => {
  for (const [pair, least] of [["wide", BOTH], ["tight", TIGHT]]) {
    root.dataset.pair = pair
    if (left() >= least) return true
  }
  delete root.dataset.pair
  return false
}

// Whether two cards fit once the sidebar is folded.
export const canPair = () => {
  const css = getComputedStyle(root), main = document.getElementById("main")
  if (!main || matchMedia("(width < 47.5625rem)").matches) return false
  const side = root.dataset.sidebar === "hidden" ? 0 : main.getBoundingClientRect().left - 14 * parseFloat(css.fontSize) / 4
  const marks = root.dataset.pair === "tight" ? 0 : 11 * parseFloat(css.fontSize) / 4
  return left() + side + marks >= TIGHT
}

export const keepCards = one => {
  one ? root.dataset.cards = "one" : delete root.dataset.cards
  try { one ? localStorage.setItem(CARDS, "one") : localStorage.removeItem(CARDS) } catch (_) {}
}
