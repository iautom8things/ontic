// playwright-cli run-code on a signed-in lane /workers?instance=<local>.
// Seed three chats including Triage PM and the Operator, and six Triage workers
// (four running, one waiting, one stuck), plus a peer with a working Triage PM.
// Worker counts read the six seeded bw- refs, since wave11 starts an adhoc
// worker on Triage first. Screenshots go to the working directory.
async page => {
  const {origin, instance} = await page.evaluate(() => ({
    origin: location.origin, instance: new URLSearchParams(location.search).get("instance")
  }))
  const check = (ok, message) => { if (!ok) throw Error(message) }
  const seeded = n => Array.from({length: n}, (_, i) => "bw-" + (i + 1) + "a1")
  check(instance, "Supply the local machine in ?instance=")
  const storageState = await page.context().storageState()
  const draft = "A private unsent note"
  const results = []
  for (const width of [390, 1440]) {
    const phone = width === 390
    const tab = await page.context().browser().newPage({
      storageState, viewport: {width, height: phone ? 844 : 900},
      hasTouch: phone, reducedMotion: "reduce"
    })
    const sent = []
    tab.on("websocket", socket => socket.on("framesent", ({payload}) => {
      if (String(payload).includes(draft)) sent.push("socket")
    }))
    tab.on("request", req => {
      if (req.postData()?.includes(draft)) sent.push("request")
    })
    tab.setDefaultTimeout(12000)
    const find = selector => tab.locator(selector)
    const visible = selector => find(selector).waitFor()
    const press = selector => phone ? find(selector).tap() : find(selector).click()
    const until = (fn, arg, message) => tab.waitForFunction(fn, arg).catch(() => check(false, message))
    const goto = async path => {
      await tab.goto(origin + path)
      await visible(".phx-connected")
    }
    // A quiet chat may stand in the folded Older line, or behind Show more once other checks
    // have added chats of their own.
    const unfold = async row => {
      for (let i = 0; i < 12 && !await find(row).count(); i++) {
        const shut = find("[id$=-older-toggle][aria-expanded=false]:visible, #threads-page-more:visible, :is(#threads-more, #rail-more)[aria-expanded=false]:visible")
        if (await shut.count()) await shut.first().click()
        await tab.waitForTimeout(700)
      }
    }
    const shot = async name => {
      check(await tab.evaluate(() => [document.documentElement, document.querySelector("#main")]
        .every(el => el.scrollWidth <= el.clientWidth)), name + " overflow")
      for (const colorScheme of ["light", "dark"]) {
        await tab.emulateMedia({colorScheme})
        await tab.screenshot({path: "wave6-" + name + "-" + width + "-" + colorScheme + ".png"})
      }
    }
    const mark = async row => {
      await unfold(row)
      await visible(row + " [data-draft]")
      check(await find(row + " [data-draft]").innerText() === "Draft", "Draft not painted")
    }
    try {
      await goto("/chat/triage-pm")
      await find("#composer-input").fill(draft)
      await tab.waitForFunction(() => JSON.parse(localStorage.getItem("ontic:draft:triage-pm"))?.text === "A private unsent note")
      const a = "#thread-row-triage-pm"
      const peer = 'a[id^="peer-thread-"][id$="--triage-pm"]'
      if (phone) await goto("/threads")
      await visible(peer)
      check(!await find(peer + " [data-draft]").count(), "Local draft marked the peer")
      await find(peer).evaluate((row, text) => {
        const key = row.id.slice("peer-thread-".length)
        localStorage.setItem("ontic:draft:peer:" + key, JSON.stringify({text}))
      }, draft + " on the peer")
      await tab.reload()
      await visible(".phx-connected")
      await mark(peer)
      await unfold(a)
      if (phone) {
        const worker = "#threads-list a[id^=thread-row-bw-]"
        for (const id of ["chief-of-staff", "triage-pm", "operator"]) {
          await unfold("#threads-list #thread-row-" + id)
          check(await find("#threads-list #thread-row-" + id).count() === 1, "Expected one row for " + id)
        }
        // The working ones stand folded under the agent that runs them, unless an earlier check unfolded it.
        const fold = "#threads-list #tree-fold-thread-row-triage-pm"
        await visible(fold)
        if (await find(fold).getAttribute("aria-expanded") === "false") await press(fold)
        for (let n = 1; n <= 6; n++) await unfold("#threads-list a[id^=thread-row-bw-" + n + "a1]")
        for (const presence of ["waiting", "stuck"]) await visible("#threads-needs-you a[id^=thread-row-bw-][data-presence=" + presence + "]")
        const workers = await find(worker).evaluateAll(rows => rows.map(row => row.id))
        check(workers.length === 6, "Missing workers: " + workers)
        check(await find("#threads-list a[id^=thread-row-bw-][data-presence=working]").count() === 4, "Missing running workers")
        await mark(a)
        await shot("threads")
        await mark(peer)
        await unfold("#thread-row-operator")
        await press("#thread-row-operator")
      } else {
        await visible(a + "[aria-current=page]")
        await unfold("#thread-row-operator")
        await press("#thread-row-operator")
        await visible("#thread-row-operator[aria-current=page]")
        await mark(a)
        await mark(peer)
        await shot("rail")
        await press(peer)
        await visible(peer + "[aria-current=page]")
        check(!await find(peer + " [data-draft]").count(), "Active peer shows a draft")
        await mark(a)
        await press(a)
        await visible(a + "[aria-current=page]")
        check(!await find(a + " [data-draft]").count(), "Active thread shows a draft")
      }
      await visible("#composer-input")
      if (phone) {
        await press("#thread-more-toggle")
        await press("#thread-more-search")
      }
      else await tab.keyboard.press("ControlOrMeta+k")
      await find("#palette-query").fill("Triage PM")
      const repeated = '[data-label="Triage PM"] [data-palette-context]'
      await find(repeated).nth(1).waitFor({state: "attached"})
      await visible("#palette-results [aria-selected=true]")
      if (phone) {
        const kinds = await find(repeated + ":visible").allTextContents()
        check(["Thread", "Agent"].every(kind => kinds.some(text => text.trim() === kind)), "Missing kinds")
        check(!await find("[data-palette-key]:visible").count(), "Touch Return hint")
      } else await visible("[data-palette-key]:visible")
      await shot("search")
      await goto("/workers?project=triage&instance=" + encodeURIComponent(instance))
      const running = "#workers-stats-running"
      // Wait until the listed seeded workers are exactly refs, and every card is in state when given.
      const shows = (refs, state, message) => until(([refs, state]) => {
        const cards = [...document.querySelectorAll("#workers-stuck > section, #workers > section")]
        const ids = cards.map(el => el.id.slice("worker-".length)).filter(ref => /^bw-\d+a1$/.test(ref))
        return ids.sort().join() === refs.join() && (!state || cards.every(el => el.dataset.state === state))
      }, [refs, state], message)
      // A pressed filter lights on the tap, before its patch and the list land.
      const filtered = async () => {
        await visible(running + "[aria-pressed=true]")
        await until(() => new URLSearchParams(location.search).has("status"), null, "Filter URL lost status")
        check(await tab.evaluate(instance => {
          const p = new URLSearchParams(location.search)
          return p.get("project") === "triage" && p.get("instance") === instance && p.get("status") === "running"
        }, instance), "Filter URL lost scope")
        await shows(seeded(4), "running", "Incorrect subset")
      }
      await visible(running)
      const heights = await find("#workers-stats button").evaluateAll(nodes => nodes.map(el => el.getBoundingClientRect().height))
      check(heights.every(h => h >= (phone ? 44 : 32)), "Small filter " + heights)
      await press(running)
      await filtered()
      await shot("workers")
      await press(running)
      await visible(running + "[aria-pressed=false]")
      await until(() => !location.search.includes("status="), null, "Second tap failed")
      await shows(seeded(6), null, "Second tap failed")
      await tab.goBack()
      await filtered()
      await tab.reload()
      await filtered()
      await press("#workers-stats-stuck")
      await visible("#workers-stats-stuck[aria-pressed=true]")
      await shows(["bw-6a1"], null, "Stuck filter")
      check(await find("#workers-stuck > section, #workers > section").count() ===
        parseInt(await find("#workers-stats-stuck").getAttribute("aria-label")), "Stuck filter")
      check(!sent.length, "Unsent text left the browser")
      results.push({width, heights})
    } finally {
      await tab.close()
    }
  }
  return results
}
