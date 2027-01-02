// Opening another thread leaves no message of the last one on the page, also around a lost
// connection, and the thread they stay in keeps its rows and its place
// (ontic.web.threads.req.entries_stay_theirs).
async (page, {act}) => {
  await act("seed-kept-answers")
  await act("sparebox-back")
  await act("seed-thread-switch")
  for (let n = 0; n < 3; n++) await act("live-reply")
  const misses = [], storageState = await page.context().storageState()
  const HERE = "/chat/herb-garden", NEXT = "/chat/potting-shed", LINKED = "/instances/sparebox/chat/invoice-far"
  const ready = tab => tab.waitForSelector(".phx-connected #entries[data-thread-ready=true]", {state: "attached"})
  const standing = async (tab, path) => {
    await tab.waitForFunction(path => location.pathname === path, path)
    await ready(tab)
    await tab.waitForTimeout(700)
  }
  const go = (tab, path) => tab.evaluate(path => {
    const a = document.createElement("a")
    a.href = path
    a.setAttribute("data-phx-link", "patch")
    a.setAttribute("data-phx-link-state", "push")
    document.querySelector("[data-phx-main]").append(a)
    a.click()
    a.remove()
  }, path)
  const drop = tab => tab.evaluate(() => new Promise(done => liveSocket.disconnect(done)))
  const back = async tab => {
    await tab.evaluate(() => liveSocket.connect())
    await tab.waitForTimeout(200)
    await ready(tab)
    await tab.waitForTimeout(700)
  }
  // Rows of the last thread, by id. The line of a day has the same id in every thread.
  const leave = tab => tab.evaluate(() => {
    const own = row => !row.id.startsWith("entry-day-")
    const last = new Set([...document.querySelectorAll("#entries > *")].filter(own).map(row => row.id))
    const from = document.getElementById("thread-body").dataset.thread
    window.left = last
    window.carried = 0
    const look = () => {
      if (document.getElementById("thread-body").dataset.thread === from) return
      window.carried = Math.max(window.carried, [...document.querySelectorAll("#entries > *")].filter(row => last.has(row.id)).length)
    }
    document.addEventListener("phx:update", look)
    return last.size
  })
  const rows = tab => tab.evaluate(() => {
    const all = [...document.querySelectorAll("#entries > *")]
    return {
      rows: all.length, carried: window.carried, old: all.filter(row => window.left?.has(row.id)).length,
      bare: all.filter(row => !row.hasAttribute("data-phx-stream")).length,
      twice: all.length - new Set(all.map(row => row.id)).size,
      update: document.getElementById("entries").getAttribute("phx-update")
    }
  })
  const clean = (name, now) => {
    if (now.carried || now.old || now.bare || now.twice || now.update !== "stream") misses.push(name + ": " + JSON.stringify(now))
  }
  let sent = 0
  const says = async (tab, name) => {
    const words = "Water bed " + ++sent + " tonight."
    await tab.fill("#composer-input", words)
    await tab.click("#composer-send")
    await tab.waitForFunction(words => document.getElementById("entries").innerText.includes(words), words)
    await tab.waitForTimeout(300)
    const after = await tab.evaluate(words => {
      const all = [...document.querySelectorAll("#entries > *")]
      const at = all.findIndex(row => row.innerText.includes(words))
      return all.slice(at + 1).filter(row => window.left.has(row.id) || row.querySelector("[data-entry=you]")).length
    }, words)
    if (after) misses.push(name + ": " + after + " older rows stand under the new message")
  }
  const visit = async (name, from, steps) => {
    const tab = await page.context().browser().newPage({viewport: {width: 1440, height: 900}, storageState})
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push(name + " page error: " + e.message.slice(0, 200)))
    try {
      await tab.goto(new URL(from, page.url()).href)
      await standing(tab, from)
      if (!await leave(tab)) throw Error("the first thread shows no rows")
      await steps(tab)
    } catch (error) {
      misses.push(name + " " + error.message.split("\n")[0])
    }
    await tab.close()
  }
  const moves = async (name, from, to, before) => visit(name, from, async tab => {
    await before(tab)
    await go(tab, to)
    await standing(tab, to)
    clean(name, await rows(tab))
    if (to === NEXT) {
      await says(tab, name)
      clean(name + ", after a message", await rows(tab))
    }
  })
  const again = async tab => { await drop(tab); await back(tab) }
  const mark = value => tab => tab.evaluate(value => {
    for (const row of document.querySelectorAll("#entries > *")) value ? row.setAttribute("data-phx-stream", value) : row.removeAttribute("data-phx-stream")
  }, value)

  for (const [name, from, to] of [["here", HERE, NEXT], ["linked to here", LINKED, NEXT], ["here to linked", HERE, LINKED]]) {
    await moves(name, from, to, async () => {})
    await moves(name + " after a lost connection", from, to, again)
    // The server empties the list by the mark of its rows. Without it, or with the one an older
    // build gave, they stayed for good, and the next thread stood above them.
    await moves(name + " with unmarked rows", from, to, async tab => { await again(tab); await mark(null)(tab) })
    await moves(name + " with the marks of another build", from, to, async tab => { await again(tab); await mark("77")(tab) })
    // The connection comes back on another thread than the page shows.
    await visit(name + " as the connection comes back", from, async tab => {
      const was = await tab.evaluate(() => document.getElementById("thread-body").dataset.thread)
      await drop(tab)
      await tab.evaluate(to => liveSocket.main.setHref(new URL(to, location.href).href), to)
      await back(tab)
      if (await tab.evaluate(from => document.getElementById("thread-body").dataset.thread === from, was)) throw Error("it came back on the same thread")
      clean(name + " as the connection comes back", await rows(tab))
    })
  }

  // The same thread keeps its rows, their elements, what is selected and the place they read.
  for (const path of [HERE, LINKED]) await visit(path + " stays", path, async tab => {
    const read = () => tab.evaluate(() => {
      const edge = document.getElementById("thread-top").getBoundingClientRect().bottom
      const all = [...document.querySelectorAll("#entries > *")]
      const row = all.find(row => row.getBoundingClientRect().bottom > edge + 1)
      return {last: all.at(-1)?.id, id: row?.id, top: row?.getBoundingClientRect().top}
    })
    await tab.mouse.move(700, 450)
    await tab.mouse.wheel(0, -300)
    await tab.waitForTimeout(900)
    const was = await read()
    await tab.evaluate(() => {
      window.least = Infinity
      new MutationObserver(() => { window.least = Math.min(window.least, document.getElementById("entries").childElementCount) }).observe(document.getElementById("entries"), {childList: true})
    })
    await again(tab)
    const now = await read(), least = await tab.evaluate(() => window.least)
    if (now.last !== was.last) misses.push(path + " ends in another row after a lost connection")
    if (now.id !== was.id || Math.abs(now.top - was.top) > 1) misses.push(path + " moved: " + JSON.stringify([was.id, was.top, now.id, now.top]))
    if (least === 0) misses.push(path + " stood empty for a moment")
    const all = await rows(tab)
    if (all.bare || all.twice || all.update !== "stream") misses.push(path + " stays: " + JSON.stringify(all))
  })
  if (misses.length) throw Error(misses.join(" | "))
}
