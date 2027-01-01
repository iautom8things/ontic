// Ontic writes to the browser's storage seldom, and the place in a thread is never lost.
async page => {
  const base = page.url(), linked = "/instances/sparebox/chat/import-log-1440", misses = []
  const context = await page.context().browser().newContext({
    viewport: {width: 1440, height: 900}, storageState: await page.context().storageState()
  })
  // Each write to localStorage, kept in the tab itself, so those on the way out count too.
  await context.addInitScript(() => {
    const set = Storage.prototype.setItem
    Storage.prototype.setItem = function (key, value) {
      if (this === localStorage) set.call(sessionStorage, "probe:writes", (sessionStorage.getItem("probe:writes") || "") + key + "\n")
      return set.call(this, key, value)
    }
  })
  const wait = ms => new Promise(resolve => setTimeout(resolve, ms))
  const step = async (name, run) => {
    try {
      await run((ok, data) => { if (!ok) throw Error(JSON.stringify(data)) })
    } catch (error) { misses.push(name + ": " + error.message.slice(0, 300)) }
  }
  const open = async (tab, path = linked) => {
    await tab.goto(new URL(path, base).href)
    await ready(tab)
  }
  const ready = async tab => {
    await tab.waitForSelector(".phx-connected #entries[data-thread-ready=true] > *", {state: "attached"})
    await wait(1500)
    await tab.mouse.move(720, 420)
  }
  const writes = (tab, prefix) => tab.evaluate(prefix =>
    (sessionStorage.getItem("probe:writes") || "").split("\n").filter(key => key.startsWith(prefix)).length, prefix)
  const add = tab => tab.evaluate(() => {
    const row = document.createElement("div")
    row.id = "entry-live-" + Math.random()
    row.innerHTML = '<article data-entry="agent"><p class="py-3">Batch 41 matches the schedule.</p></article>'
    document.querySelector("#entries").append(row)
  })
  // The first row under the header, and where it stands.
  const spot = tab => tab.evaluate(() => {
    const edge = document.querySelector("#thread-top").getBoundingClientRect().bottom
    const row = [...document.querySelectorAll("#entries > *")].find(el => el.id && el.getBoundingClientRect().top >= edge)
    return {id: row.id, top: Math.round(row.getBoundingClientRect().top)}
  })
  const same = (now, before) => now.id === before.id && Math.abs(now.top - before.top) <= 2
  // They read in the middle, so a place at the end can't pass for it.
  const read = async (tab, dy) => {
    await tab.mouse.wheel(0, dy)
    await wait(300)
    return spot(tab)
  }
  try {
    const tab = await context.newPage()
    tab.on("pageerror", error => misses.push("page error: " + error.message.slice(0, 200)))
    await open(tab)
    const counts = {}
    await step("a walk writes seldom", async check => {
      const count = async (name, prefix, run) => {
        const before = await writes(tab, prefix)
        await run()
        counts[name] = await writes(tab, prefix) - before
      }
      await count("reading", "ontic:scroll:", async () => {
        for (let pause = 0; pause < 5; pause++) {
          for (let n = 0; n < 10; n++) { await tab.mouse.wheel(0, -40); await wait(250) }
          await wait(1500)
        }
      })
      await tab.locator("#return-live").click()
      await wait(2500)
      await count("following", "ontic:scroll:", async () => {
        for (let n = 0; n < 20; n++) { await add(tab); await wait(300) }
        await wait(1500)
      })
      await count("typing", "ontic:check:", async () => {
        for (let n = 0; n < 20; n++) { await tab.locator("#composer-input").fill("Pier " + n); await wait(700) }
        await tab.locator("#composer-input").fill("")
        await wait(3000)
      })
      console.log("wave27 writes " + JSON.stringify(counts))
      check(counts.reading <= 6 && counts.following <= 1 && counts.typing <= 1, counts)
    })

    // The rows this check added are gone after a reload, so it starts from a clean page.
    await open(tab, "/chat/triage-pm")
    await open(tab)
    await step("a reload lands at the same place", async check => {
      await read(tab, -900)
      await wait(1500)
      const before = await spot(tab)
      await tab.reload()
      await ready(tab)
      check(same(await spot(tab), before), {before, now: await spot(tab)})
    })
    await step("so does a reload while they scroll", async check => {
      const before = await read(tab, -260)
      await tab.reload()
      await ready(tab)
      check(same(await spot(tab), before), {before, now: await spot(tab)})
    })
    await step("so does a click away while they scroll", async check => {
      const before = await read(tab, -220)
      await tab.evaluate(() => document.querySelector('a[href="/"]').click())
      await tab.waitForURL(new URL("/", base).href)
      await wait(500)
      await open(tab)
      check(same(await spot(tab), before), {before, now: await spot(tab)})
    })
    await step("a thread of this machine keeps its place too", async check => {
      await open(tab, "/chat/import-log-1440")
      const before = await read(tab, -300)
      await tab.reload()
      await ready(tab)
      check(same(await spot(tab), before), {before, now: await spot(tab)})
    })
    await step("and a closed window", async check => {
      const window_ = await context.newPage()
      await open(window_)
      const before = await read(window_, -240)
      const closed = window_.waitForEvent("close")
      await window_.close({runBeforeUnload: true})
      await closed
      await open(tab)
      check(same(await spot(tab), before), {before, now: await spot(tab)})
    })
    await step("a tab nobody looks at leaves the other one's place alone", async check => {
      const other = await context.newPage()
      await open(other)
      await other.evaluate(() => {
        Object.defineProperty(document, "hidden", {configurable: true, get: () => true})
        document.dispatchEvent(new Event("visibilitychange"))
      })
      await read(tab, 300)
      await wait(1500)
      const before = await spot(tab)
      for (let n = 0; n < 3; n++) { await add(other); await wait(500) }
      await wait(1500)
      await other.close({runBeforeUnload: true})
      await wait(500)
      await open(tab)
      check(same(await spot(tab), before), {before, now: await spot(tab)})
    })
    // The page kept here has the newest 50 rows, and its machine sends those above them. Each visit
    // finds 30 new messages, so the place soon lies further up than that.
    await step("a reload finds the place while messages come in", async check => {
      await tab.locator("#return-live").click()
      await wait(1500)
      for (let n = 0; n < 4; n++) {
        await read(tab, n ? -40 : -900)
        await wait(1500)
        const before = await spot(tab)
        await tab.reload()
        await ready(tab)
        check(same(await spot(tab), before), {n, before, now: await spot(tab)})
      }
    })
  } finally { await context.close() }
  if (misses.length) throw Error(misses.join(" | "))
}
