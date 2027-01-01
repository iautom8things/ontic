// The menu of a linked machine's thread offers what a thread here offers
// (ontic.web.shell.req.linked_rows).
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState()
  await act("seed-linked-menu")
  for (const colorScheme of ["light", "dark"]) for (const [width, height] of [[1440, 900], [390, 844]]) {
    const phone = width === 390, at = width + "-" + colorScheme
    const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
    const tab = await page.context().browser().newPage({storageState, viewport: {width, height}, colorScheme, hasTouch: phone, reducedMotion: "reduce"})
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push("page error: " + e.message.slice(0, 200)))
    const shot = async name => {
      await tab.waitForTimeout(400)
      await tab.screenshot({path: proof + "/linked-menu-" + name + "-" + at + ".png"})
    }
    // The button that hides the sidebar lies under a menu that reaches over it.
    const over = async (what, must) => {
      const top = await tab.evaluate(() => {
        const b = document.getElementById("sidebar-toggle").getBoundingClientRect()
        const m = document.querySelector("#rail-ctx-copy-id").closest("[role=menu]").getBoundingClientRect()
        const [x, y] = [b.x + b.width / 2, b.y + b.height / 2]
        if (x < m.left || x > m.right || y < m.top || y > m.bottom) return "beside"
        return document.elementFromPoint(x, y)?.closest("[role=menu]") ? "menu" : "button"
      })
      want(top === "menu" || (top === "beside" && !must), what + ": the sidebar's button is " + top)
    }
    const inside = async what => {
      const box = await tab.locator("#rail-ctx-copy-id, #rail-ctx-back").first()
        .evaluate(el => { const {x, y, width, height} = el.closest("[role=menu]").getBoundingClientRect(); return {x, y, width, height} })
      want(box && box.x >= 0 && box.y >= 0 && box.x + box.width <= width && box.y + box.height <= height, what + " leaves the screen")
    }
    try {
      await tab.goto(new URL(phone ? "/threads" : "/projects", page.url()).href)
      await tab.locator(".phx-connected").first().waitFor()
      const open = async slug => {
        const row = tab.locator("#peer-thread-sparebox--" + slug)
        // Other checks leave newer threads, so it can stand behind Older or Show more.
        for (let n = 0; n < 12 && !await row.count(); n++) {
          const shut = tab.locator("[id$=-older-toggle][aria-expanded=false]:visible, #threads-page-more:visible, :is(#threads-more, #rail-more)[aria-expanded=false]:visible")
          if (await shut.count()) await shut.first().click()
          await tab.waitForTimeout(700)
        }
        await row.scrollIntoViewIfNeeded()
        if (phone) await tab.locator("#peer-thread-sparebox--" + slug + "-menu").click()
        else await row.click({button: "right"})
        await tab.locator("#rail-ctx-copy-id").waitFor()
      }
      await open("quay-rota")
      for (const id of ["suggest-name", "move", "group", "new", "handoff"])
        want(await tab.locator("#rail-ctx-" + id).isVisible(), "no " + id)
      await inside("the menu")
      if (!phone) await over("the menu", true)
      await shot("1-menu")
      await tab.locator("#rail-ctx-move").click()
      await tab.locator("#rail-ctx-project-p-larch[aria-checked=true]").waitFor()
      want(!await tab.locator("#rail-ctx-projects-wait").count(), "it still asks")
      await inside("the projects")
      await shot("2-projects")
      await tab.keyboard.press("Escape")
      await tab.locator("#rail-ctx-menu").waitFor({state: "detached"})
      await open("harbor-desk")
      want((await tab.locator("#rail-ctx-edit-agent").getAttribute("href")) === "/instances/sparebox/chat/harbor-desk?edit=agent", "no Edit agent")
      await tab.keyboard.press("Escape")
      await tab.locator("#rail-ctx-menu").waitFor({state: "detached"})
      if (!phone) {
        // The longest menu of a thread of this machine.
        const here = tab.locator("[id^=thread-row-]", {hasText: "Review the schedule"}).first()
        await here.scrollIntoViewIfNeeded()
        await here.click({button: "right"})
        await tab.locator("#rail-ctx-copy-id").waitFor()
        await over("a thread's menu here", false)
        await shot("4-here")
        await tab.keyboard.press("Escape")
        await tab.locator("#rail-ctx-menu").waitFor({state: "detached"})
      }
      if (at === "1440-light") {
        await open("quay-rota")
        await tab.locator("#rail-ctx-suggest-name").click()
        await tab.locator("#toast-info", {hasText: "Named it"}).waitFor()
        await shot("3-named")
      }
    } catch (error) {
      misses.push(at + " " + error.message.split("\n").slice(0, 3).join(" "))
      await shot("miss").catch(() => {})
    }
    await tab.close()
  }
  if (misses.length) throw new Error(misses.join("; "))
}
