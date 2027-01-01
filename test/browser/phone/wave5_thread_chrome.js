// Signed-in triage-pm thread with a usage reading, repeated "Checkpoint" messages
// and a long fence followed by at least one screen of history.
async page => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const storageState = await page.context().storageState()
  const check = (ok, why, data) => { if (!ok) throw Error(why + " " + JSON.stringify(data)) }
  const results = []
  for (const width of [390, 1440]) for (const colorScheme of ["light", "dark"]) {
    const phone = width === 390
    const tab = await page.context().browser().newPage({storageState, colorScheme, isMobile: phone,
      hasTouch: phone, viewport: {width, height: 844}})
    tab.setDefaultTimeout(45000)
    const shot = name => tab.screenshot({animations: "disabled",
      path: proof + "/" + name + "-" + width + "-" + colorScheme + ".png"})
    const frames = () => tab.evaluate(() => new Promise(resolve =>
      requestAnimationFrame(() => requestAnimationFrame(() => resolve()))))
    try {
      await tab.goto(page.url())
      await tab.locator(".phx-connected #entries [data-head]").first().waitFor()
      if (phone) {
        // The phone header holds at most Workbench, Ledger and More after the
        // name in one 52 px row; Search and the usage ring sit in More.
        await tab.locator("#thread-more #usage-rings").waitFor({state: "attached"})
        for (const w of [320, 390]) {
          await tab.setViewportSize({width: w, height: 844})
          const header = await tab.evaluate(() => {
            const el = id => document.getElementById(id)
            const box = id => el(id).getBoundingClientRect()
            const ids = ["workbench-toggle", "ledger-attention", "thread-more-toggle"].filter(id => el(id) && box(id).width)
            return {
              ids,
              order: [...ids].sort((a, b) => box(a).x - box(b).x),
              height: box("thread-header").height,
              search: !!document.querySelector("#thread-header #thread-search, #thread-header #usage-rings"),
              room: box("thread-title-line").width,
              clipped: el("thread-title").scrollWidth > el("thread-title").clientWidth,
              edit: box("thread-definition").width,
              overflow: el("main").scrollWidth - el("main").clientWidth
            }
          })
          check(header.order.join() === header.ids.join() && header.ids.at(-1) === "thread-more-toggle" &&
            header.height === 52 && !header.search && !header.edit && !header.overflow &&
            (w === 320 ? header.room >= 80 : !header.clipped), "Header " + w, header)
          results.push({w, room: header.room})
        }
      }
      await shot("thread")
      await tab.locator("#thread-more-toggle").click()
      const more = tab.locator("#thread-more[data-state=open]")
      await more.waitFor()
      await shot("more")
      check(await more.evaluate(el => el.scrollWidth <= el.clientWidth &&
        new Set([...el.querySelectorAll("button,a")].filter(b => b.clientWidth && b.querySelector(".size-4"))
          .map(b => b.querySelector(".size-4").getBoundingClientRect().left)).size <= 1),
        "More width or label alignment")
      if (phone) {
        check(await tab.locator("#thread-definition-phone").isVisible(), "Missing Edit agent")
        await tab.locator("#thread-tickets").click()
        await tab.locator("#bw-quick-drawer[data-state=open]").waitFor()
        await shot("tickets")
      }
      await tab.keyboard.press("Escape")
      await more.waitFor({state: "hidden"})
      if (phone) {
        // The Usage row shuts More, so the Inspector it opens is on top.
        await tab.locator("#thread-more-toggle").click()
        await more.waitFor()
        await tab.locator("#thread-more #usage-rings button").click()
        await tab.locator("#thread-inspector").waitFor()
        check(!await more.count(), "More stayed open over the Inspector")
        await tab.keyboard.press("Escape")
        await tab.locator("#thread-inspector").waitFor({state: "hidden"})
      }
      await tab.keyboard.press("ControlOrMeta+f")
      const find = tab.locator("#thread-find-input")
      await find.fill("Checkpoint")
      await tab.waitForFunction(() => CSS.highlights.get("thread-find")?.size > 0 &&
        CSS.highlights.get("thread-find-other")?.size > 0)
      check(phone || (await find.boundingBox()).width <= 320, "Large Find field")
      await shot("find")
      await tab.evaluate(async () => {
        const entries = document.querySelector("#entries")
        for (const sender of ["peer", "system"]) {
          const row = document.createElement("details")
          row.dataset.entry = "sent"
          row.dataset.sender = sender
          row.innerHTML = "<summary>Checkpoint</summary><p data-sent-body>Checkpoint</p>"
          entries.append(row)
          for (const open of [true, false]) {
            row.open = open
            await Promise.resolve()
            const matches = [...CSS.highlights.get("thread-find-other")]
              .filter(range => row.contains(range.startContainer))
            if (matches.length !== Number(open) || matches.some(r => !r.startContainer.parentElement.matches("[data-sent-body]"))) {
              throw Error("Find missed " + sender + " disclosure state")
            }
          }
          row.remove()
        }
      })
      const code = tab.locator(".md-code[data-long]").first()
      await code.locator("[data-show-all]").click()
      const bar = code.locator(".md-code-bar")
      let findGap
      // A late patch can move the page back, so it scrolls there again.
      for (let n = 0; n < 5 && !(Math.abs(findGap) <= 1); n++) {
        await tab.waitForTimeout(300 * n)
        await code.evaluate(el => el.scrollIntoView({block: "center"}))
        await frames()
        findGap = (await bar.boundingBox()).y - await tab.locator("#thread-find").evaluate(el =>
          el.getBoundingClientRect().bottom)
      }
      check(Math.abs(findGap) <= 1 && await bar.evaluate(el => [...el.querySelectorAll("button")].every(b => {
        const box = b.getBoundingClientRect()
        return b.contains(document.elementFromPoint(box.x + box.width / 2, box.y + box.height / 2))
      })), "Find covered code actions", findGap)
      await shot("find-code")
      await tab.locator("#thread-find-close").click()
      await find.waitFor({state: "hidden"})
      await frames()
      const offset = (await bar.boundingBox()).y - await tab.locator("#thread-header").evaluate(el =>
        el.getBoundingClientRect().bottom)
      check(Math.abs(offset) <= 1, "Sticky bar", offset)
      for (const button of await bar.locator("button").all()) {
        const box = await button.boundingBox()
        check(box.width >= 44 && box.height >= 44, "Small code target", box)
      }
      await shot("code")
      await code.locator("[data-copy-code]").click()
      await code.getByText("Copied", {exact: true}).waitFor()
      // The way up reads older messages ahead, which would come in the middle of what follows.
      await tab.locator("#main").evaluate(s => s.dispatchEvent(new WheelEvent("wheel", {deltaY: -50})))
      await tab.locator("#show-earlier").waitFor({state: "detached"})
      await frames()
      const anchor = () => code.evaluate(el => el.closest("#entries > *").getBoundingClientRect().top)
      const top = await anchor()
      await code.locator("[data-collapse-code]").click()
      await frames()
      const drift = Math.abs(await anchor() - top)
      check(drift <= 2 && await code.locator("[data-show-all]").isVisible(), "Collapse moved entry", drift)
      // Repeat with no history below the fence to absorb the lost scroll range.
      // The page's own late patches take away rows the server does not know.
      await page.waitForTimeout(2000)
      const last = await code.evaluateHandle(el => {
        const wrapper = document.createElement("div")
        wrapper.className = "md-prose"
        const clone = el.cloneNode(true)
        clone.setAttribute("data-all", "")
        wrapper.append(clone)
        document.querySelector("#entries").append(wrapper)
        return clone
      })
      await last.evaluate(el => el.scrollIntoView({block: "end"}))
      await frames()
      const clamped = await last.evaluate(el => {
        const main = document.querySelector("#main")
        const before = main.scrollTop
        el.querySelector("[data-collapse-code]").click()
        return before > main.scrollHeight - main.clientHeight
      })
      await frames()
      check(clamped && await last.evaluate(el => {
        const bar = el.querySelector(".md-code-bar").getBoundingClientRect()
        return bar.top >= document.querySelector("#thread-top").getBoundingClientRect().bottom - 1 &&
          bar.bottom <= document.querySelector("#composer-dock").getBoundingClientRect().top
      }), "Final fence header lost after clamping")
      await last.evaluate(el => el.parentElement.remove())
      if (!phone) {
        await tab.evaluate(() => window.dispatchEvent(new Event("ontic:toggle-inspector")))
        await tab.locator("#thread-inspector").waitFor()
        await frames()
        const marks = await tab.evaluate(() => {
          const left = document.querySelector("#main").getBoundingClientRect().left
          const head = document.querySelector("#entries [data-head] [id$='-head']")
          return ["agent", "run", "part", "files", "images"].map(kind => {
            const row = document.createElement("div")
            row.dataset.entry = kind
            row.append(head.cloneNode(true))
            document.querySelector("#entries").append(row)
            const mark = [...row.firstChild.children].find(el => el.matches("span") && el.offsetWidth)
            const gap = mark.getBoundingClientRect().left - left
            row.remove()
            return gap
          })
        })
        check(marks.length && Math.min(...marks) >= 0, "Clipped avatar", marks)
        await shot("inspector")
      }
      results.push({width, colorScheme, offset, drift})
    } finally {
      await tab.close()
    }
  }
  return results
}
