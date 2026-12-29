// The one Update button stands bottom right on every page and on nothing they tap: not the
// composer, a card over it, the Inspector, a toast or the tab bar. Nothing moves when it comes,
// and the end of every page scrolls clear of it.
async (page, {act}) => {
  await act("update-on")
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = []
  const paths = ["/", "/threads", "/projects", "/projects/triage", "/workers", "/prs", "/artifacts", "/schedules",
    "/tickets", "/agents", "/evals", "/memory", "/sessions", "/domains", "/settings", "/instances", "/usage", "/look", "/updates"]
  for (const [width, height, scheme] of [[1440, 900, "dark"], [1694, 1022, "dark"], [1440, 900, "light"], [390, 844, "dark"], [390, 844, "light"]]) {
    const name = width + "-" + scheme
    const tab = await page.context().browser().newPage({
      viewport: {width, height}, storageState: await page.context().storageState(), colorScheme: scheme
    })
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", error => misses.push(name + " page error: " + error.message.slice(0, 200)))
    const show = async what => { await act("update-" + what); await tab.waitForTimeout(500) }
    const shot = what => tab.screenshot({path: proof + "/wave21-" + what + "-" + name + ".png"})
    const open = async path => {
      await tab.goto(new URL(path, page.url()).href)
      await tab.waitForSelector(".phx-connected #shell-update", {state: "attached"})
      await tab.waitForTimeout(1000)
    }
    // What of `sel` the button lies on.
    const under = sel => tab.evaluate(sel => {
      const b = document.getElementById("update-button")?.getBoundingClientRect()
      if (!b) return ["no button"]
      const hits = [...document.querySelectorAll(sel)].filter(e => {
        const r = e.getBoundingClientRect()
        return !e.closest("#shell-update, [inert]") && e.checkVisibility() && r.width && r.height &&
          r.left < b.right && r.right > b.left && r.top < b.bottom && r.bottom > b.top
      }).map(e => e.id || e.tagName + " " + e.textContent.trim().slice(0, 30))
      return b.left < 0 || b.right > innerWidth || b.bottom > innerHeight ? [...hits, "the screen's edge"] : hits
    }, sel)
    const clear = async (what, sel) => {
      const hits = await under(sel)
      if (hits.length) { misses.push(name + " " + what + " lies on " + hits.join(", ")); await shot("on-" + what.replace(/\W+/g, "-")) }
    }
    const places = () => tab.evaluate(() => JSON.stringify([...document.querySelectorAll("#main, #page-head, #composer, #dock-band, #entries > *:last-child, #tabbar, #rail-frame")]
      .map(e => { const r = e.getBoundingClientRect(); return [e.id, Math.round(r.x), Math.round(r.y), Math.round(r.width)] }).concat([["scroll", document.querySelector("#main").scrollTop]])))
    const still = async what => {
      await show("hide")
      const was = await places()
      await show("show")
      const now = await places()
      if (was !== now) misses.push(name + " " + what + " moved: " + was + " then " + now)
    }
    const fixed = "#composer, #dock-band button, #thread-inspector, #tabbar, #toasts > *, #thread-return"
    try {
      for (const path of paths) {
        await open(path)
        await still(path)
        await clear(path, fixed)
        await tab.evaluate(() => document.querySelector("#main").scrollTo(0, 1e6))
        await tab.waitForTimeout(250)
        await clear("the end of " + path, "#main button, #main a, #main input, #main summary, #main select, #main textarea")
      }
      await open("/chat/triage-pm")
      await tab.waitForSelector("#loading-history", {state: "detached"})
      await tab.waitForTimeout(800)
      await still("a thread")
      await clear("a thread", fixed)
      await shot("thread")
      await tab.evaluate(() => document.querySelector("#main").scrollTo(0, 1e6))
      await tab.waitForTimeout(400)
      await clear("the end of a thread", "#entries button, #entries a, #entries summary")
      await tab.mouse.move(width / 2 + 100, height / 2)
      for (let i = 0; i < 12; i++) {
        await tab.mouse.wheel(0, -400)
        await tab.waitForTimeout(60)
      }
      await tab.locator("#thread-return:not([inert])").waitFor()
      await clear("a thread scrolled up", fixed)
      await shot("thread-up")
      await tab.click("#return-live")
      if (width > 800) {
        await tab.click("#inspector-toggle")
        await tab.waitForTimeout(1000)
        await clear("the Inspector", fixed)
        await shot("inspector")
      }
      await open("/")
      await shot("offer")
      await tab.click("#update-more")
      await tab.locator("#update-approves").waitFor()
      await tab.waitForTimeout(400)
      await shot("open")
      await tab.keyboard.press("Escape")
    } catch (error) {
      misses.push(name + ": " + error.message.slice(0, 300))
      await shot("failed")
    }
    await tab.close()
  }

  // One tap on a phone, and a desk that follows it on another page: this machine goes last,
  // fails, and takes the build on Retry.
  const tabs = []
  for (const [width, height, path] of [[1694, 1022, "/chat/triage-pm"], [1440, 900, "/"], [390, 844, "/"]]) {
    const tab = await page.context().browser().newPage({
      viewport: {width, height}, storageState: await page.context().storageState(), colorScheme: "dark"
    })
    tab.setDefaultTimeout(10000)
    await tab.goto(new URL(path, page.url()).href)
    await tab.locator("#update-all").waitFor()
    tabs.push([width, tab])
  }
  const all = async (what, words) => {
    for (const [width, tab] of tabs) {
      await tab.locator("#update-says", {hasText: words}).waitFor().catch(() => misses.push(width + " never says " + words))
      await tab.waitForTimeout(400)
      await tab.screenshot({path: proof + "/wave21-" + what + "-" + width + ".png"})
    }
  }
  const phone = tabs.at(-1)[1]
  await phone.click("#update-all")
  await all("going-first", "Updating 1 of 3")
  await act("update-there")
  await all("going-next", "Updating 2 of 3")
  await act("update-fails")
  await all("stopped", "homebox failed, attic offline")
  await tabs[0][1].click("#update-more")
  await tabs[0][1].waitForTimeout(500)
  await tabs[0][1].screenshot({path: proof + "/wave21-stopped-open-1694.png"})
  await tabs[0][1].keyboard.press("Escape")
  await phone.click("#update-retry")
  await act("update-goes")
  await all("retried", "Updating 2 of 3")
  await act("update-done")
  await all("done", "All on 0.2.51")
  for (const [, tab] of tabs) await tab.close()
  if (misses.length) throw Error(misses.join(" | "))
}
