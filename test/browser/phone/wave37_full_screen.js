// The workbench in full screen is the same panel grown in its place: what is typed stays, the thread
// behind it moves nothing and takes no key, and every way out leads back beside it
// (ontic.web.threads.req.workbench_full).
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState()
  await act("seed-full-screen")
  const chat = new URL("/chat/boat-shed", page.url()).href
  for (const colorScheme of ["dark", "light"]) for (const [width, height] of [[1728, 1080], [1440, 900], [1248, 800], [390, 844]]) {
    const phone = width === 390, at = width + "-" + colorScheme
    const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
    const tab = await page.context().browser().newPage({viewport: {width, height}, storageState, colorScheme, hasTouch: phone})
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push(at + " page error: " + e.message.slice(0, 200)))
    const shot = async name => {
      await tab.waitForTimeout(350)
      await tab.addStyleTag({content: "#thread-cwd { visibility: hidden }"})
      await tab.screenshot({path: proof + "/full-" + name + "-" + at + ".png"})
    }
    const shown = "#thread-workbench[data-state=open] .o-workbench-item:not([hidden])"
    const full = tab.locator("#thread-workbench[data-fullscreen=true]"), beside = tab.locator("#thread-workbench[data-state=open]:not([data-fullscreen])")
    const box = () => tab.evaluate(() => {
      const {left, top, right, bottom} = document.getElementById("thread-workbench").getBoundingClientRect()
      return [left, top, innerWidth - right, innerHeight - bottom].map(Math.round).join()
    })
    try {
      await tab.goto(chat)
      await tab.waitForSelector(".phx-connected #entries[data-thread-ready=true]", {state: "attached"})
      for (let n = 0; n < 6; n++) await act("live-reply")
      await act("ask-workbench")
      const marks = tab.locator("#entries section[data-marker][data-status=pending]")
      await marks.first().waitFor()
      await tab.waitForTimeout(800)
      const ids = await marks.evaluateAll(all => all.map(el => el.id))
      await tab.locator("#" + ids[0] + "-marker").click()
      await beside.waitFor()
      await tab.waitForTimeout(600)
      // The answers stand one over the other beside the thread, as on the phone.
      const lefts = await tab.locator(shown + " [id$='-controls'] button:visible").evaluateAll(all => all.map(b => Math.round(b.getBoundingClientRect().left)))
      want(lefts.length >= 4 && new Set(lefts).size === 1, "the buttons are not stacked: " + lefts)
      await shot("1-beside")

      const note = tab.locator(shown + " .o-own-words textarea")
      await note.fill("As on the old map.")
      await tab.evaluate(() => { window.panel_ = document.getElementById("thread-workbench"); window.note_ = panel_.querySelector(".o-workbench-item:not([hidden]) .o-own-words textarea") })
      const place = () => tab.evaluate(ids => ids.map(id => document.getElementById(id).getBoundingClientRect()).map(r => [r.left, r.top, r.width]).flat(), ids)
      const start = await place()
      const still = async what => {
        const by = Math.max(...(await place()).map((x, i) => Math.abs(x - start[i])))
        want(by <= 1, what + " moved the thread " + by.toFixed(1) + " px")
      }
      // f in a field is a letter.
      await note.focus()
      await tab.keyboard.press("f")
      want(await note.inputValue() === "As on the old map.f" && !await full.count(), "f in a field")
      await tab.locator("#thread-workbench").focus()
      await tab.keyboard.press("f")
      await full.waitFor()
      await tab.waitForTimeout(500)
      want(await box() === (phone ? "0,0,0,0" : "12,12,12,12"), "full screen stands at " + await box())
      want(await tab.evaluate(() => panel_ === document.getElementById("thread-workbench") && note_.isConnected && note_.value === "As on the old map.f"), "the panel or the words are new")
      want(await tab.evaluate(() => !!document.getElementById("composer-input").closest("[inert]") && !document.getElementById("thread-workbench").closest("[inert]")), "the page behind takes keys")
      await still("full screen")
      const card = await tab.locator(shown + " > section").boundingBox()
      // With the rail beside it the middle is that of the room left.
      const from = await tab.locator("#workbench-list").evaluate(el => el.getClientRects().length ? el.getBoundingClientRect().right : 0)
      const middle = from ? (from + width - 12) / 2 : width / 2
      want(card.width <= 721 && Math.abs(card.x + card.width / 2 - middle) <= 8, "the card stands at " + JSON.stringify(card))
      want(await tab.evaluate(() => document.documentElement.scrollWidth <= innerWidth), "scrolls sideways")
      const off = await tab.locator("#workbench-body > header button:visible").evaluateAll(all => all.filter(b => {
        const r = b.getBoundingClientRect()
        return r.left < 0 || r.right > innerWidth || !b.contains(document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2))
      }).map(b => b.id))
      want(!off.length, "out of reach in the header: " + off)
      // The thread's commands come out at the right edge. Here they stay under it, open or not.
      if (!phone) {
        const over = await tab.evaluate(() => {
          const commands = document.getElementById("thread-commands"), strip = document.getElementById("thread-commands-strip"), was = commands.hasAttribute("data-out")
          strip.style.transition = "none"
          commands.setAttribute("data-out", "")
          const {left, top, height, width} = strip.getBoundingClientRect()
          const seen = [1, 3, 5].map(n => document.elementFromPoint(left + width / 2, top + height * n / 6)).some(el => el?.closest("#thread-commands"))
          commands.toggleAttribute("data-out", was)
          strip.style.transition = ""
          return seen
        })
        want(!over, "the thread's commands lie over it")
      }
      await shot("2-full")

      // What opens over any page opens over this one too, awake and on top. Escape closes only that.
      const over = async (what, open, part) => {
        await open()
        await tab.locator(part).first().waitFor()
        await tab.waitForTimeout(500)
        const [inert, top] = await tab.locator(part).first().evaluate(el => {
          const r = el.getBoundingClientRect()
          return [!!el.closest("[inert]"), el.contains(document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2))]
        })
        want(!inert && top, what + (inert ? " is dead" : " is covered"))
        want(await tab.locator(part).first().evaluate(el => { const root = el.closest("[role=menu], .o-sheet"); root.contains(document.activeElement) || el.focus(); return root.contains(document.activeElement) }), what + " takes no keys")
        await tab.keyboard.press("Escape")
        await tab.locator(part).first().waitFor({state: "hidden"})
        await tab.waitForTimeout(300)
        want(await full.count() === 1, "Escape in " + what + " ended full screen")
      }
      await tab.locator("#thread-workbench").focus()
      await over("Search", () => tab.keyboard.press("ControlOrMeta+k"), "#palette-query")
      await over("the snooze menu", () => tab.locator(shown + " [data-snooze]").click(), "#shell-snooze-menu [role=menuitem]")
      await over("a picture", () => tab.locator(shown + " [aria-label='Open Sign.png']").click(), "#about-sheet header button:visible")

      // Turns come in behind it.
      await act("live-reply")
      await tab.waitForFunction(() => /^1 new turn$/.test(document.getElementById("workbench-live-words")?.textContent))
      await still("a new turn")
      const work = act("long-code")
      await tab.waitForFunction(() => /^Live|new turn/.test(document.getElementById("workbench-live-words")?.textContent))
      await still("an answer on its way")
      want(await tab.locator("#workbench-full").evaluate(b => b.getBoundingClientRect().right <= innerWidth), "the words push Close out")
      await shot("3-live")
      await tab.keyboard.press("Escape")
      await beside.waitFor()
      want(await tab.locator(shown + " #wb-" + ids[0]).count() === 1, "Escape left the item")
      want(await tab.locator("#composer[data-running=true]").count() === 1, "Escape stopped the agent")
      want(await note.inputValue() === "As on the old map.f", "the words are gone")
      want(!await tab.evaluate(() => document.getElementById("composer-input").closest("[inert]")), "the page stays shut")
      await still("coming back")
      await work
      await tab.waitForTimeout(800)

      // The other ways out. A dropped line is none.
      await tab.locator("#workbench-full").click()
      await full.waitFor()
      await tab.evaluate(() => new Promise(done => { liveSocket.disconnect(() => { liveSocket.connect(); done() }) }))
      await tab.waitForSelector(".phx-connected #entries[data-thread-ready=true]", {state: "attached"})
      await tab.waitForTimeout(800)
      want(await full.count() === 1 && await tab.locator(shown + " #wb-" + ids[0]).count() === 1, "a dropped line ended full screen")
      want(await tab.evaluate(() => !!document.getElementById("composer-input").closest("[inert]")), "the page takes keys after a dropped line")
      if (!phone) {
        await tab.mouse.click(5, 5)
        await beside.waitFor()
        await tab.locator("#workbench-full").click()
        await full.waitFor()
      }
      await act("live-reply")
      // Its words change while the button is down, as they can with every turn.
      await tab.locator("#workbench-live").waitFor()
      const live = await tab.locator("#workbench-live").boundingBox()
      await tab.mouse.move(live.x + live.width / 2, live.y + live.height / 2)
      await tab.mouse.down()
      const words = await tab.locator("#workbench-live-words").innerText()
      await act("live-reply")
      await tab.waitForFunction(words => document.getElementById("workbench-live-words").innerText !== words, words)
      await tab.mouse.up()
      await beside.waitFor()
      await tab.locator("#workbench-full").click()
      await full.waitFor()
      await tab.locator("#workbench-turn").click()
      await beside.waitFor()
      await tab.waitForTimeout(1200)
      want(await tab.locator("#" + ids[0]).evaluate(el => { const r = el.getBoundingClientRect(); return r.top >= 0 && r.bottom <= innerHeight }), "Show in thread does not show it")
      await note.fill("")
      for (const id of ids) {
        await tab.evaluate(id => document.getElementById(id + "-marker").click(), id)
        await tab.locator(shown + " #wb-" + id).waitFor()
        await tab.locator(shown + " :is(#wb-" + id + "-opt-0, #wb-" + id + "-deny)").click()
        await tab.waitForSelector("#" + id + ":not([data-status=pending])", {state: "attached"})
      }
      await tab.waitForTimeout(7000)
    } catch (error) {
      misses.push(at + ": " + error.message.slice(0, 300))
      await shot("failed")
    } finally {
      await tab.close()
    }
  }
  if (misses.length) throw Error(misses.join(" | "))
}
