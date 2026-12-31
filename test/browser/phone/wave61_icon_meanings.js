// One meaning has one icon: no icon stands twice on a row under the pointer or in its menu, but for
// the times of Snooze, and a row says when it wakes (ontic.web.shell.req.icon_meanings).
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState()
  await act("seed-wakes")
  // The names of the icons in sight in an element, each with its size taken off. A long name holds
  // its marks a second time for its cut end, out of sight.
  const icons = where => where.evaluate(el => [...el.querySelectorAll("[class*=hero-]")]
    .filter(icon => !icon.closest(".o-name-end") && icon.checkVisibility({opacityProperty: true}) && icon.getBoundingClientRect().width > 1)
    .map(icon => [...icon.classList].find(name => name.startsWith("hero-")).replace(/-(micro|mini|solid)$/, "")))
  // The names of icons that have no picture, since the styles leave a name out that Tailwind did not find.
  const blank = where => where.evaluate(el => [...el.querySelectorAll("[class*=hero-]")]
    .map(icon => [icon, [...icon.classList].find(name => name.startsWith("hero-"))])
    .filter(([icon, name]) => name && getComputedStyle(icon).maskImage === "none").map(([, name]) => name))
  const twice = names => [...new Set(names.filter((name, n) => names.indexOf(name) !== n))]

  for (const colorScheme of ["dark", "light"]) for (const [width, phone] of [[320, false], [480, false], [390, true]]) {
    const at = (phone ? "phone-" : "") + width + "-" + colorScheme
    const tab = await page.context().browser().newPage({
      storageState, viewport: phone ? {width, height: 844} : {width: 1440, height: 1000}, colorScheme, hasTouch: phone, deviceScaleFactor: 2
    })
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push(at + " page error: " + e.message.slice(0, 200)))
    const shot = (what, options = {}) => tab.screenshot({path: proof + "/icons-" + what + "-" + at + ".png", ...options})
    try {
      await tab.addInitScript(width => localStorage.setItem("ontic:rail-width", width), width)
      await tab.goto(new URL(phone ? "/threads" : "/projects", page.url()).href)
      const row = name => tab.locator((phone ? "#main" : "#rail") + " .o-triage-row", {hasText: name}).first()
      await tab.locator(".phx-connected").first().waitFor()
      await row("Night round").waitFor()
      await tab.waitForTimeout(500)
      for (const [name, words] of [["Night round", /Wakes (at|tomorrow at) .+ · 1 timer, 1 pull request/], ["Lamp oil", /Wakes when the PR changes/]]) {
        const title = await row(name).locator("[data-guarded]").first().getAttribute("title")
        if (!words.test(title || "")) misses.push(at + " " + name + " says " + title)
      }
      const undrawn = await blank(tab.locator("body"))
      if (undrawn.length) misses.push(at + " draws nothing for " + [...new Set(undrawn)])
      await shot("rows", phone ? {} : {clip: {x: 0, y: 0, width: width + 80, height: 1000}})
      if (phone) await row("Night round").scrollIntoViewIfNeeded()
      else for (const name of ["Night round", "Lamp oil"]) {
        const key = name.split(" ")[0].toLowerCase()
        await row(name).hover()
        await tab.waitForTimeout(300)
        const box = await row(name).boundingBox()
        const seen = await icons(row(name))
        if (twice(seen).length) misses.push(at + " " + name + " draws twice " + twice(seen))
        if (!seen.includes("hero-alarm-clock") || !seen.includes("hero-bell-snooze")) misses.push(at + " " + name + " draws " + seen)
        await shot("hover-" + key, {clip: {x: 0, y: Math.max(0, box.y - 120), width: box.x + box.width + 20, height: 260}})
        await row(name).click({button: "right"})
        const menu = tab.locator("[role=menu]").filter({visible: true}).first()
        await menu.waitFor()
        const listed = (await icons(menu)).filter(name => !name.includes("chevron"))
        if (twice(listed).filter(name => name !== "hero-clock").length) misses.push(at + " the menu of " + name + " draws twice " + twice(listed))
        await shot("menu-" + key)
        await tab.keyboard.press("Escape")
      }
      await row("Night round").locator("a[data-thread-row]").first().click()
      await tab.waitForSelector("#composer-input")
      if (!phone) {
        const words = (await tab.locator("#thread-guard").innerText()).trim()
        if (!/^Wakes /.test(words)) misses.push(at + " the header says " + words)
      }
      await tab.waitForTimeout(400)
      await shot("header", phone ? {} : {clip: {x: 0, y: 0, width: 1440, height: 240}})
      await tab.goto(new URL("/", page.url()).href)
      await tab.locator(".phx-connected").first().waitFor()
      await tab.waitForTimeout(800)
      if (await tab.locator("#home-guard").count()) await tab.locator("#home-guard").scrollIntoViewIfNeeded()
      await shot("home")
    } catch (error) { misses.push(at + ": " + error.message.slice(0, 400)) }
    await tab.close()
  }
  if (misses.length) throw Error(misses.join(" | "))
}
