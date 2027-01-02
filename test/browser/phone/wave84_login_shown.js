// A worker has no switches in its message field, so its header names the login, and the workbench's
// About names it for a helper too (ontic.web.threads.req.thread_info).
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState()
  await act("seed-logins-shown")
  const helper = "01a2c000-0000-7000-8000-000000000084"
  const pages = {helper: "/chat/" + helper, worker: "/chat/harbor-84a", linked: "/instances/sparebox/chat/" + helper}

  for (const colorScheme of ["dark", "light"]) for (const [width, height] of [[1966, 1110], [1440, 900], [1024, 768]]) {
    const tab = await page.context().browser().newPage({storageState, viewport: {width, height}, colorScheme, reducedMotion: "reduce"})
    tab.setDefaultTimeout(10000)
    const el = selector => tab.locator(selector)
    for (const [name, path] of Object.entries(pages)) for (const paired of width < 1440 ? [false] : [false, true]) {
      const at = [name, paired ? "paired" : "alone", width, colorScheme].join("-")
      const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
      // The words of the tag stand whole inside every box that could clip them.
      const shown = (tag, box) => el(tag).evaluate((tag, box) => {
        const words = tag.lastElementChild, at = words.getBoundingClientRect(), sheet = tag.closest(box).getBoundingClientRect()
        return {text: words.textContent, width: at.width, cut: words.scrollWidth - words.clientWidth, right: at.right, edge: sheet.right, top: at.top, bottom: at.bottom, from: sheet.top, to: sheet.bottom}
      }, box)
      const whole = (got, what) => want(got.text === "work" && got.width > 8 && got.cut <= 0 && got.right <= got.edge && got.top >= got.from - 2 && got.bottom <= got.to + 2, what + " hides the login: " + JSON.stringify(got))
      try {
        await tab.goto(new URL(path + "?workbench=all", page.url()).href)
        await el("#thread-workbench[data-state=open] #workbench-about [data-profile]").waitFor()
        if (await tab.evaluate(() => "pair" in document.documentElement.dataset) !== paired) await el("#workbench-cards").click()
        await tab.waitForTimeout(700)
        want(await tab.evaluate(() => "pair" in document.documentElement.dataset) === paired, "has the wrong number of cards")
        await el("#workbench-about").scrollIntoViewIfNeeded()
        // A helper's model picker names it instead.
        if (name === "worker") whole(await shown("#thread-runs [data-profile]", "#thread-runs"), "the header")
        else want(!await el("#thread-runs").count(), "the header names the login beside the picker")
        whole(await shown("#workbench-about [data-profile]", "#thread-workbench"), "About")
        const head = await el(name === "worker" ? "#thread-runs" : "#thread-title-line").evaluate(el => ({right: el.getBoundingClientRect().right, edge: el.closest("#thread-header").getBoundingClientRect().right}))
        want(head.right <= head.edge + 1, "the tags pass the header: " + JSON.stringify(head))
        const wide = await el("#workbench-about").evaluate(part => {
          const edge = part.closest("#thread-workbench").getBoundingClientRect().right
          return [...part.querySelectorAll("dl, dl > div, dd, [data-profile]")].filter(el => el.getBoundingClientRect().right > edge).length
        })
        want(!wide, "About passes the card's edge")
      } catch (error) {
        misses.push(at + " " + error.message.split("\n").slice(0, 3).join(" "))
      }
      await tab.screenshot({path: proof + "/login-" + at + ".png"})
    }
    await tab.close()
  }
  if (misses.length) throw new Error(misses.join("; "))
}
