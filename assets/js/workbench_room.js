// Whether the workbench has room beside the text (ontic.web.threads.req.workbench_place): "both" with
// the Inspector, "one" alone, "over" when it would cover the thread. app.css reckons it. On the
// phone all of the panel is one sheet ("phone").
const ONE = 359, BOTH = 719

export const workbenchRoom = () => {
  if (matchMedia("(width < 47.5625rem)").matches) return "phone"
  const left = parseFloat(getComputedStyle(document.documentElement).getPropertyValue("--o-wb-left"))
  return left >= BOTH ? "both" : left >= ONE ? "one" : "over"
}
