// A tap that needs Ontic while the page has no connection says that it did not count, and nothing
// goes out, then or later (ontic.web.shell.req.lost_tap). Links, fields and folding go on.
async (page) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = []
  const denies = "#object-peer-sparebox--hold-h-8-deny"
  const words = "Not connected yet. Nothing was sent."
  // What Ontic says waits until `free`, so the page has no connection that long.
  const slow = async (width, height, path, scheme) => {
    const tab = await page.context().browser().newPage({
      viewport: {width, height}, storageState: await page.context().storageState(), colorScheme: scheme
    })
    tab.setDefaultTimeout(8000)
    tab.sent = []
    tab.free = false
    await tab.routeWebSocket(/\/live\/websocket/, ws => {
      const server = ws.connectToServer()
      ws.onMessage(message => {
        const event = typeof message === "string" && message.match(/"type":"click","event":"([^"]+)"|"event":"(send)"/)
        if (event) tab.sent.push(event[1] || event[2])
        server.send(message)
      })
      const waiting = []
      const pass = () => { while (waiting.length && tab.free) ws.send(waiting.shift()) }
      server.onMessage(message => { waiting.push(message); pass() })
      const timer = setInterval(pass, 50)
      tab.on("close", () => clearInterval(timer))
    })
    await tab.goto(new URL(path, page.url()).href)
    return tab
  }
  const connected = tab => tab.waitForSelector("[data-phx-main].phx-connected", {state: "attached"})
  const note = tab => tab.evaluate(() => {
    const el = document.getElementById("lost-tap"), r = el?.getBoundingClientRect()
    return el && {words: el.textContent, in: r.width > 0 && r.left >= 0 && r.top >= 0 && r.right <= innerWidth && r.bottom <= innerHeight}
  })
  const said = async (tab, name) => {
    const now = await note(tab)
    if (now?.words !== words || !now.in) misses.push(name + " says " + JSON.stringify(now))
    await tab.evaluate(() => document.getElementById("lost-tap")?.remove())
  }
  const silent = async (tab, name) => { if (await note(tab)) misses.push(name + " says that it did not count") }
  const nothing = (tab, name) => { if (tab.sent.length) misses.push(name + " sent " + tab.sent.join(", ")) }

  for (const [width, height] of [[1512, 945], [390, 844]]) for (const scheme of ["light", "dark"]) {
    const name = width + "-" + scheme
    let tab
    const shot = what => tab.screenshot({path: proof + "/wave24-" + what + "-" + name + ".png"})
    try {
      // Home draws what waits once it is connected, so its buttons lose a tap only later: in the
      // first 2 seconds after the connection broke, when nothing on the page is dim yet.
      tab = await slow(width, height, "/", scheme)
      tab.free = true
      await connected(tab)
      const deny = tab.locator(denies)
      await deny.waitFor()
      await deny.evaluate(el => el.scrollIntoView({block: "center", behavior: "instant"}))
      await tab.waitForTimeout(500)
      await deny.evaluate(el => { liveSocket.disconnect(); el.click() })
      await shot("deny")
      await said(tab, name + " Deny in the first 2 seconds")
      await tab.evaluate(() => liveSocket.connect())
      await tab.waitForTimeout(500)
      await connected(tab)
      await tab.waitForTimeout(1000)
      nothing(tab, name + " Deny, once it is back,")
      await tab.close()

      tab = await slow(width, height, "/chat/triage-pm", scheme)
      const from = tab.url()
      const run = tab.locator("#main button[phx-click]:not([phx-click^='[']):visible, #main [role=switch][phx-click]:visible").first()
      // On the phone these stand in More, which opens once the page is connected.
      if (width > 800) {
        await run.click()
        await shot("early")
        await said(tab, name + " a button before the connection")
      }
      const text = "Is the harbor open?"
      await tab.fill("#composer-input", text)
      await tab.locator("#composer-send").click()
      await tab.waitForTimeout(500)
      await shot("send")
      if (tab.url() !== from) misses.push(name + " Send left for " + tab.url())
      else await said(tab, name + " Send before the connection")
      const fold = await tab.evaluate(() => {
        const box = document.createElement("details")
        box.innerHTML = "<summary>Fold</summary>"
        document.querySelector("#main").append(box)
        box.firstChild.click()
        return box.open
      })
      if (!fold) misses.push(name + " a fold did not open")
      await silent(tab, name + " a fold")
      tab.free = true
      await connected(tab)
      await tab.waitForTimeout(1000)
      nothing(tab, name + " a page that connects")
      const kept = await tab.inputValue("#composer-input")
      if (kept !== text) misses.push(name + " the field holds " + JSON.stringify(kept) + " once connected")

      // The draft that waited here stays too, and more is typed under it.
      tab.free = false
      await tab.reload()
      await tab.fill("#composer-input", "And until when?")
      tab.free = true
      await connected(tab)
      await tab.waitForTimeout(500)
      const both = await tab.inputValue("#composer-input")
      if (both !== text + "\nAnd until when?") misses.push(name + " the field holds " + JSON.stringify(both) + " with a draft")

      // A message was sent and the page loaded again before Ontic confirmed it. Then they type.
      const mine = await tab.evaluate(() => {
        const body = [...document.querySelectorAll("#entries > :not([data-provisional]) > [data-entry=you] p[data-bubble]")].pop()
        return {id: body.closest("#entries > *").id.replace(/^entry-you-(s-)?/, ""), text: body.textContent.trim()}
      })
      const lost = {id: "wave24-lost", text: "Close the north gate.", prior: []}
      for (const [what, sent, arrived] of [
        ["that arrived", {...mine, prior: []}, true],
        ["that arrived under another id", {id: "wave24-other", text: mine.text, prior: []}, true],
        ["that did not arrive", lost, false]
      ]) {
        tab.free = false
        tab.sent = []
        await tab.evaluate(sent => {
          sessionStorage.removeItem("ontic:draft:triage-pm:restore")
          localStorage.setItem("ontic:draft:triage-pm", JSON.stringify({...sent, submitted: true}))
        }, sent)
        await tab.reload()
        await tab.fill("#composer-input", "And the south gate?")
        tab.free = true
        await connected(tab)
        await tab.waitForSelector("#loading-history", {state: "detached"})
        await tab.waitForTimeout(700)
        const now = await tab.evaluate(() => ({
          field: document.getElementById("composer-input").value,
          offered: document.getElementById("composer-recovery").checkVisibility(),
          kept: JSON.parse(sessionStorage.getItem("ontic:draft:triage-pm:restore") || "[]").map(item => item.text)
        }))
        const want = {field: "And the south gate?", offered: !arrived, kept: arrived ? [] : [sent.text]}
        if (JSON.stringify(now) !== JSON.stringify(want)) misses.push(name + " a message " + what + ": " + JSON.stringify(now))
        nothing(tab, name + " a message " + what)
      }
      await shot("not-sent")
      await tab.click("#composer-restore")
      const back = await tab.inputValue("#composer-input")
      if (!back.includes(lost.text) || !back.includes("And the south gate?")) misses.push(name + " Restore left " + JSON.stringify(back))
      await tab.fill("#composer-input", "")
      await tab.close()

      tab = await slow(width, height, "/chat/triage-pm", scheme)
      const to = await tab.evaluate(() => {
        const link = [...document.querySelectorAll("a[data-phx-link][href^='/']")]
          .find(a => a.checkVisibility() && a.pathname !== location.pathname)
        link?.click()
        return link?.pathname
      })
      await tab.waitForURL(url => url.pathname === to)
      await tab.close()
    } catch (error) {
      misses.push(name + ": " + error.message.slice(0, 300))
      await shot("failed")
      await tab.close()
    }
  }

  // A page that was hidden asks first whether its connection still answers.
  const tab = await slow(390, 844, "/", "light")
  tab.free = true
  await connected(tab)
  await tab.locator(denies).waitFor()
  const visible = on => tab.evaluate(on => {
    Object.defineProperty(document, "hidden", {configurable: true, value: !on})
    document.dispatchEvent(new Event("visibilitychange"))
  }, on)
  await visible(false)
  await tab.waitForTimeout(5100)
  tab.free = false
  await visible(true)
  const deny = tab.locator(denies)
  await deny.click()
  await said(tab, "Deny on a page that wakes")
  nothing(tab, "Deny on a page that wakes")
  tab.free = true
  await connected(tab)
  await tab.waitForTimeout(500)
  if (await tab.evaluate(() => "waking" in document.documentElement.dataset)) misses.push("a page that woke still refuses taps")
  await deny.click()
  await tab.waitForTimeout(500)
  await silent(tab, "Deny on a connected page")
  if (tab.sent.length !== 1) misses.push("Deny on a connected page sent " + tab.sent.length + " events")

  // The connection it woke on is dead, so it takes a new one, and then taps count again.
  await visible(false)
  await tab.waitForTimeout(5100)
  await tab.evaluate(() => { liveSocket.getSocket().conn.send = () => {}; window.samePage = true })
  await visible(true)
  await deny.click()
  await said(tab, "Deny on a dead connection")
  await tab.waitForTimeout(4000)
  await connected(tab)
  if (!await tab.evaluate(() => window.samePage)) misses.push("a new connection loads the page anew")
  await deny.click()
  await tab.waitForTimeout(500)
  await silent(tab, "Deny on the new connection")
  if (tab.sent.length !== 2) misses.push("Deny on the new connection sent " + (tab.sent.length - 1) + " events")
  await tab.close()
  if (misses.length) throw Error(misses.join(" | "))
}
