// The arrow beside Send opens a thread under this one with what is typed, and nothing opens two
// (ontic.web.threads.req.send_in_new_thread).
async (page, {act, requests}) => {
  // What the composer says about where the next message goes, all of it at once.
  const says = tab => tab.evaluate(() => {
    const read = (id, name) => document.getElementById(id).getAttribute(name)
    const seen = id => [...document.querySelectorAll("#" + id + " > span")].filter(el => el.checkVisibility()).map(el => el.innerText).join("")
    return {
      send: read("composer-send", "aria-label"), title: read("composer-send", "title"),
      turned: !!document.querySelector("#composer-send .hero-arrow-turn-down-right-mini"),
      up: !!document.querySelector("#composer-send .hero-arrow-up-mini"),
      here: read("composer-send-here", "aria-checked"), new: read("composer-send-new", "aria-checked"),
      field: read("composer-input", "placeholder"), hint: seen("composer-hint") || seen("composer-running-hint")
    }
  })
  const armed = s => s.send === "Send in a new thread" && s.title === s.send && s.turned && !s.up &&
    s.new === "true" && s.here === "false" && s.field === "Message in a new thread" && (!s.hint || s.hint.includes("in a new thread"))
  const plain = s => s.send === "Send" && s.title === s.send && s.up && !s.turned &&
    s.new === "false" && s.here === "true" && s.field !== "Message in a new thread" && !s.hint.includes("in a new thread")
  const pick = async (tab, item) => {
    await tab.click("#composer-more-button")
    await tab.waitForSelector("#" + item, {state: "visible"})
    await tab.click("#" + item)
    await tab.waitForTimeout(300)
  }
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = []
  for (const [width, height] of [[1512, 945], [390, 844]]) for (const scheme of ["light", "dark"]) {
    const at = width + "-" + scheme
    const tab = await page.context().browser().newPage({
      viewport: {width, height}, storageState: await page.context().storageState(), colorScheme: scheme,
      hasTouch: width < 800
    })
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", error => misses.push(at + " page error: " + error.message.slice(0, 200)))
    const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
    const shot = what => tab.screenshot({path: proof + "/wave25-" + what + "-" + at + ".png"})
    // Answers of the server wait while `tab.mute` is on, as on a connection that breaks.
    await tab.routeWebSocket(/\/live\/websocket/, ws => {
      const server = ws.connectToServer()
      ws.onMessage(message => {
        if (tab.sends && String(message).includes('"event":"send')) tab.sends.push(String(message))
        else server.send(message)
      })
      server.onMessage(message => { if (!tab.mute) ws.send(message) })
    })
    const field = () => tab.inputValue("#composer-input")
    const empty = () => tab.waitForFunction(() => !document.getElementById("composer-input").value)
    // Its rows under this thread, in the sidebar or on the phone's list, which start folded.
    const unfold = async where => {
      const button = tab.locator(where + " .o-row-fold button[aria-label$='old Triage PM']:visible").first()
      await button.waitFor()
      // What this browser kept unfolded opens a moment after the page.
      await tab.waitForTimeout(1500)
      if (await button.getAttribute("aria-expanded") === "false") await button.click()
      await tab.waitForTimeout(500)
    }
    const list = width < 800 ? "#main" : "#rail"
    const rows = title => tab.locator(list + " a[data-thread-row]", {hasText: title}).count()
    const settled = () => tab.waitForSelector("[data-phx-main].phx-connected #entries[data-thread-ready=true]", {state: "attached"})
    try {
      await tab.addInitScript(() => localStorage.setItem("ontic:rail-width", "480"))
      await tab.goto(new URL("/chat/triage-pm", page.url()).href)
      await settled()
      await tab.waitForSelector("#loading-history", {state: "detached"})
      const first = "Write the release notes for " + at + "."
      await tab.fill("#composer-input", first)
      await tab.waitForTimeout(400)
      await shot("closed")
      const boxes = await tab.evaluate(() => {
        const box = id => document.getElementById(id).getBoundingClientRect().toJSON()
        return {send: box("composer-send"), arrow: box("composer-more-button"), field: box("composer-field"), card: box("composer-card")}
      })
      want(Math.abs(boxes.send.top - boxes.arrow.top) <= 6 && boxes.arrow.left >= boxes.send.right - 1, "the arrow is not beside Send: " + JSON.stringify(boxes))
      want(boxes.arrow.right <= boxes.card.right, "the arrow leaves the card")
      want(width > 800 || boxes.arrow.height >= 44, "the arrow is " + boxes.arrow.height + " px tall")

      await tab.click("#composer-more-button")
      await tab.waitForSelector("#composer-send-new", {state: "visible"})
      await tab.waitForTimeout(300)
      await shot("menu")
      const menu = await tab.locator("#composer-more-menu").boundingBox()
      want(menu.x >= 0 && menu.x + menu.width <= width && menu.y >= 0, "the menu leaves the screen: " + JSON.stringify(menu))
      await tab.evaluate(() => {
        const item = document.getElementById("composer-send-new")
        item.click()
        item.click()
      })
      await tab.waitForSelector("#child-toast", {state: "visible"})
      await empty()
      await tab.waitForTimeout(500)
      want(new URL(tab.url()).pathname === "/chat/triage-pm", "the page went to " + tab.url())
      want((await tab.innerText("#child-toast")).includes("Write the release notes for " + at), "the toast does not name the thread")
      await shot("toast")

      if (width < 800) {
        await tab.click("#thread-back")
        await tab.waitForSelector(".phx-connected #main .o-row-fold", {state: "attached"})
      }
      await unfold(list)
      const child = tab.locator(list + " a", {hasText: first}).first()
      await child.evaluate(el => el.scrollIntoView({block: "center", behavior: "instant"}))
      await tab.waitForTimeout(400)
      await shot("sidebar")

      await tab.goto(new URL("/chat/triage-pm", page.url()).href)
      await settled()
      const now = async (is, when) => {
        const said = await says(tab)
        want(is(said), when + " the composer says " + JSON.stringify(said))
      }
      // The choice before the first word: the page keeps it until the thread is there.
      await now(plain, "at rest")
      await shot("plain")
      await pick(tab, "composer-send-new")
      await now(armed, "once armed")
      want(await tab.evaluate(() => document.activeElement.id) === "composer-input", "the focus is not in the field once armed")
      want(!await tab.locator("#child-toast").count(), "arming opened a thread")
      await shot("armed")
      await tab.click("#composer-more-button")
      await tab.waitForTimeout(400)
      await shot("armed-menu")
      await tab.click("#composer-send-here")
      await now(plain, "after Send in the menu")
      await tab.focus("#composer-input")
      await tab.keyboard.press("Control+Alt+Enter")
      await now(armed, "after the keys")
      // The page is drawn again, and a refusal comes.
      await tab.evaluate(() => { liveSocket.disconnect(); liveSocket.connect() })
      await tab.waitForTimeout(1200)
      await settled()
      await now(armed, "after a new connection")
      await tab.fill("#composer-input", "/decide We ship on Friday.")
      await tab.keyboard.press("Control+Enter")
      await tab.waitForSelector("#composer-error", {state: "visible"})
      want(await field() === "/decide We ship on Friday.", "a refusal emptied the field")
      await now(armed, "after a refusal")
      const typed = "Count the open tickets for " + at + "."
      await tab.fill("#composer-input", typed)
      await tab.waitForTimeout(300)
      await shot("armed-text")
      width < 800 ? await tab.click("#composer-send") : await tab.keyboard.press("Enter")
      await tab.waitForSelector("#child-toast", {state: "visible"})
      await empty()
      want((await tab.innerText("#child-toast")).includes("Count the open tickets for " + at), "the armed message did not open its thread")
      await now(plain, "after the thread is there")

      // Without a connection it waits in the field, and goes nowhere later.
      const second = "Check the links for " + at + "."
      await tab.fill("#composer-input", second)
      await tab.evaluate(() => liveSocket.disconnect())
      await tab.waitForTimeout(300)
      await tab.evaluate(() => document.getElementById("composer").dispatchEvent(new CustomEvent("composer:send", {detail: {new: true}})))
      want(await tab.locator("#composer-refused").isVisible(), "nothing says that there is no connection")
      await tab.evaluate(() => liveSocket.connect())
      await settled()
      await tab.waitForTimeout(1200)
      want(await field() === second, "the field holds " + JSON.stringify(await field()) + " after a lost connection")

      // The answer is lost with the connection. The page finds the thread and empties the field.
      tab.mute = true
      await tab.focus("#composer-input")
      await tab.keyboard.press("Control+Alt+Enter")
      await tab.waitForTimeout(1200)
      want(await field() === second, "the field emptied before Ontic answered")
      await tab.keyboard.press("Control+Enter")
      await tab.evaluate(() => liveSocket.disconnect())
      tab.mute = false
      await tab.evaluate(() => liveSocket.connect())
      await settled()
      await empty().catch(async () => misses.push(at + " the field still holds " + JSON.stringify(await field())))
      await tab.waitForTimeout(800)

      // The same with the page loaded again.
      await tab.fill("#composer-input", "Ask for a review of " + at + ".\n!hang")
      tab.mute = true
      await tab.keyboard.press("Control+Alt+Enter")
      await tab.waitForTimeout(1200)
      tab.mute = false
      await tab.reload()
      await settled()
      await empty().catch(async () => misses.push(at + " a loaded page still holds " + JSON.stringify(await field())))

      await tab.waitForSelector("#child-toast-open", {state: "visible"})
      await tab.focus("#composer-input")
      await tab.keyboard.press("Control+Alt+Enter")
      await now(armed, "before another thread opens")
      await tab.click("#child-toast-open")
      await tab.waitForURL(/\/chat\/[0-9a-f-]{36}/)
      await settled()
      await now(plain, "in the other thread")
      const said = tab.locator("#entries > *", {hasText: "Ask for a review of " + at})
      await said.waitFor()
      want((await said.innerText()).includes("Starting"), "its first message does not say that it starts")
      await act("start-new-threads")
      await tab.locator("#composer[data-running=true]").waitFor()
      await tab.waitForFunction(() => !document.getElementById("entries").innerText.includes("Starting"))
      want(await said.count() === 1, "its first message stands " + await said.count() + " times")
      want(!await tab.locator("#child-toast").count(), "the toast stays on the new thread")
      await tab.waitForTimeout(500)
      await shot("child")
      // While a turn runs Stop stands in place of Send, and the choice still shows.
      await pick(tab, "composer-send-new")
      await now(armed, "while a turn runs")
      want(await tab.locator("#composer-stop").isVisible() && !await tab.locator("#composer-send").isVisible(), "Stop is not in place of Send once armed")
      await shot("armed-running")
      await tab.click("#composer-stop")
      await tab.locator("#composer[data-running=false]").waitFor()
      await now(armed, "after Stop")

      if (width < 800) await tab.goto(new URL("/threads", page.url()).href)
      await tab.waitForSelector(".phx-connected " + list + " .o-row-fold", {state: "attached"})
      await unfold(list)
      for (const title of [first, typed, second, "Ask for a review of " + at]) {
        const n = await rows(title)
        if (n !== 1) { misses.push(at + " " + n + " threads are named " + title); await shot("list") }
      }
      await tab.goto(new URL("/chat/triage-pm", page.url()).href)
      await settled()
      await tab.waitForSelector("#loading-history", {state: "detached"})
      const here = await tab.innerText("#entries")
      want(![first, typed, second, "Ask for a review"].some(text => here.includes(text)), "a message went into this thread too")

      // With text, Send in the menu sends here, also while armed.
      await pick(tab, "composer-send-new")
      await tab.fill("#composer-input", "Stay in this thread.")
      tab.sends = []
      await pick(tab, "composer-send-here")
      want(tab.sends.length === 1 && tab.sends[0].includes('"event":"send"'), "Send in the menu sent " + JSON.stringify(tab.sends))
      await now(plain, "after Send in the menu with text")
    } catch (error) {
      await shot("failed").catch(() => {})
      misses.push(at + " " + error.message.split("\n")[0])
    } finally {
      await tab.close()
      await act("drop-new-threads")
    }
  }

  // A thread in a worktree says what its new thread does not see.
  for (const [width, height] of [[1512, 945], [390, 844]]) {
    const tab = await page.context().browser().newPage({
      viewport: {width, height}, storageState: await page.context().storageState(), hasTouch: width < 800
    })
    try {
      await tab.goto(new URL("/chat/" + process.env.ONTIC_REVIEW_THREAD, page.url()).href)
      await tab.waitForSelector(".phx-connected #composer-more-button")
      await tab.click("#composer-more-button")
      await tab.waitForTimeout(400)
      const words = await tab.innerText("#composer-send-new")
      if (!words.includes("In its own worktree, from main. It does not see changes made here.")) misses.push(width + " the menu reads " + words)
      const menu = await tab.locator("#composer-more-menu").boundingBox()
      if (menu.x < 0 || menu.x + menu.width > width) misses.push(width + " the menu leaves the screen in a worktree thread")
      await tab.screenshot({path: proof + "/wave25-worktree-" + width + ".png"})
    } finally {
      await tab.close()
    }
  }
  // A thread of a linked machine: the text stays until that machine has it, and an answer that
  // got lost opens nothing twice (ontic.web.threads.req.linked_new_thread).
  for (const [width, height] of [[1512, 945], [390, 844]]) for (const scheme of ["light", "dark"]) {
    const at = "linked " + width + "-" + scheme
    const tab = await page.context().browser().newPage({
      viewport: {width, height}, storageState: await page.context().storageState(), colorScheme: scheme,
      hasTouch: width < 800
    })
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", error => misses.push(at + " page error: " + error.message.slice(0, 200)))
    const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
    const shot = what => tab.screenshot({path: proof + "/wave25-linked-" + what + "-" + width + "-" + scheme + ".png"})
    const field = () => tab.inputValue("#composer-input")
    const empty = () => tab.waitForFunction(() => !document.getElementById("composer-input").value)
    const here = "/instances/sparebox/chat/new-threads"
    const before = requests().filter(line => line.startsWith("child ")).length
    try {
      await tab.addInitScript(() => localStorage.setItem("ontic:rail-width", "480"))
      await tab.goto(new URL(here, page.url()).href)
      await tab.waitForSelector(".phx-connected #composer-more-button", {state: "visible"})
      const first = "Write the release notes for " + at + "."
      await tab.fill("#composer-input", first)
      await tab.click("#composer-more-button")
      await tab.waitForSelector("#composer-send-new", {state: "visible"})
      await tab.waitForTimeout(400)
      await shot("menu")
      const menu = await tab.locator("#composer-more-menu").boundingBox()
      want(menu.x >= 0 && menu.x + menu.width <= width && menu.y >= 0, "the menu leaves the screen: " + JSON.stringify(menu))
      await tab.evaluate(() => {
        const item = document.getElementById("composer-send-new")
        item.click()
        item.click()
      })
      await tab.waitForTimeout(300)
      want(await field() === first, "the field emptied before that machine answered")
      await tab.waitForSelector("#child-toast", {state: "visible"})
      await empty()
      await tab.waitForTimeout(500)
      want(new URL(tab.url()).pathname === here, "the page went to " + tab.url())
      want((await tab.innerText("#child-toast")).includes("Write the release notes for"), "the toast does not name the thread")
      await shot("toast")
      await tab.click("#child-toast-open")
      await tab.waitForURL(/\/instances\/sparebox\/chat\/[0-9a-f-]{36}/)
      const child = tab.url()
      // Its agent speaks by its own name, and the header keeps the thread's title.
      await tab.waitForSelector(".phx-connected #entries [data-entry] b")
      await tab.waitForTimeout(600)
      await shot("child")
      const spoke = await tab.locator("#entries [data-entry] b").allInnerTexts()
      want(spoke.every(name => name.trim() === "Triage PM"), "the replies are signed " + JSON.stringify(spoke))
      want(await tab.getAttribute("#composer-input", "placeholder") === "Message the Triage PM", "the field says " + await tab.getAttribute("#composer-input", "placeholder"))
      want((await tab.innerText("#thread-title")).startsWith("Write the release notes"), "the header lost the title")

      await tab.goto(new URL(here, page.url()).href)
      await tab.waitForSelector(".phx-connected #composer-more-button", {state: "visible"})
      const second = "Tell me about the lost answer of " + at + "."
      await pick(tab, "composer-send-new")
      await shot("armed")
      await tab.fill("#composer-input", second)
      await tab.keyboard.press("Control+Enter")
      await tab.waitForSelector("#composer-error", {state: "visible"})
      want(await field() === second, "the field holds " + JSON.stringify(await field()) + " after a lost answer")
      await tab.waitForTimeout(300)
      await shot("lost")
      want(armed(await says(tab)), "a lost answer disarmed the composer")
      await tab.keyboard.press("Control+Enter")
      await tab.waitForSelector("#child-toast", {state: "visible"})
      await empty()
      want(!await tab.locator("#composer-error").isVisible(), "the error stays")
      want(plain(await says(tab)), "the composer stays armed once the thread is there")

      const asked = requests().filter(line => line.startsWith("child ")).slice(before)
      const made = new Set(asked)
      want(asked.length === 3 && made.size === 2, "it was asked " + asked.length + " times and opened " + made.size)
      want(child.endsWith(asked[0].split(" ")[1]), "Open went to " + child)
    } catch (error) {
      await shot("failed").catch(() => {})
      misses.push(at + " " + error.message.split("\n")[0])
    } finally {
      await tab.close()
      await act("drop-new-threads")
    }
  }
  if (misses.length) throw Error(misses.join(" | "))
}
