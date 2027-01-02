// The thread's commands stand in a rail at the right of its column, clear of the text, the message
// field, the header and every card. A column with no room for it has More alone
// (ontic.web.threads.req.edge_commands).
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState()
  await act("seed-commands")
  await act("seed-answered-there")
  const here = "/chat/seed-bank", linked = "/instances/sparebox/chat/invoice-far"

  // rail: whether there is room for it. card: whether the workbench stands beside the thread.
  const views = [
    {name: "1600-open", width: 1600, rail: true, card: true},
    {name: "1600-closed", width: 1600, rail: true, card: false, off: true},
    {name: "1440-open", width: 1440, rail: false, card: true},
    {name: "1440-paired", width: 1440, rail: false, card: true, pair: true},
    {name: "1728-paired", width: 1728, rail: false, card: true, pair: true},
    {name: "1280-folded", width: 1280, rail: true, card: true, fold: true},
    {name: "1280-over", width: 1280, rail: true, card: false, over: true},
    {name: "1600-linked", width: 1600, rail: true, card: true, path: linked},
    {name: "1600-short", width: 1600, height: 480, rail: false, card: true},
    {name: "390", width: 390, height: 844, rail: false, card: false}
  ]
  const look = tab => tab.evaluate(() => {
    const seen = el => !!el && el.checkVisibility({visibilityProperty: true}) && el.getClientRects().length > 0
    const box = el => { const {left, top, right, bottom} = el.getBoundingClientRect(); return {left, top, right, bottom} }
    const rail = document.getElementById("thread-commands"), strip = document.getElementById("thread-commands-strip")
    const all = what => [...document.querySelectorAll(what)].filter(seen)
    const buttons = [...strip.querySelectorAll("button")]
    const probe = document.createElement("i")
    probe.style.color = "var(--o-edge)"
    document.body.append(probe)
    const edge = getComputedStyle(probe).color
    probe.remove()
    const shown = seen(strip), at = shown && box(rail), main = document.getElementById("main")
    const parts = {
      card: all(".o-workbench[data-state=open], .o-inspector:not([data-under])"), text: all("#entries article, #entries pre, #entries table"),
      field: all("#composer, #dock-band > *"), header: all("#thread-top"), marks: all("#thread-rail [data-marks] > i")
    }
    return {
      shown, width: at && at.right - at.left, left: at && at.left, right: at && at.right,
      over: shown ? Object.entries(parts).flatMap(([name, els]) => els.map(box).filter(b =>
        name === "header" ? buttons.some(x => box(x).top < b.bottom) : b.left < at.right - 12.5 && b.right > at.left + 0.5 || name === "card" && b.left < at.right - 0.5).map(() => name)) : [],
      marks: parts.marks.length, texts: parts.text.length, cards: parts.card.length,
      dead: shown ? buttons.filter(b => { const r = box(b); return !b.contains(document.elementFromPoint((r.left + r.right) / 2, (r.top + r.bottom) / 2)) }).map(b => b.id) : [],
      faint: shown ? buttons.filter(b => b.getAttribute("aria-expanded") !== "true" && getComputedStyle(b).color !== edge).map(b => b.id) : [],
      stops: buttons.filter(b => b.tabIndex === 0).length, titles: buttons.filter(b => b.title).length,
      // The text and the message field keep one right edge.
      ends: [document.querySelector("#composer"), document.getElementById("thread-body")].map((el, n) => Math.round(box(el).right - (n ? parseFloat(getComputedStyle(el).paddingRight) : 0))),
      text: document.getElementById("entries").getBoundingClientRect().width,
      flat: document.documentElement.scrollWidth <= innerWidth && main.scrollWidth <= main.clientWidth
    }
  })

  for (const colorScheme of ["dark", "light"]) for (const view of views) {
    const {name, width, height = 900, rail, card} = view, at = name + "-" + colorScheme
    const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
    const tab = await page.context().browser().newPage({viewport: {width, height}, storageState, colorScheme, hasTouch: width === 390})
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push(at + " page error: " + e.message.slice(0, 200)))
    const shot = part => tab.screenshot({path: proof + "/commands-" + part + "-" + at + ".png"})
    const tip = id => tab.locator("#" + id + " .o-commands-tip").evaluate(el => +getComputedStyle(el).opacity)
    const focused = () => tab.evaluate(() => document.activeElement.id)
    try {
      await tab.goto(new URL(view.path || here, page.url()).href)
      await tab.waitForSelector(".phx-connected #composer-input")
      await tab.waitForSelector("#thread-commands", {state: "attached"})
      if (view.fold) await tab.evaluate(() => window.dispatchEvent(new CustomEvent("ontic:toggle-sidebar")))
      await tab.waitForTimeout(900)
      if (view.pair) await tab.locator("#workbench-cards").click()
      // The workbench does not close where it has room, so this draws the thread without it.
      if (view.off) await tab.addStyleTag({content: "#thread { --o-wb-track: 0px !important } .o-workbench, .o-panel-bar { display: none !important }"})
      await tab.waitForTimeout(900)
      const s = await look(tab)
      await shot("rest")
      want(s.shown === rail, "the rail is " + (s.shown ? "there" : "gone") + " " + JSON.stringify(s))
      want(!s.over.length, "it lies over " + [...new Set(s.over)])
      want(!s.dead.length && !s.faint.length, "covered: " + s.dead + ", not at edge: " + s.faint)
      want(s.stops === 1 && !s.titles, s.stops + " Tab stops and " + s.titles + " titles")
      want(view.path || s.texts > 3, "the page shows " + s.texts + " messages")
      want(s.flat, "the page scrolls sideways")
      want(width === 390 || s.cards > 0 === card, "there are " + s.cards + " cards")
      want(width === 390 || s.text >= 538, "the text has " + s.text + " px")
      if (width > 390) want(Math.abs(s.ends[0] - s.ends[1]) <= 24, "the field and the text end at " + s.ends)
      // Every command is in More too, whatever the room.
      want(await tab.locator("#thread-more-toggle").isVisible(), "no More")
      if (!rail) continue
      want(Math.round(s.width) === 48, "it is " + s.width + " px wide")
      if (!card) want(Math.abs(s.right - await tab.evaluate(() => document.getElementById("main").getBoundingClientRect().left + document.getElementById("main").clientWidth)) <= 0.5, "it ends at " + s.right)
      if (name === "1600-open") want(s.marks > 1, "the turns have no marks")

      // A label waits for a pointer that rests, and opens to the left.
      const find = await tab.locator("#thread-commands-strip button").nth(1).boundingBox()
      const second = await tab.locator("#thread-commands-strip button").nth(1).getAttribute("id")
      await tab.mouse.move(find.x + 16, find.y + 16)
      await tab.waitForTimeout(80)
      want(await tip(second) === 0, "a label shows at once")
      await tab.waitForTimeout(500)
      want(await tip(second) === 1, "no label shows")
      const label = await tab.locator("#" + second + " .o-commands-tip").boundingBox()
      want(label.x + label.width <= find.x && label.y >= 58, "the label stands at " + JSON.stringify(label))
      await shot("label")
      await tab.mouse.move(600, 450)

      // One Tab stop, and the arrows, Home and End move.
      const ids = await tab.locator("#thread-commands-strip button").evaluateAll(all => all.map(b => b.id))
      const press = async (key, id) => { await tab.keyboard.press(key); want(await focused() === id, key + " goes to " + await focused()) }
      await tab.locator("#" + ids[0]).focus()
      await press("ArrowDown", ids[1])
      await press("ArrowUp", ids[0])
      await press("ArrowUp", ids.at(-1))
      await press("Home", ids[0])
      await press("End", ids.at(-1))
      await press("ArrowUp", ids.at(-2))
      await tab.waitForTimeout(300)
      want(await tip(ids.at(-2)) === 1, "the keys show no label")
      await shot("focus")
      await tab.evaluate(() => { window.escapes = 0; window.addEventListener("keydown", e => e.key === "Escape" && window.escapes++) })
      await press("Escape", ids.at(-2))
      await tab.waitForTimeout(300)
      want(await tip(ids.at(-2)) === 0 && await tab.evaluate(() => window.escapes) === 0, "Escape leaves the label or goes on")
      await press("Escape", ids.at(-2))
      want(await tab.evaluate(() => window.escapes) === 1, "the second Escape does not go on")
      await tab.keyboard.press("Tab")
      want(!(await focused()).startsWith("edge-"), "Tab stays in the rail")
      await tab.keyboard.press("Shift+Tab")
      want(await focused() === ids.at(-2), "Shift Tab comes back to " + await focused())
      if (view.off) continue

      // What a command opens lies beside the rail or over the thread, and never under it.
      const lit = id => tab.locator("#" + id).getAttribute("aria-expanded")
      await tab.locator("#edge-info").click()
      await tab.waitForTimeout(1200)
      want(await lit("edge-info") === "true", "Session info is not lit")
      const open = await look(tab)
      want(!open.over.length && !open.dead.length, "with Session info it lies over " + open.over + ", covered " + open.dead)
      await shot("info")
      if (!view.over && open.shown) {
        await tab.locator("#edge-turns").click()
        await tab.waitForTimeout(900)
        want(await lit("edge-turns") === "true" && await lit("edge-info") === "false", "the list is not the one lit")
        const list = await tab.locator("#turn-index").boundingBox(), beside = await look(tab)
        want(!beside.shown || beside.right <= list.x + 12.5, "the list at " + list.x + " covers the rail, which ends at " + beside.right)
        await shot("turns")
        if (beside.shown) {
          await tab.locator("#edge-info").click()
          await tab.waitForTimeout(600)
          want(!await tab.locator("#turn-index").isVisible() && await lit("edge-info") === "true", "Session info does not come back")
        }
      }
      // Over the thread no key reaches what the card covers.
      if (view.over) want(!open.shown, "the card covers commands that take keys")
    } catch (error) {
      misses.push(at + ": " + error.message.slice(0, 300))
      await shot("failed")
    } finally {
      await tab.close()
    }
  }
  if (misses.length) throw Error(misses.join(" | "))
}
