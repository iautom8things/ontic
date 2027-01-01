// Artifacts as a tab beside a thread (ontic.web.threads.req.panel_artifacts): tiles with pictures and
// one artifact in their place, on this machine and on a linked one. The tabs show icons where the
// card has no room for four names (ontic.web.threads.req.panel_tabs).
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState()
  await act("seed-artifacts-beside")
  const names = ["Workbench", "Artifacts", "Decisions", "Logs"]

  for (const colorScheme of ["dark", "light"]) for (const [width, height, card] of [[1966, 1000, 560], [1440, 900, 420], [1440, 901, 360], [1000, 800, 420], [1001, 800, 360], [390, 844, null]]) {
    const phone = width === 390
    const tab = await page.context().browser().newPage({storageState, viewport: {width, height}, colorScheme, hasTouch: phone})
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push("page error: " + e.message.slice(0, 200)))
    let at = width + "-" + card + "-" + colorScheme
    const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
    const el = (selector, opts) => tab.locator(selector, opts)
    const box = selector => el(selector).evaluate(el => { const {x, y, width, height} = el.getBoundingClientRect(); return [x, y, width, height].map(Math.round).join() })
    const shot = async name => { await tab.waitForTimeout(400); await tab.screenshot({path: proof + "/artifacts-" + name + "-" + at + ".png"}) }
    const open = async path => {
      await tab.goto(new URL(path, page.url()).href)
      await el(".phx-connected #thread-top").waitFor()
      await tab.waitForTimeout(900)
      if (phone) return
      if (!await el("#thread-workbench[data-state=open]").count()) await el("#workbench-toggle").click()
      await el("#thread-workbench[data-state=open]").waitFor()
      // It glides in, and a browser with no screen can hold that back for a while.
      await tab.waitForTimeout(100)
      await tab.waitForFunction(() => !document.getElementById("thread-workbench").getAnimations().length)
      await tab.waitForTimeout(300)
    }
    // The lit tab has its name, and the others too where all fit. Each says its name on hover and
    // to a screen reader, draws an icon of its own, and none lies under a button.
    const row = async what => {
      const tabs = await el("#panel-tabs button").evaluateAll(all => all.map(el => {
        const name = el.querySelector(".truncate"), icon = el.querySelector("[class*=hero-]"), b = el.getBoundingClientRect()
        return {
          title: el.title, says: name.textContent.trim(), lit: el.getAttribute("aria-checked") === "true",
          named: name.getBoundingClientRect().width > 4, cut: name.getBoundingClientRect().width > 4 && name.scrollWidth > name.clientWidth,
          icon: icon.checkVisibility() && getComputedStyle(icon).maskImage,
          covered: [b.left + 3, b.right - 3].some(x => !el.contains(document.elementFromPoint(x, b.y + b.height / 2)))
        }
      }))
      const wide = card === 560
      for (const t of tabs) {
        want(t.title === t.says && names.includes(t.says), what + ": a tab says " + t.says + ", and " + t.title + " on hover")
        want(!t.cut && !t.covered, what + ": " + t.says + (t.cut ? " is cut" : " is covered"))
        want(t.named === (t.lit || wide), what + ": the name of " + t.says + (t.named ? " shows" : " is missing"))
        want(!!t.icon === !t.named && t.icon !== "none", what + ": the icon of " + t.says)
      }
      const icons = tabs.map(t => t.icon).filter(Boolean)
      want(new Set(icons).size === icons.length, what + ": two tabs have one icon")
      const under = await el(".o-panel-acts button, [data-panel-head] button").evaluateAll(all => all.filter(el => el.checkVisibility({visibilityProperty: true})).filter(el => {
        const b = el.getBoundingClientRect()
        return [b.left + 2, b.right - 2].some(x => !el.contains(document.elementFromPoint(x, b.y + b.height / 2)))
      }).map(el => el.id))
      want(!under.length, what + " covers these buttons: " + under)
      return tabs
    }
    const drawn = name => tab.waitForFunction(name => {
      const img = [...document.querySelectorAll("[id^=artifact-row-]")].find(e => e.innerText.includes(name))?.querySelector("img")
      return img && !img.hidden && img.complete && img.naturalWidth > 0
    }, name, {timeout: 60000})
    try {
      if (card) await tab.addInitScript(card => top === window && localStorage.setItem("ontic:workbench-width", String(card)), card)
      for (const [where, path] of [["here", "/chat/invoice-desk"], ["linked", "/instances/sparebox/chat/invoice-far"]]) {
        at = where + "-" + width + "-" + card + "-" + colorScheme
        await open(path)
        let before
        if (phone) {
          await tab.goto(new URL(path + "?artifacts=1", page.url()).href)
          if (where === "linked") { await el("#thread-more-toggle").tap(); await el("#artifacts-toggle").tap() }
        } else {
          before = [await box("#thread-workbench"), await box("#panel-tabs"), await box("#thread-col")].join(" ")
          const tabs = await row("Workbench")
          want(tabs.map(t => t.says).join() === names.join(), "the tabs are " + tabs.map(t => t.says))
          await shot("0-tabs")
          await el("#panel-tabs-artifacts").click()
        }
        const sheet = el("#artifacts-sheet[data-state=open]")
        await sheet.locator("#artifacts-rows > li").nth(4).waitFor()
        await tab.waitForTimeout(400)
        const both = !phone && await el("#thread-workbench:not([data-under])").count() > 0
        if (!phone && !both) {
          const place = [await box("#artifacts-sheet"), await box("#thread-col")].join(" ")
          want(place === before.split(" ").filter((_, n) => n !== 1).join(" "), "moved from " + before + " to " + place)
          await row("Artifacts")
        }
        if (where === "here") for (const name of ["invoice-totals.html", "late-payers.html", "sample-invoice.png", "rounding-rule.md"]) await drawn(name)
        want(await el("#artifacts-list").evaluate(el => el.scrollWidth <= el.clientWidth), "the list scrolls sideways")
        await shot("1-tiles")

        // Where they were in the list is where the way back leads.
        await el("#artifacts-list").evaluate(el => el.scrollTo(0, 200))
        const pick = async name => { await sheet.locator("[id^=artifact-pick-]", {hasText: name}).click(); await el("#artifact-name", {hasText: name}).waitFor() }
        const top = await el("#artifacts-list").evaluate(el => el.scrollTop)
        await el("#artifacts-list [id^=artifact-pick-]", {hasText: "receipt-2.md"}).evaluate(el => el.click())
        await el("#artifact-name", {hasText: "receipt-2.md"}).waitFor()
        await el("#artifacts-back").click()
        await el("#artifacts-item-head").waitFor({state: "detached"})
        want(await el("#artifacts-list").evaluate(el => el.scrollTop) === top, "the way back loses the place in the list")
        await el("#artifacts-list").evaluate(el => el.scrollTo(0, 0))

        // A link in a message opens it in the same place, and the page stays.
        const key = await sheet.locator("[id^=artifact-pick-]", {hasText: "rounding-rule.md"}).getAttribute("id")
        await el("#artifacts-close").click()
        await el("#artifacts-sheet").waitFor({state: "detached"})
        await tab.evaluate(item => {
          window.stays = true
          const a = Object.assign(document.createElement("a"), {id: "wave64-link", href: "/artifacts?item=" + item, textContent: "The rounding rule"})
          a.dataset.entity = "page"
          a.style.position = "fixed" // so the text stays where it is
          document.getElementById("thread-col").prepend(a)
          a.click() // at once, since a patch of the page takes it away
        }, (where === "linked" ? "sparebox--" : "") + key.replace("artifact-pick-", ""))
        await el("#artifact-name", {hasText: "rounding-rule.md"}).waitFor()
        want(await tab.evaluate(() => window.stays === true && location.pathname !== "/artifacts"), "the link left the thread")
        if (phone) {
          await tab.waitForTimeout(500)
          want((await el("#artifacts-sheet").boundingBox()).height > height * 0.88, "the artifact has " + (await el("#artifacts-sheet").boundingBox()).height + " px on the phone")
        }
        await el("#wave64-link").evaluateAll(all => all.forEach(a => a.remove()))
        await el("#artifacts-back").click()
        await el("#artifacts-item-head").waitFor({state: "detached"})

        await pick("invoice-totals.html")
        await el("#artifacts-preview iframe").waitFor()
        want((await el("#artifacts-place").innerText()).trim() === "1 / 17", "the place reads " + await el("#artifacts-place").innerText())
        await shot("2-open")
        await el("#artifacts-after").click()
        await el("#artifact-name", {hasText: "late-payers.html"}).waitFor()
        want((await el("#artifacts-place").innerText()).trim() === "2 / 17", "the next one reads " + await el("#artifacts-place").innerText())
        want(await tab.evaluate(() => document.documentElement.scrollWidth <= innerWidth), "the page scrolls sideways")

        if (!phone) {
          await tab.waitForTimeout(1000) // its first load is over
          await el("#artifacts-preview iframe").evaluate(el => { window.wave64 = 0; el.addEventListener("load", () => window.wave64++) })
          await el("#artifacts-full").click()
          await el("#artifacts-sheet.o-panel-wide").waitFor()
          await tab.waitForTimeout(300)
          const [x, , w] = (await box("#artifacts-sheet")).split(",").map(Number)
          want(x === 12 && w === width - 24, "full screen is " + x + " + " + w)
          want(!await el(".o-panel-bar").isVisible(), "the tabs stand over full screen")
          await shot("3-full")
          await tab.keyboard.press("Escape")
          await el("#artifacts-sheet.o-inspector").waitFor()
          if (!both) {
            // Another tab and back: what was open is there, and its frame did not start again.
            await el("#panel-tabs-work").click()
            await el("#thread-workbench:not([data-under])").waitFor()
            want(!await el("#artifacts-sheet").isVisible(), "Artifacts stands over the workbench")
            await el("#panel-tabs-logs").click()
            await el("#thread-inspector, #evidence-drawer").first().waitFor()
            await row("Logs")
            await el("#panel-tabs-artifacts").click()
            await el("#artifact-name", {hasText: "late-payers.html"}).waitFor()
          }
          want(await tab.evaluate(() => window.wave64) === 0, "the page began again")
          await el("#artifacts-sheet").focus()
          await tab.keyboard.press("Escape")
          await el("#artifacts-item-head").waitFor({state: "detached"})
          want(await el("#artifacts-sheet").isVisible(), "Escape on an artifact closes the list too")
          await el("#artifacts-find").click()
          await tab.waitForFunction(() => document.activeElement?.id === "artifacts-query")
          await tab.keyboard.type("late")
          await tab.waitForFunction(() => document.querySelectorAll("#artifacts-rows > li").length === 1)
          await shot("4-search")
          await el("#artifacts-find").click()
          await el("#artifacts-close").click()
          await el("#artifacts-sheet").waitFor({state: "detached"})
          await tab.waitForTimeout(300)
          if (!both) {
            const now = [await box("#thread-workbench"), await box("#panel-tabs"), await box("#thread-col")].join(" ")
            want(now === before, "closing it moves " + before + " to " + now)
          }
        } else {
          await el("#artifacts-close").tap()
          await el("#artifacts-sheet").waitFor({state: "detached"})
          // It gives its step of the browser's history back.
          await tab.waitForFunction(() => !history.state?.onticSheet)
          await tab.waitForTimeout(300)
        }
      }
    } catch (error) {
      misses.push(at + " " + error.message.split("\n").slice(0, 3).join(" "))
      await shot("miss").catch(() => {})
    } finally {
      await tab.close()
    }
  }
  if (misses.length) throw new Error(misses.join("; "))
}
