// What waits in a thread is one line there, and its card opens beside it. Answers and new messages
// move no line, the keys stay in the workbench, and none of them stops the agent
// (ontic.web.threads.req.workbench).
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], moved = [], storageState = await page.context().storageState()
  await act("seed-workbench")
  const chat = new URL("/chat/paint-shop", page.url()).href
  const views = [[1728, 1080], [1440, 900], [1248, 800], [390, 844]]
  for (const colorScheme of ["dark", "light"]) for (const [width, height] of views) {
    // Beside the text it is open all the time, and only over it, or as a sheet, does it close.
    const phone = width === 390, stands = width >= 1440, at = width + "-" + colorScheme
    const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
    const tab = await page.context().browser().newPage({
      viewport: {width, height}, storageState, colorScheme, hasTouch: phone
    })
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push(at + " page error: " + e.message.slice(0, 200)))
    const shot = async name => {
      await tab.waitForTimeout(350)
      await tab.addStyleTag({content: "#thread-cwd { visibility: hidden }"})
      await tab.screenshot({path: proof + "/workbench-" + name + "-" + at + ".png"})
    }
    const open = "#thread-workbench[data-state=open]", shown = open + " .o-workbench-item:not([hidden])"
    const opened = () => tab.locator(open).waitFor()
    const closed = () => tab.waitForSelector("#thread-workbench[data-state=closed]", {state: "attached"})
    const wide = () => tab.evaluate(() => document.documentElement.scrollWidth - innerWidth)
    try {
      await tab.addInitScript(() => {
        window.locks = []
        window.addEventListener("ontic:interaction", e => window.locks.push(e.detail.on))
      })
      await tab.goto(chat)
      await tab.waitForSelector(".phx-connected #entries[data-thread-ready=true]", {state: "attached"})
      // The messages before and after them come while the page is open.
      for (let n = 0; n < 8; n++) await act("live-reply")
      await act("ask-workbench")
      for (let n = 0; n < 8; n++) await act("live-reply")
      const waits = tab.locator("#entries section[data-marker][data-status=pending]")
      await waits.first().waitFor()
      await tab.waitForTimeout(800)
      const ids = await waits.evaluateAll(all => all.map(el => el.id))
      want(ids.length === 4, "waiting lines " + ids)
      const tall = await waits.evaluateAll(all => all.map(el => el.getBoundingClientRect().height))
      want(tall.every(h => h === (phone ? 58 : 52)), "heights " + tall)

      // Out of view the pill leads there, and it opens the oldest one.
      const pill = tab.locator("#ask-pill-button")
      const scroll = async by => {
        await tab.mouse.move(phone ? 195 : width / 2, 400)
        await tab.mouse.wheel(0, by)
        await tab.waitForTimeout(500)
      }
      if (stands) {
        await opened()
        want(await tab.locator("#thread-workbench #workbench-rows [data-item]").count() === 4, "what came is not in its list")
        want(!await tab.locator("#workbench-close").count(), "a Close beside the text")
        want(await tab.evaluate(() => !document.getElementById("thread-workbench").contains(document.activeElement)), "it took the keys")
        await scroll(-9000)
        want(!await pill.count(), "a pill beside the open workbench")
      }
      if (!stands && !await pill.count()) await scroll(9000)
      if (!stands && !await pill.count()) await scroll(-9000)
      if (stands) {}
      else if (await pill.count()) {
        await shot("1-pill")
        await pill.click()
        await opened()
        await tab.locator(shown + " #wb-" + ids[0]).waitFor()
        want(!await pill.count(), "pill over the open workbench")
        await tab.locator("#workbench-close").click()
        await closed()
      } else want(false, "no pill")

      const put = id => tab.evaluate(id => document.getElementById(id).scrollIntoView({block: "center", behavior: "instant"}), id)
      await tab.evaluate(() => document.getElementById("main").dispatchEvent(new WheelEvent("wheel", {deltaY: -40, bubbles: true})))
      await put(ids[1])
      await tab.waitForTimeout(500)
      const place = () => tab.evaluate(ids => {
        const mark = document.getElementById(ids[1]).closest("#entries > *")
        let word = mark
        while (word && !word.querySelector("article")) word = word.previousElementSibling
        if (!word) throw Error("no reply above the lines")
        return {
          marks: ids.map(id => document.getElementById(id).getBoundingClientRect().top),
          word: word.querySelector("article").getBoundingClientRect().top
        }
      }, ids)
      const still = async (what, before, wraps = false) => {
        const now = await place()
        const by = Math.max(...now.marks.map((top, i) => Math.abs(top - before.marks[i])), Math.abs(now.word - before.word))
        // The reply over the lines wraps anew as the width changes. The lines stay.
        const line = Math.max(...now.marks.map((top, i) => Math.abs(top - before.marks[i])))
        if (wraps) moved.push(at + " " + what + " " + line.toFixed(1) + ", the reply over them " + by.toFixed(1))
        want((wraps ? line : by) <= 1, what + " moved " + (wraps ? line : by).toFixed(1) + " px")
      }
      await shot("2-marker")

      // One tap on the line's far end, and the buttons are in sight.
      const before = await place()
      const box = await tab.locator("#" + ids[0] + "-marker").boundingBox()
      if (phone) await tab.touchscreen.tap(box.x + box.width - 6, box.y + 6)
      else await tab.mouse.click(box.x + box.width - 6, box.y + 6)
      await opened()
      await tab.waitForTimeout(400)
      if (!phone) await still("opening", before)
      if (stands) want(await tab.evaluate(() => document.getElementById("thread-workbench").contains(document.activeElement)), "the keys stayed in the thread")
      // On the phone they stand at the end of a long card, which wave70 holds.
      if (phone) await tab.locator(shown).evaluate(card => card.scrollTo(0, card.scrollHeight))
      const buttons = await tab.locator(shown + " [id$='-controls'] button:visible").evaluateAll(all => all.map(b => {
        const r = b.getBoundingClientRect(), y = r.top + r.height / 2
        return r.height > 0 && r.top >= 0 && r.bottom <= innerHeight && b.contains(document.elementFromPoint(r.left + r.width / 2, y))
      }))
      want(buttons.length >= 4 && buttons.every(Boolean), "buttons in sight " + buttons)
      want(await tab.locator(shown + " .o-button[data-intent=irreversible]").count() === 0, "a decision with an irreversible button")
      want(await tab.locator("#" + ids[0] + "-marker[aria-current=true]").count() === 1, "marker not lit")
      want(await wide() <= 0, "scrolls sideways")
      await shot("3-card")

      // Typed words stay over another item and a closed workbench.
      const field = tab.locator(shown + " textarea")
      const card = n => tab.locator(shown + " #wb-" + ids[n]).waitFor()
      await field.fill("As on the old map.")
      await tab.locator("#workbench-after").click()
      await tab.locator(shown + " #wb-" + ids[1]).waitFor()
      await tab.locator("#workbench-before").click()
      await card(0)
      want(await field.inputValue() === "As on the old map.", "words lost to another item")
      await tab.locator(stands ? "#workbench-back" : "#workbench-close").click()
      if (!stands) await closed()
      await tab.locator("#" + ids[0] + "-marker").click()
      await opened()
      await card(0)
      want(await field.inputValue() === "As on the old map.", "words lost to a closed workbench")
      await field.fill("")

      // Keys, while the agent works.
      const work = act("long-code")
      await tab.waitForSelector("#composer[data-running=true]", {state: "attached"})
      const start = await place()
      const focus = () => tab.evaluate(() => document.activeElement.id)
      const seen = () => tab.locator(shown + " > section").getAttribute("id")
      const press = async key => { await tab.keyboard.press(key); await tab.waitForTimeout(250) }
      await tab.locator("#thread-workbench").focus()
      await press("j")
      want(await seen() === "wb-" + ids[1], "j went to " + await seen())
      await press("k")
      want(await seen() === "wb-" + ids[0], "k went to " + await seen())
      await press("[")
      want(await seen() === "wb-" + ids[3], "[ went to " + await seen())
      await press("1")
      want(!/-opt-|-approve/.test(await focus()), "a digit reached " + await focus())
      await press(".")
      await press("]")
      await press("2")
      want((await focus()).endsWith("-opt-1"), "2 focused " + await focus())
      want(await tab.locator("#" + ids[0] + "[data-status=pending]").count() === 1, "a digit answered")
      await shot("4-digit")
      await press("Enter")
      await tab.waitForSelector("#" + ids[0] + "[data-status=answered]", {state: "attached"})
      await tab.locator("#workbench-next").waitFor()
      await shot("5-answered")
      want(await tab.locator(shown + " [id$='-answered-undo']").evaluate(b => {
        const r = b.getBoundingClientRect()
        return b.contains(document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2))
      }), "Undo is out of sight")
      want(await tab.evaluate(() => document.getElementById("thread-workbench").contains(document.activeElement)), "focus left with the button")
      await still("the first answer", start)
      for (const n of [1, 2]) {
        await tab.locator("#workbench-next").click()
        await tab.locator(shown + " #wb-" + ids[n] + "-opt-0").click()
        await tab.waitForSelector("#" + ids[n] + "[data-status=answered]", {state: "attached"})
      }
      await still("three answers", start)
      // Out of the field first, and what is typed stays.
      const note = tab.locator(shown + " textarea")
      await note.fill("Not before noon.")
      await press("Escape")
      want(await focus() === "thread-workbench" && await note.inputValue() === "Not before noon.", "Escape in a field")
      await note.fill("")
      await tab.locator("#thread-workbench").focus()
      await press("Escape")
      want(await tab.locator("#workbench-list:visible").count() === 1, "Escape did not go to the list")
      await shot("6-list")
      want(await wide() <= 0, "the list scrolls sideways")
      await press("Escape")
      if (stands) await opened()
      else await closed()
      await tab.waitForTimeout(400)
      const back = await focus()
      want(stands ? back === "" : /-marker$|workbench-toggle/.test(back), "focus went to " + back)
      if (/-marker$/.test(back)) await press("Escape")
      want(await tab.inputValue("#composer-input") === "", "a key reached the message field")
      if (!phone) await still("closing", start)
      await work
      await tab.waitForTimeout(1200)
      // On a busy machine the reply ends before the last key, so only its end says that none stopped it.
      want(await tab.evaluate(() => [...document.querySelectorAll("#entries article")].at(-1)?.innerText.includes("That is all.")), "a key stopped the agent")
      const locks = await tab.evaluate(() => window.locks)
      want(locks.length > 0 && locks.at(-1) === false, "the thread is still held: " + locks)
      await shot("7-thread")
      // The held call is answered too, so the next size starts from none.
      await put(ids[3])
      await tab.locator("#" + ids[3] + "-marker").click()
      await tab.locator(shown + " #wb-" + ids[3] + "-deny").click()
      await tab.waitForSelector("#" + ids[3] + "[data-status=denied]", {state: "attached"})
      await tab.waitForTimeout(7000)
    } catch (error) {
      misses.push(at + ": " + error.message.slice(0, 300))
      await shot("failed")
    } finally {
      await tab.close()
    }
  }
  console.log("   moved by the width: " + moved.join(", "))
  if (misses.length) throw Error(misses.join(" | "))
}
