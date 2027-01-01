// The terminals of a thread in its workbench, on the real socket and a backend that runs nothing
// (ontic.terminals.page): the list, the docked terminal, full screen, a password, a size that a
// native app holds, a long output, an end and the window of its own.
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState()
  const asked = []
  await act("seed-terminals")
  await page.goto(new URL("/threads", page.url()).href)
  const row = page.locator("#main a[data-thread-row]", {hasText: "Tide tables for March"}).first()
  await row.waitFor()
  const path = await row.getAttribute("href")
  for (const look of ["dark", "light"]) for (const width of [1440, 1280, 390]) {
    await act("terminals-three")
    const phone = width === 390, at = width + "-" + look
    const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
    const context = await page.context().browser().newContext({storageState, viewport: {width, height: phone ? 844 : 900},
      colorScheme: look, hasTouch: phone, isMobile: phone, deviceScaleFactor: phone ? 2 : 1})
    const tab = await context.newPage()
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push(at + " page error: " + e.message.slice(0, 200)))
    tab.on("request", r => /terminal\.(js|css)/.test(r.url()) && asked.push(r.url()))
    const el = selector => tab.locator(selector)
    const shot = name => tab.screenshot({path: proof + "/terminals-" + name + "-" + at + ".png"})
    const screen = () => tab.evaluate(() => document.querySelector(".o-terminal:not([data-parked]) .xterm-rows")?.innerText || "")
    const reads = async words => {
      for (let n = 0; n < 60; n++) { if ((await screen()).includes(words)) return true; await tab.waitForTimeout(100) }
      return false
    }
    try {
      asked.length = 0
      await tab.goto(new URL(path, page.url()).href)
      await el(".phx-connected #thread-top").waitFor()
      if (width < 1440) await el("#workbench-toggle").click()
      await el("#workbench-terminal-list").waitFor()
      await tab.waitForTimeout(600)
      want(!asked.length, "the script of a terminal came before one opened")
      await shot("list")

      await el("#workbench-terminal-list button[data-item]").first().click()
      want(await reads("1 failure"), "the screen is not there: " + (await screen()).slice(0, 80))
      want(asked.length === 2, "the script and its styles came " + asked.length + " times")
      await tab.waitForTimeout(500)
      await shot(phone ? "alone" : "docked")
      const room = await tab.evaluate(() => {
        const box = id => document.querySelector(id)?.getBoundingClientRect(), body = box("#workbench-body"), t = box("#workbench-terminal")
        const host = box(".o-terminal:not([data-parked])"), place = box("#terminal-room")
        return {share: t.height / body.height, off: Math.abs(host.top - place.top) + Math.abs(host.height - place.height) + Math.abs(host.width - place.width),
          cursor: !!document.querySelector(".o-terminal:not([data-parked]) .xterm-cursor"), sideways: document.documentElement.scrollWidth > innerWidth}
      })
      want(room.off < 2, "the screen stands " + room.off + " px off its room")
      want(room.cursor, "no cursor")
      want(!room.sideways, "the page scrolls sideways")
      if (!phone) want(room.share >= .53, "the docked terminal has " + room.share)

      if (!phone) {
        // The list stays above, so another terminal is one click away, and the first goes on.
        await el("#workbench-terminal-list button[data-item]").nth(1).click()
        want(await reads("2 files changed"), "the second screen is not there")
        await el("#workbench-terminal-list button[data-item]").first().click()
        want(await reads("1 failure"), "the first screen is gone")
        await act("terminal-long")
        want(await reads("the end"), "a long output does not end")
        await el("#terminal-more-button").click()
        await tab.waitForTimeout(200)
        await shot("more")
        await el("#terminal-more-hide").click()
        await el("#workbench-terminal[data-place=alone]").waitFor()
        await tab.waitForTimeout(300)
        await shot("alone")
        await el("#workbench-back").click()
      } else {
        await el("#workbench-back").click()
        await el("#workbench-terminal-list").waitFor()
      }

      await el("#workbench-terminal-list button[data-item]").nth(1).click()
      want(await reads("2 files changed"), "the shared screen is not there")
      await shot("shared")
      await act("terminal-password")
      await el("#terminal-says[data-says=password]").waitFor()
      await shot("password")
      await act("terminal-no-password")
      await el("#terminal-says:not([data-says=password])").waitFor()

      await act("terminal-native")
      await el("#terminal-width").waitFor()
      await shot("native")
      const wide = await tab.evaluate(() => { const t = document.querySelector(".o-terminal:not([data-parked])"); return t.scrollWidth > t.clientWidth })
      want(wide, "a wider screen does not move sideways")
      await el("#terminal-sideways").focus()
      for (let n = 0; n < 40; n++) await tab.keyboard.press("ArrowRight")
      const moved = await tab.evaluate(() => document.querySelector(".o-terminal:not([data-parked])").scrollLeft)
      want(moved > 20, "the slider moves the screen by " + moved)
      const slid = await tab.evaluate(async () => {
        const t = document.querySelector(".o-terminal:not([data-parked])"), at = document.getElementById("terminal-sideways")
        t.scrollLeft = t.scrollWidth
        await new Promise(done => setTimeout(done, 200))
        return at.value === at.max && Number(at.max) > 0
      })
      want(slid, "the slider does not follow the screen")
      await el("#terminal-fit").click()
      await el("#terminal-width").waitFor({state: "detached"})

      // The way to the program breaks for a moment: it comes back by itself and takes keys.
      await act("terminal-cut")
      await el("#terminal-says[data-says=away]").waitFor()
      await el("#terminal-says:not([data-says=away])").waitFor()
      want(!(await tab.evaluate(() => document.querySelector(".o-terminal:not([data-parked]) textarea").disabled)), "the keys are dead after a break")
      want(await reads("2 files changed"), "the screen did not come back after a break")
      // It stays broken: the page says so and offers a try.
      await act("terminal-away")
      await el("#terminal-retry").waitFor({timeout: 20000})
      await tab.waitForTimeout(300)
      want(await tab.evaluate(() => { const s = document.querySelector("#terminal-says span"); return s.scrollWidth <= s.clientWidth + 1 }), "the word about the line is cut")
      await shot("away")
      await act("terminal-here")
      await el("#terminal-retry").click()
      await el("#terminal-says:not([data-says=away])").waitFor({timeout: 5000})

      await el("#workbench-full").click()
      await tab.waitForTimeout(600)
      want(await reads("2 files changed"), "full screen lost the screen")
      await shot("full")
      if (!phone) {
        await el("#workbench-rail-toggle").click()
        await tab.waitForTimeout(400)
        want(await el("#terminal-strip").isVisible(), "no tabs without the rail")
        await shot("full-tabs")
      }
      await el("#workbench-full").click()
      await tab.waitForTimeout(400)

      if (!phone) {
        const [own] = await Promise.all([context.waitForEvent("page"), el("#terminal-pop").click()])
        await own.locator("#terminal-window-bar").waitFor()
        await el("#terminal-out").waitFor()
        await own.waitForTimeout(800)
        want((await own.evaluate(() => document.querySelector(".xterm-rows")?.innerText || "")).includes("2 files changed"), "its own window has no screen")
        await own.screenshot({path: proof + "/terminals-window-" + at + ".png"})
        await act("terminal-password")
        await own.locator("#terminal-says[data-says=password]").waitFor()
        await act("terminal-native")
        await own.locator("#terminal-sideways").waitFor()
        await own.screenshot({path: proof + "/terminals-window-password-" + at + ".png"})
        await own.locator("#terminal-fit").click()
        await act("terminal-no-password")
        await shot("out")
        await el("#terminal-back").click()
        await el("#terminal-out").waitFor({state: "detached"})
        want(own.isClosed() || await own.waitForEvent("close").then(() => true), "its window stays open")
        want(await reads("2 files changed"), "the screen did not come back")
      }

      await act("terminal-fails")
      await el("#terminal-again").waitFor()
      await shot("ended")
      await el("#terminal-close").click()
      await act("terminals-none")
      await tab.reload()
      await el(".phx-connected #thread-top").waitFor()
      if (width < 1440) await el("#workbench-toggle").click()
      await el("#terminals-first").waitFor()
      await tab.waitForTimeout(500)
      await shot("none")

      // A machine without tmux says what to install (ontic.terminals.setup).
      await act("terminals-no-tmux")
      await el("#terminals-first").click()
      await el("#terminals-setup-command-copy").waitFor()
      await tab.waitForTimeout(300)
      await shot("setup")
      await el("#terminals-setup-again").click()
      await el("#terminals-setup [role=status]").waitFor()
      await shot("setup-again")
      const card = await tab.evaluate(() => {
        const box = id => document.querySelector(id).getBoundingClientRect(), body = box("#workbench-body"), c = box("#terminals-setup")
        return {inside: c.left >= body.left && c.right <= body.right, again: box("#terminals-setup-again").height, copy: box("#terminals-setup-command-copy").height}
      })
      want(card.inside, "the card leaves the panel")
      if (phone) want(card.again >= 44 && card.copy >= 44, "a button of the card is " + card.again + " and " + card.copy + " px high")

      // On a Mac with Homebrew one tap installs it and opens the terminal.
      await act("terminals-mac")
      await el("#terminals-setup-again").click()
      await el("#terminals-setup-install").waitFor()
      await shot("install")
      await el("#terminals-setup-install").click()
      await el("#terminals-setup-install[disabled]").waitFor()
      await tab.waitForTimeout(300)
      await shot("installing")
      await el("#terminals-setup-command-copy").waitFor()
      await shot("install-failed")
      await act("terminals-mac-good")
      await el("#terminals-setup-again").click()
      await el("#terminals-setup-install").click()
      await el("#terminals-setup-install[disabled]").waitFor()
      await act("terminals-tmux-there")
      await el(".o-terminal:not([data-parked])").waitFor()
      await shot("installed")
      await act("terminals-none")
    } catch (e) {
      misses.push(at + " " + e.message.split("\n")[0])
      await shot("miss").catch(() => {})
    } finally { await context.close() }
  }
  await act("terminals-off")
  if (misses.length) throw Error(misses.join(" | "))
}
