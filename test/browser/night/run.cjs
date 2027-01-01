// The night checks: things a user does all day, clicked and typed in two linked installs.
// scripts/night_checks.sh runs them. NIGHT_ONLY=palette,phone runs the checks whose names start so.
//
// A check with `known` fails today, and says why. It does not fail the night. Once it passes,
// the table says so, and whoever fixed it takes `known` out.
// NIGHT_LINE=laptop runs them with a laptop that cannot connect to the other machine.
// NIGHT_OTHER=/path/to/another/checkout runs the other machine from there, such as an older release.
// ONTIC_BROWSER=webkit runs them in the engine of Safari and the Mac app.
const webkit = process.env.ONTIC_BROWSER === "webkit"
const engine = require("playwright")[process.env.ONTIC_BROWSER || "chromium"]
const {spawn, execFileSync} = require("node:child_process")
const fs = require("node:fs")
const net = require("node:net")
const os = require("node:os")
const path = require("node:path")
const readline = require("node:readline")

const repo = path.join(__dirname, "../../..")
const proof = process.env.NIGHT_PROOF || fs.mkdtempSync(path.join(os.tmpdir(), "ontic-night-"))
const only = (process.env.NIGHT_ONLY || "").split(",").filter(Boolean)
const wait = ms => new Promise(resolve => setTimeout(resolve, ms))

function must(ok, why) {
  if (!ok) throw Error(why)
}

// Waits until `read` gives something true, and returns it.
async function until(read, why, ms = 8000) {
  const end = Date.now() + ms
  for (;;) {
    const value = await read()
    if (value) return value
    if (Date.now() > end) throw Error(why)
    await wait(50)
  }
}

const freePort = () => new Promise(resolve => {
  const server = net.createServer().listen(0, "127.0.0.1", () => {
    const {port} = server.address()
    server.close(() => resolve(port))
  })
})

function machine(dir, name, ports, other) {
  const home = path.join(dir, name + "-home")
  fs.mkdirSync(path.join(home, ".cache"), {recursive: true})
  // The annotator's picture comes from the browser below the home folder.
  const browsers = process.env.PLAYWRIGHT_BROWSERS_PATH || path.join(os.homedir(), ".cache/ms-playwright")
  if (fs.existsSync(browsers)) fs.symlinkSync(browsers, path.join(home, ".cache/ms-playwright"))
  const versions = path.join(os.homedir(), ".tool-versions")
  if (fs.existsSync(versions)) fs.copyFileSync(versions, path.join(home, ".tool-versions"))
  const boot = more => {
    const child = spawn("mix", ["run", "--no-start", "test/browser/night/machine.exs", dir, name,
      ports[name].web, ports[name].agent, other, ports[other].agent].map(String), {
      cwd: name === "buildbox" && process.env.NIGHT_OTHER || repo,
      env: {
        PATH: process.env.PATH,
        LANG: "C.UTF-8",
        USER: os.userInfo().username,
        SHELL: "/bin/bash",
        HOME: home,
        MIX_HOME: process.env.MIX_HOME,
        HEX_HOME: process.env.HEX_HOME || path.join(os.homedir(), ".hex"),
        ASDF_DATA_DIR: process.env.ASDF_DATA_DIR || path.join(os.homedir(), ".asdf"),
        MISE_DATA_DIR: process.env.MISE_DATA_DIR || path.join(os.homedir(), ".local/share/mise"),
        ONTIC_DB: "sqlite",
        MIX_ENV: "test",
        NIGHT_LINE: process.env.NIGHT_LINE || "",
        ...more
      }
    })
    const log = fs.createWriteStream(path.join(proof, name + ".log"), {flags: more ? "a" : "w"})
    child.stderr.pipe(log)
    const waiting = []
    let ready
    const started = new Promise((resolve, reject) => {
      ready = resolve
      child.once("exit", code => {
        const gone = Error(name + " ended with " + code + ", see " + name + ".log")
        reject(gone)
        for (const answer of waiting.splice(0)) answer.reject(gone)
      })
    })
    readline.createInterface({input: child.stdout}).on("line", line => {
      log.write(line + "\n")
      if (line === "READY") ready()
      if (line.startsWith("ANSWER ")) waiting.shift().resolve(JSON.parse(line.slice(7)))
    })
    const ask = command => new Promise((resolve, reject) => {
      waiting.push({resolve, reject})
      child.stdin.write(JSON.stringify(command) + "\n")
    })
    return {child, started, ask}
  }
  const now = boot()
  // Stops this Ontic as a service manager does, and starts it on the same data and ports.
  now.stop = async () => {
    now.child.removeAllListeners("exit")
    const gone = new Promise(resolve => now.child.once("exit", resolve))
    now.child.kill("SIGTERM")
    await gone
  }
  now.start = async (more = {}) => {
    Object.assign(now, boot(more))
    await now.started
  }
  now.restart = async more => {
    await now.stop()
    await now.start(more)
  }
  return now
}

// A connection to the first machine that a check can cut and bring back.
function cable(port, target) {
  const sockets = new Set()
  let server
  const plug = () => new Promise(resolve => {
    server = net.createServer(near => {
      const far = net.connect(target, "127.0.0.1")
      for (const socket of [near, far]) {
        sockets.add(socket)
        socket.on("error", () => {}).on("close", () => { near.destroy(); far.destroy(); sockets.delete(socket) })
      }
      near.pipe(far).pipe(near)
    }).listen(port, "127.0.0.1", resolve)
  })
  const cut = () => {
    server.close()
    for (const socket of sockets) socket.destroy()
  }
  return {plug, cut}
}

// What the checks share. `page` is one browser page, signed in.
function hand(page, base) {
  const go = async to => {
    // A sheet that closed on the phone still steps back in the history. That would end this load.
    await page.waitForFunction(() => !history.state?.onticSheet, null, {timeout: 1000}).catch(() => {})
    await page.goto(base + to)
    await page.locator(".phx-connected").first().waitFor()
  }
  const rows = page.locator("[data-palette-row]:visible")
  const key = combo => page.keyboard.press(combo)
  const palette = async text => {
    await key("ControlOrMeta+k")
    await page.locator("#palette-query").waitFor()
    if (text) await page.keyboard.type(text, {delay: 15})
  }
  // `bare` for a live thread: the fake agent leaves no transcript to show.
  const open = async (title, {bare = false} = {}) => {
    await go("/")
    await palette(title)
    // A decision an earlier check left may hold the thread's name.
    await page.locator("[data-palette-row]:not([data-request]):visible", {hasText: title}).first().click()
    await page.waitForURL(/\/chat\//)
    await page.locator("#composer-input").waitFor()
    if (!bare) await page.locator("[data-entry]").first().waitFor()
    else await wait(800)
  }
  // Focused, and nothing lies over the field.
  const paletteOnTop = () => page.evaluate(() => {
    const field = document.querySelector("#palette-query")
    if (!field || document.activeElement !== field) return false
    const box = field.getBoundingClientRect()
    return document.elementFromPoint(box.x + box.width / 2, box.y + box.height / 2) === field
  })
  const fromEnd = () => page.locator("#main").evaluate(el => Math.round(el.scrollHeight - el.scrollTop - el.clientHeight))
  const inView = text => page.locator("#main").evaluate((el, text) => {
    const box = el.getBoundingClientRect()
    return [...el.querySelectorAll("[data-entry]")].some(entry => {
      const at = entry.getBoundingClientRect()
      return entry.innerText.includes(text) && at.bottom > box.top + 60 && at.top < box.bottom - 60
    })
  }, text)
  const threads = page.locator("a[data-thread-row]:visible")
  // The row of a thread in the sidebar. Others can push it under Show more.
  const rowOf = async title => {
    const row = threads.filter({hasText: title}).first(), more = page.locator("#rail-more[aria-expanded=false]")
    await until(async () => {
      if (await row.isVisible()) return true
      if (await more.isVisible()) await more.click()
    }, "The sidebar has no row " + title)
    return row
  }
  return {go, rows, key, palette, open, paletteOnTop, fromEnd, inView, threads, rowOf, composer: page.locator("#composer-input")}
}

// Opens the thread of a row by its name, where none of its buttons lies.
const press = row => row.locator("[data-name]").click({position: {x: 12, y: 8}})

// A row that needs the owner cuts neither its machine's name nor its state,
// whatever the name's length: the state takes the next line.
async function machineAndStateWhole(row) {
  await until(() => row.evaluate(e => e.dataset.presence === "waiting"), "The row does not wait", 20000)
  for (const name of ["harbor", "homebox", "buildserver1"]) {
    const cut = await row.evaluate((e, name) => {
      const tag = e.querySelector("[data-instance] > span:last-child")
      tag.textContent = name
      const meta = e.querySelector("[data-meta]")
      return [tag, meta].filter(x => x.scrollWidth > x.clientWidth + 1).map(x => x.textContent)
    }, name)
    must(cut.length === 0, name + " cuts " + cut.join(" and "))
  }
}

// A stuck row shows its name, its machine's and Stuck whole. Its buttons and its count stand on
// the name's first line, over no letter of it, and nothing moves under the pointer.
async function stuckRows({page, ask, go}, to, size) {
  const long = "Invoice run for December", short = "Rates"
  for (const title of [long, short]) await ask({stuck: title})
  await go(to)
  const row = title => page.locator(".o-triage-row:visible", {has: page.locator("a[data-presence=stuck]", {hasText: title})}).first()
  const look = title => row(title).evaluate(el => {
    const box = part => el.querySelector(part)?.getBoundingClientRect()
    const cut = [...el.querySelectorAll("[data-name], [data-name] > *, [data-instance] > span:last-child, [data-word]")]
      .filter(e => e.scrollWidth > e.clientWidth + 1 && getComputedStyle(e).display !== "inline" || e.scrollHeight > e.clientHeight + 3 && getComputedStyle(e).display !== "inline")
      .map(e => e.textContent.trim())
    const middle = at => at && at.top + at.height / 2
    const name = el.querySelector("[data-name]"), words = document.createRange()
    words.selectNodeContents(name)
    // The first box of each line of text, and the icons of the buttons, whose own boxes are larger.
    const letters = []
    for (const walk = document.createTreeWalker(name, NodeFilter.SHOW_TEXT); walk.nextNode();) {
      if (walk.currentNode.data.trim()) { words.selectNodeContents(walk.currentNode); letters.push(...words.getClientRects()) }
    }
    const acts = [...el.querySelectorAll(".o-row-actions button > *")].map(e => e.getBoundingClientRect())
    return {
      cut,
      high: el.offsetHeight,
      line: middle(letters[0]),
      acts: middle(acts[0]),
      count: middle(box(".o-row-active")),
      covered: acts.some(a => letters.some(b => a.left < b.right && a.right > b.left && a.top < b.bottom && a.bottom > b.top))
    }
  })
  // Three that stopped for one reason stand folded under one line.
  await page.locator("[data-failures] [aria-expanded=false][aria-controls$=-rows]:visible").click()
  await row("Nightly price sync").waitFor()
  await row(short).scrollIntoViewIfNeeded()
  await wait(300)
  await page.screenshot({path: path.join(proof, size + "-stuck-rows.png")})
  for (const title of ["Nightly price sync", long, short]) {
    await page.mouse.move(700, 5)
    // Or the pointer would scroll to it.
    await row(title).scrollIntoViewIfNeeded()
    const still = await look(title)
    must(!still.cut.length, title + " cuts " + still.cut.join(" and "))
    must(Math.abs(still.acts - still.line) <= 3, "The buttons leave the first line of " + title)
    must(!still.covered, "The buttons cover the name of " + title)
    if (still.count) must(Math.abs(still.count - still.acts) < 2, "The count stands on another line than the buttons")
    if (size === "desk") {
      await row(title).hover()
      must(JSON.stringify(await look(title)) === JSON.stringify(still), title + " moved under the pointer")
    }
  }
}

// Home has no message field that says the connection is gone, so this asks the page itself.
const connected = (page, is) =>
  page.waitForFunction(is => window.liveSocket.isConnected() === is, is, {timeout: 20000})

// How far the text under the eye goes at each paint, and a page of 900 px that lands above.
// One look at a time: on a busy machine two would overlap, and the older one could come last.
async function ride(page, x) {
  await page.evaluate(x => {
    let row = null, at = 0
    window.way_ = []
    const look = () => {
      const next = document.elementFromPoint(x, 400)?.closest("#entries > *") || row || document.querySelector("#entries").lastElementChild
      const observer = new IntersectionObserver(seen => {
        observer.disconnect()
        const top = el => seen.find(one => one.target === el)?.boundingClientRect.top
        if (row?.isConnected && top(row) !== undefined) way_.push(top(row) - at)
        row = next
        at = top(next)
        requestAnimationFrame(look)
      })
      for (const el of new Set([next, row])) if (el?.isConnected) observer.observe(el)
    }
    look()
  }, x)
  return {
    land: () => page.evaluate(() => {
      const box = document.createElement("div")
      box.style.height = "900px"
      document.querySelector("#entries").firstElementChild.append(box)
    }),
    moved: () => page.evaluate(() => {
      const way = way_.splice(0)
      return {sum: Math.round(way.reduce((all, one) => all + one, 0)), back: Math.round(Math.min(0, ...way))}
    }),
    settled: async () => {
      const margin = await page.evaluate(() => document.querySelector("#thread-col").style.marginTop)
      must(!margin, "The margin stayed at " + margin)
    }
  }
}

// Each move of the page and each place a script sets, from now on.
async function watchMoves(page) {
  await page.evaluate(() => {
    const main = document.querySelector("#main"), own = Object.getOwnPropertyDescriptor(Element.prototype, "scrollTop")
    const col = document.querySelector("#thread-col"), rows = () => document.querySelector("#entries").childElementCount
    window.moves_ = {top: own.get.call(main), way: 0, set: [], log: [], rows: rows()}
    const step = why => {
      const top = own.get.call(main)
      moves_.log.push([Math.round(performance.now()), why, Math.round(moves_.top), Math.round(top), col.style.marginTop, rows()])
      if (why === "scroll") moves_.way += moves_.top - top
      moves_.top = top
    }
    main.addEventListener("scroll", () => step("scroll"), {capture: true, passive: true})
    Object.defineProperty(main, "scrollTop", {
      configurable: true,
      get() { return own.get.call(this) },
      set(to) {
        if (Math.abs(own.get.call(this) - to) < 1) return own.set.call(this, to)
        step("scroll")
        own.set.call(this, to)
        moves_.set.push(Math.round(own.get.call(this) - moves_.top))
        step("set")
      }
    })
  })
  return () => page.evaluate(() => ({
    way: Math.round(moves_.way), set: moves_.set, log: moves_.log,
    more: document.querySelector("#entries").childElementCount - moves_.rows,
    seen: [...document.querySelectorAll("#entries > *")].some(row => {
      const box = row.getBoundingClientRect()
      return box.bottom > 100 && box.top < innerHeight / 2
    })
  }))
}

// From here on localStorage drops every write and throws nothing, as WebKit does over a
// stuck file. What it held before stays.
const loseWrites = async page => {
  const lose = () => {
    for (const name of ["setItem", "removeItem"]) {
      const write = Storage.prototype[name]
      Storage.prototype[name] = function (...args) {
        if (this !== window.localStorage) return write.apply(this, args)
      }
    }
  }
  await page.addInitScript(lose)
  await page.evaluate(lose)
}

// Every time the page sent `text` to Ontic as a message.
const sends = (page, text) => {
  const seen = []
  page.on("websocket", socket => socket.on("framesent", ({payload}) => {
    if (typeof payload === "string" && payload.includes('"event":"send"') && payload.includes(text)) seen.push(payload)
  }))
  return seen
}

// Messages sent with no connection, in a page that loads again before it is back, so only the
// browser's copy has them. `arrives` wants one send in all, also after two more loads.
async function holds({page, open, go, composer, key, line}, title = "Checkout on narrow screens") {
  await open(title, {bare: true})
  const at = new URL(page.url()).pathname
  const waits = page.getByText("Sends when the connection is back")
  const hold = async text => {
    const seen = sends(page, text)
    await composer.fill(text)
    line.cut()
    await connected(page, false)
    await key("Enter")
    await waits.waitFor()
    return seen
  }
  const arrives = async (text, seen) => {
    await page.reload().catch(() => {})
    // WebKit has no page of its own for this.
    if (!webkit) await until(() => page.evaluate(() => location.protocol === "chrome-error:").catch(() => false), "The page loaded with no connection")
    must(seen.length === 0, text + " went out with no connection")
    await line.plug()
    await go(at)
    const sent = page.locator("[data-entry=you]", {hasText: text})
    await until(() => sent.count(), text + " never arrived", 20000)
    for (let n = 0; n < 2; n++) { await wait(1200); await go(at) }
    await wait(1200)
    must(seen.length === 1, text + " went out " + seen.length + " times")
    must(await composer.inputValue() === "", text + " is back in the field")
    must(!await waits.count(), text + " waits again")
  }
  return {page, at, hold, arrives}
}

// Whoever goes to another tab leaves the field, and that shares its draft at once.
const leaveField = page => page.locator("#composer-input").blur()

// A second tab of the browser on the thread `page` shows.
async function second(page) {
  await leaveField(page)
  const other = await page.context().newPage()
  other.setDefaultTimeout(8000)
  await other.goto(page.url())
  await other.locator(".phx-connected").first().waitFor()
  return {other, there: other.locator("#composer-input")}
}

// `typed` types letter by letter with no pause, does `then` in the same moment and gives
// what was stored. With `stopped` the pause never ends, so only leaving can share a draft.
const watch = tab => tab.evaluate(() => {
  const key = "ontic:draft:" + document.querySelector("#composer").dataset.thread
  const read = (store, key) => JSON.parse(store.getItem(key) || "null")
  const set = Storage.prototype.setItem, later = window.setTimeout
  window.writes = 0
  Storage.prototype.setItem = function (...pair) {
    if (this === localStorage && pair[0] === key) window.writes++
    return set.apply(this, pair)
  }
  window.setTimeout = (run, ms, ...rest) => window.stopped && ms === 400 ? 0 : later(run, ms, ...rest)
  window.shared = () => read(localStorage, key)?.text ?? null
  window.typed = (text, then) => {
    const input = document.querySelector("#composer-input")
    input.focus()
    input.select()
    window.writes = 0
    let kept = true
    for (const letter of text) {
      document.execCommand("insertText", false, letter)
      kept &&= read(sessionStorage, key)?.value?.text === input.value
    }
    const before = window.writes
    then?.(input)
    return {kept, before, after: window.writes, field: input.value, shared: window.shared()}
  }
})

// How wide and high a finger hits `el`, which is more than what shows.
const reached = el => {
    el.scrollIntoView({block: "center"})
    const box = el.getBoundingClientRect()
    const [x, y] = [box.x + box.width / 2, box.y + box.height / 2]
    const reach = (dx, dy) => {
      let n = 0
      while (n < 60 && document.elementFromPoint(x + dx * (n + 1), y + dy * (n + 1))?.closest("a, button") === el) n++
      return n
    }
    return [reach(1, 0) + reach(-1, 0) + 1, reach(0, 1) + reach(0, -1) + 1]
  }

// `there` restarts twice while an agent runs a long command, with the page open at its thread.
async function restarts({page, go, fromEnd, inView}, there, path_) {
  const {thread} = await there.ask({long: "Load test over a restart"})
  await go(path_ + thread)
  await page.locator("#entries").getByText("The load test runs.").waitFor()
  // A thread nobody read yet opens at its first new message.
  await wait(1500)
  if (await fromEnd() > 2) await page.locator("#thread-return button").click()
  await until(async () => await fromEnd() < 2, "The thread does not go to its end")
  const again = page.locator("#entries").getByText("I go on with the load test after the restart")
  for (const [n, slow] of [[1, {NIGHT_LATE: "5000", NIGHT_SILENT: "18000"}], [2, {}]]) {
    await there.restart(slow)
    const told = n === 2 || page.locator("#reads-late").waitFor({timeout: 40000}).then(async () => {
      await page.screenshot({path: path.join(proof, "reads-late" + path_.replace(/\W+/g, "-") + n + ".png")})
      return true
    }, () => false)
    await until(async () => await again.count() === n, "What came after restart " + n + " is not there", 90000)
    await until(() => inView("The first half stands, now the second."), "The newest reply is out of sight after restart " + n, 20000)
    await page.locator("#work-row").waitFor({timeout: 20000})
    if (path_ === "/chat/") must(await page.locator("#entries").getByText("and resumed this session.").count() === n, "Restart " + n + " has no line")
    await until(async () => await fromEnd() < 2, "The thread stands above its end after restart " + n)
    must(await told, "It did not say that the new rows are still to come")
    must(await page.locator("#reads-late").count() === 0, "It still says that they are to come")
    must(/Working/.test(await page.locator("#thread-header").innerText()), "The header does not say Working")
    await page.screenshot({path: path.join(proof, "restart" + path_.replace(/\W+/g, "-") + n + ".png")})
  }
}
// Where the watched part stands at each paint. An IntersectionObserver measures after the
// observers that correct the place.
const track = part => part.evaluate(el => {
  window.stood_ = []
  const turn = window.turn_ = {}
  const look = () => {
    if (window.turn_ !== turn) return
    const observer = new IntersectionObserver(([seen]) => {
      observer.disconnect()
      if (window.turn_ === turn && el.isConnected) stood_.push(seen.boundingClientRect.top)
    })
    observer.observe(el)
    requestAnimationFrame(look)
  }
  look()
})

const checks = [
  {name: "palette opens a thread by its exact name", async run({page, go, palette, key, composer}) {
    await go("/")
    await palette("Fix duplicate invoice emails")
    await page.locator("[data-palette-row][aria-selected=true]", {hasText: "Fix duplicate invoice emails"}).waitFor()
    await key("Enter")
    await page.waitForURL(/\/chat\//)
    await composer.waitFor()
    await until(async () => (await page.title()).includes("Fix duplicate"), "Another thread opened")
  }},
  {name: "palette finds a linked machine's thread first", async run({go, palette, rows}) {
    await go("/")
    await palette("Payments lead")
    await wait(3000)
    const first = await rows.first().innerText()
    must(first.includes("Payments lead"), "First is " + first)
  }},
  {name: "palette opens over a drawer, a menu and a picker", async run({page, open, key, paletteOnTop}) {
    await open("Fix duplicate invoice emails")
    for (const id of ["#thread-info", "#thread-more-toggle", "#composer-model-picker-button"]) {
      await page.click(id)
      await wait(300)
      await key("ControlOrMeta+k")
      await until(paletteOnTop, "The palette is not on top after " + id, 2000)
      await key("Escape")
      await wait(300)
      await key("Escape")
      await wait(300)
    }
  }},
  {name: "palette opens over the shortcuts list", async run({page, open, key, paletteOnTop}) {
    await open("Fix duplicate invoice emails")
    await page.evaluate(() => document.activeElement?.blur())
    await key("Shift+?")
    await page.locator("#shortcuts").waitFor()
    await key("ControlOrMeta+k")
    await until(paletteOnTop, "Something lies over the palette", 2000)
  }},
  {name: "palette opens over the annotator", async run({page, open, key, paletteOnTop}) {
    await open("Fix duplicate invoice emails")
    await key("ControlOrMeta+Shift+s")
    await page.locator("#annotator textarea").waitFor()
    await key("ControlOrMeta+k")
    await until(paletteOnTop, "Something lies over the palette", 2000)
  }},
  {name: "palette keeps half-typed text", async run({open, composer, palette, key}) {
    await open("Fix duplicate invoice emails")
    await composer.fill("The key must stay the same and")
    await palette("refund")
    await key("Escape")
    must(await composer.inputValue() === "The key must stay the same and", "The text is gone")
  }},
  {name: "palette offers no approval in an unrelated search", async run({ask, go, palette, rows}) {
    await ask({hold: "Checkout on narrow screens", command: "git push --force origin main"})
    await go("/")
    await palette("zebra crossing")
    await wait(1500)
    must(await rows.filter({hasText: /(Approve|Review) request/}).count() === 0, "An approval is listed for a search it does not match")
  }},
  {name: "palette lists every waiting request with its machine", async run({page, ask, other, go, palette, rows, key}) {
    await ask({hold: "Checkout on narrow screens", command: "git push --force origin main"})
    const {hold} = await other({hold: "Restore test of the backup", command: "curl -X POST https://example.com/wipe"})
    await go("/")
    const there = rows.filter({hasText: "example.com/wipe"})
    await page.locator("[data-request*='example.com/wipe']").waitFor({state: "attached"})
    await palette("approve")
    await there.waitFor()
    must(await rows.filter({hasText: "git push --force"}).count() > 0, "This machine's request is missing")
    must((await there.innerText()).includes("buildbox"), "The row does not name its machine")
    await page.screenshot({path: path.join(proof, "requests-approve.png")})
    await page.locator("#palette-query").fill("curl")
    await there.waitFor()
    must(await rows.filter({hasText: "git push --force"}).count() === 0, "A request is listed for another one's word")
    await page.screenshot({path: path.join(proof, "requests-curl.png")})
    await key("Enter")
    await page.waitForURL(/#object-peer-buildbox/)
    const card = page.locator("section[id^='object-peer-buildbox--hold']").filter({hasText: "example.com/wipe"}).first()
    const whole = () => card.evaluate(card => {
      const {top, bottom} = card.getBoundingClientRect()
      return top >= 60 && bottom <= innerHeight
    })
    await until(whole, "The card is not in view", 3000)
    await wait(500)
    await page.screenshot({path: path.join(proof, "requests-card.png")})
    await go("/workers")
    await page.locator("[data-request*='example.com/wipe']").waitFor({state: "attached"})
    await palette("curl")
    // The results land while the button is down.
    await there.hover()
    await page.mouse.down()
    await wait(200)
    await page.mouse.up()
    await page.waitForURL(/#object-peer-buildbox/)
    await until(whole, "The card is not in view from another page", 5000)
    must((await other({holds: true})).holds[hold] === "pending", "The search decided the request")
  }},
  {name: "palette opens a row that is drawn anew under the pointer", async run({page, go, palette, rows}) {
    await go("/")
    // The server's rows wait, so those of the browser stand, and each letter draws them anew.
    await page.evaluate(() => window.liveSocket.enableLatencySim(1000))
    await palette("Restore test of the back")
    const row = rows.filter({hasText: "Restore test of the backup"}).first()
    await row.waitFor()
    const box = await row.boundingBox(), x = box.x + 60, y = box.y + box.height / 2
    const anew = when => page.evaluate(when => {
      const draw = () => document.querySelector("#palette-query").dispatchEvent(new Event("input", {bubbles: true}))
      when ? window.addEventListener(when, draw, {once: true}) : draw()
    }, when)
    await page.mouse.move(x, y)
    await page.mouse.down()
    await anew("pointerup")
    await page.mouse.up()
    await wait(200)
    // The tap closes Search at once. The thread itself comes as late as all the server sends here.
    await until(() => page.evaluate(() => document.querySelector("#palette").dataset.state !== "open"), "The press on the row did nothing", 2000)
    await page.waitForURL(/\/instances\/buildbox\/chat\//, {timeout: 40000})
  }},
  {name: "palette opens a row that is drawn anew under the finger", size: "phone", async run({page, go, palette, rows}) {
    if (webkit) return "only Chromium can hold a finger here"
    await go("/")
    // The server's rows wait, so those of the browser stand, and each letter draws them anew.
    await page.evaluate(() => window.liveSocket.enableLatencySim(1000))
    await palette("Restore test of the back")
    const row = rows.filter({hasText: "Restore test of the backup"}).first()
    await row.waitFor()
    const box = await row.boundingBox(), x = box.x + 60, y = box.y + box.height / 2
    const anew = when => page.evaluate(when => {
      const draw = () => document.querySelector("#palette-query").dispatchEvent(new Event("input", {bubbles: true}))
      when ? window.addEventListener(when, draw, {once: true}) : draw()
    }, when)
    // An iPhone sends no click for a finger whose row was drawn anew. Chromium does, so it is dropped.
    await page.evaluate(() => window.addEventListener("click", event => {
      event.stopImmediatePropagation()
      event.preventDefault()
    }, {capture: true, once: true}))
    await page.evaluate(() => {
      window.clicks_ = {opened: 0, real: 0}
      window.addEventListener("click", event => { if (!event.isTrusted && event.target.closest("[data-rail-target]")) clicks_.opened++ }, true)
      document.addEventListener("click", event => { if (event.isTrusted) clicks_.real++ }, true)
    })
    const finger = await page.context().newCDPSession(page)
    await finger.send("Input.dispatchTouchEvent", {type: "touchStart", touchPoints: [{x, y}]})
    await anew()
    await wait(80)
    await finger.send("Input.dispatchTouchEvent", {type: "touchEnd", touchPoints: []})
    // The browser's own click, late as on a busy page. Search is gone by then.
    await wait(150)
    await page.mouse.click(x, y)
    const clicks = await page.evaluate(() => clicks_)
    must(clicks.opened === 1 && clicks.real === 0, "The row opened " + clicks.opened + " times, and " + clicks.real + " late clicks reached the page")
    // The tap closes Search at once. The thread itself comes as late as all the server sends here.
    await until(() => page.evaluate(() => document.querySelector("#palette").dataset.state !== "open"), "The press on the row did nothing", 2000)
    await page.waitForURL(/\/instances\/buildbox\/chat\//, {timeout: 40000})
  }},
  {name: "palette lists a waiting decision before an exact name", async run({page, ask, other, go, palette, rows}) {
    const {hold} = await ask({ask: "Checkout on narrow screens", question: "Store money as cents from May?"})
    const {hold: there} = await other({ask: "Restore test of the backup", question: "Store money as cents there too?"})
    await go("/")
    await page.locator("[data-request*='there too']").waitFor({state: "attached"})
    await palette("Store money as cents")
    await page.locator("#palette-content[data-named]").waitFor()
    const list = await rows.allInnerTexts()
    must(list.slice(0, 2).every(row => row.includes("Store money as cents ")), "First are " + list.slice(0, 2).join(", "))
    must(list[2]?.includes("Store money as cents"), "The exact name is not next but " + list[2])
    await rows.filter({hasText: "from May"}).click()
    await page.waitForURL(url => url.search.includes(hold))
    must((await ask({holds: true})).holds[hold] === "pending", "The search answered the decision")
    // Left open, they would stand before the thread of that name in every later search.
    await ask({withdraw: "Checkout on narrow screens", hold})
    await other({withdraw: "Restore test of the backup", hold: there})
  }},
  {name: "palette opens its first row with Enter, also one that waits", async run({page, ask, go, palette, rows, key}) {
    const long = "The deploy key of the pipeline changed from one host to another. ".repeat(12)
    const {hold} = await ask({ask: "Checkout on narrow screens", topic: long, question: long})
    await go("/")
    await page.locator("[data-request*='deploy key']").waitFor({state: "attached"})
    const marked = page.locator("[data-palette-row][aria-selected=true]")
    for (const [width, height] of [[390, 844], [760, 900], [1440, 900]]) {
      await page.setViewportSize({width, height})
      await palette("")
      for (const query of ["deploy key", "batch", "payments"]) {
        await page.locator("#palette-query").fill(query)
        await page.locator("#palette-content[data-query='" + query + "'][data-named]").waitFor()
        await page.locator("#palette-searching").waitFor({state: "detached"})
        await wait(300)
        await page.screenshot({path: path.join(proof, "lines-" + query.replace(" ", "-") + "-" + width + ".png")})
        const tall = await rows.evaluateAll(rows => rows.map(row => {
          const range = document.createRange()
          range.selectNodeContents(row.querySelector("button > .flex-1, a > .flex-1"))
          const middles = [...range.getClientRects()].filter(box => box.width > 1 && box.height > 1 && box.height < 30)
            .map(box => box.top + box.height / 2).sort((a, b) => a - b)
          const lines = middles.filter((at, i) => i === 0 || at - middles[i - 1] > 7).length
          return {lines, label: row.innerText.slice(0, 60)}
        }).filter(row => row.lines > 2))
        must(!tall.length, "More than two lines at " + width + " px: " + JSON.stringify(tall))
      }
      await key("Escape")
    }
    await palette("deploy key")
    must(await rows.first().getAttribute("aria-selected") === "true", "The first row is not marked")
    const {hold: late} = await ask({ask: "Load test for the sale", question: "Rotate the deploy key too?"})
    await rows.filter({hasText: "Rotate the deploy key"}).waitFor()
    await page.locator("#palette-searching").waitFor({state: "detached"})
    must((await marked.innerText()).includes("changed from one host"), "A late row took the mark")
    await key("Enter")
    await page.waitForURL(url => url.search.includes(hold))
    // Neither a second Enter nor a held one decides on the card.
    for (let i = 0; i < 3; i++) {
      await wait(200)
      await key("Enter")
    }
    await wait(500)
    const {holds} = await ask({holds: true})
    must(holds[hold] === "pending" && holds[late] === "pending", "Enter answered a decision")
    await ask({withdraw: "Checkout on narrow screens", hold})
    // Left open, it would keep the running thread among those that wait.
    await ask({withdraw: "Load test for the sale", hold: late})
  }},
  {name: "phone search on Home goes to the card that waits", size: "phone", async run({page, ask, other, go, rows}) {
    const mine = await ask({ask: "Checkout on narrow screens", question: "Which harbour gets the crane?"})
    await other({ask: "Restore test of the backup", question: "Which harbour gets the ferry?"})
    for (const [word, at] of [["crane", mine.hold], ["ferry", "#object-peer-buildbox"]]) {
      await go("/")
      await page.locator("[data-request*='" + word + "']").waitFor({state: "attached"})
      await page.locator("#thread-header #page-search").tap()
      await page.locator("#palette-query").fill(word)
      await rows.filter({hasText: word}).first().tap()
      const inSight = async () => {
        const words = await page.locator("#main").getByText(word).filter({visible: true}).all()
        const tops = await Promise.all(words.map(async word => (await word.boundingBox())?.y))
        return page.url().includes(at) && tops.some(y => y >= 50 && y < 600)
      }
      await until(inSight, "The card of the " + word + " is not in sight at " + page.url(), 4000)
      await wait(1000)
      must(await inSight(), "The card of the " + word + " did not stay in sight")
      await page.screenshot({path: path.join(proof, "phone-card-" + word + ".png")})
    }
  }},
  {name: "palette finds a message from last week", async run({go, palette, rows}) {
    await go("/")
    await palette("attempt number")
    await until(() => rows.filter({hasText: "attempt number"}).count(), "No match", 3000)
  }},
  {name: "palette finds a linked machine's message and opens it there", async run({page, go, palette, rows, inView}) {
    await go("/")
    await palette("copies for ninety days")
    const hit = rows.filter({hasText: "Backup policy"}).first()
    await hit.waitFor()
    must((await hit.innerText()).includes("buildbox"), "The hit does not name its machine")
    await page.screenshot({path: path.join(proof, "linked-message-found.png")})
    await hit.click()
    await page.waitForURL(/\/instances\/buildbox\/chat\//)
    await until(() => inView("copies for ninety days"), "The message is not in view", 10000)
    await wait(1000)
    must(await inView("copies for ninety days"), "The message did not stay in view")
    await page.screenshot({path: path.join(proof, "linked-message-open.png")})
  }},
  {name: "palette finds whole words, and nothing inside a word", async run({page, go, palette, rows}) {
    await go("/")
    await palette("")
    const took = []
    const search = async query => {
      const at = Date.now()
      await page.locator("#palette-query").fill(query)
      await page.locator("#palette-content[data-query='" + query + "'][data-named]").waitFor()
      took.push(Date.now() - at)
      await page.locator("#palette-searching").waitFor({state: "detached", timeout: 15000})
      await wait(300)
      return (await rows.allInnerTexts()).map(row => row.replace(/\s+/g, " ").trim())
    }
    for (const [width, height] of [[390, 844], [760, 900], [1440, 900]]) {
      await page.setViewportSize({width, height})
      const shot = name => page.screenshot({path: path.join(proof, "words-" + name + "-" + width + ".png")})
      const stalled = await search("stalled")
      await shot("stalled")
      const backstop = await search("backstop")
      await shot("backstop")
      must(await rows.first().getAttribute("aria-selected") === "true", "The first row for backstop is not marked")
      const nothing = await search("zzqxv nothing")
      await shot("nothing")
      must(!stalled.length, "stalled finds " + stalled[0])
      must(backstop.length === 2 && backstop[0].includes("Retry of the evening import") && backstop[1].includes("Backstops of the harbour wall"),
        "backstop finds " + backstop.join(", "))
      must(!nothing.length, "A word nobody used finds " + nothing[0])
      must(await page.locator("#palette-no-results").isVisible(), "It does not say that nothing matches")
    }
    return took.join(", ") + " ms"
  }},
  {name: "palette names the thread of a found message", async run({go, palette, rows}) {
    await go("/")
    await palette("matches the bank file")
    const hit = rows.filter({hasText: "bank file"}).first()
    await hit.waitFor()
    await until(async () => /Refund report|Store money|Question \d/.test(await hit.innerText()), "The hit does not name its thread")
  }},
  {name: "find in a thread goes to an old message", async run({page, open, key, inView}) {
    await open("Fix duplicate invoice emails")
    await key("ControlOrMeta+f")
    await page.locator("#thread-find-input").fill("attempt number")
    await page.waitForFunction(() => document.querySelector("#thread-find-count")?.textContent.trim() === "1 of 1")
    await key("Enter")
    await until(() => inView("attempt number"), "The message is not in view")
    // The words are marked, so no ring goes around the message. It would start once the scroll ends.
    for (let i = 0; i < 20; i++) {
      must(await page.locator("#entries .o-reveal").count() === 0, "A ring lies around the found message")
      await wait(50)
    }
  }},
  {name: "Cmd and a bracket go back and forward from the message field and over a sheet", async run({page, open, composer, key}) {
    await open("Fix duplicate invoice emails")
    const first = page.url()
    // A Mac from here on: the palette above opens with this system's own key.
    await page.addInitScript(() => {
      Object.defineProperty(navigator, "platform", {value: "MacIntel"})
      Object.defineProperty(navigator, "userAgentData", {value: undefined})
    })
    await page.reload()
    await page.locator(".phx-connected").first().waitFor()
    await composer.waitFor()
    await press(page.locator("a[data-thread-row]:visible", {hasText: "Question 1"}).first())
    await until(() => page.url() !== first, "The second thread did not open")
    const second = page.url()
    await wait(800)
    await composer.click()
    await key("Meta+[")
    await until(() => page.url() === first, "Back did nothing from the message field")
    await wait(600)
    await composer.click()
    await key("Meta+]")
    await until(() => page.url() === second, "Forward did nothing from the message field")
    await wait(600)
    await page.evaluate(() => window.dispatchEvent(new Event("ontic:toggle-inspector")))
    await page.locator("#thread-inspector").waitFor()
    await key("Meta+[")
    await until(() => page.url() === first, "Back did nothing beside the Inspector")
    await wait(600)
    await page.locator("#thread-rename").click()
    await page.locator("#thread-title-input").fill("Half a name")
    await key("Meta+]")
    await until(() => page.url() === second, "Forward did nothing over a sheet")
    await page.locator("#thread-rename-sheet").waitFor({state: "hidden"})
    await page.locator("#comeback-go").click()
    await until(() => page.url() === first, "The way back to the sheet led elsewhere")
    await until(async () => await page.locator("#thread-title-input").inputValue() === "Half a name", "The typed name is gone")
  }},
  {name: "back returns to the place, the caret and the focus", async run({page, open, composer, threads, fromEnd}) {
    await open("Fix duplicate invoice emails")
    await composer.click()
    await composer.pressSequentially("Half a thought")
    await composer.evaluate(el => el.setSelectionRange(4, 4))
    await page.mouse.move(800, 400)
    for (let i = 0; i < 6; i++) {
      await page.mouse.wheel(0, -500)
      await wait(100)
    }
    await wait(600)
    const before = await fromEnd()
    must(before > 800, "The page did not scroll")
    await press(threads.filter({hasText: "Question 1"}).first())
    await wait(1200)
    await page.goBack()
    await wait(1500)
    const after = await fromEnd()
    must(Math.abs(after - before) < 200, before + " px from the end before, " + after + " px after")
    must(await composer.evaluate(el => el === document.activeElement), "The field lost the focus")
    must(await composer.evaluate(el => el.selectionStart) === 4, "The caret moved")
  }},
  {name: "a held call never takes the Enter of a message", async run({ask, open, composer, key}) {
    await open("Checkout on narrow screens", {bare: true})
    await composer.click()
    await composer.pressSequentially("Use the bottom one")
    const {hold} = await ask({hold: "Checkout on narrow screens", command: "git push --force origin fix/pay"})
    await wait(500)
    must(await composer.evaluate(el => el === document.activeElement), "The field lost the focus")
    await key("Enter")
    await wait(1000)
    must((await ask({holds: true})).holds[hold] === "pending", "Enter decided the held call")
  }},
  {name: "a question from another agent leaves the draft alone", async run({ask, open, composer}) {
    await open("Fix duplicate invoice emails")
    await composer.fill("Half a thought")
    await composer.click()
    await ask({ask: "Checkout on narrow screens", question: "Keep the old retries?"})
    await wait(1500)
    must(await composer.inputValue() === "Half a thought", "The text changed")
    must(await composer.evaluate(el => el === document.activeElement), "The field lost the focus")
  }},
  {name: "a question from another agent shows in the open thread", async run({ask, page, open, composer}) {
    await open("Fix duplicate invoice emails")
    await composer.fill("Half a thought")
    await ask({ask: "Checkout on narrow screens", question: "How long do we retry?"})
    const line = page.locator("#question-line [data-question]:visible")
    await line.filter({hasText: "How long do we retry?"}).waitFor({timeout: 5000})
    await line.getByRole("button", {name: /Answer/}).click()
    await page.locator("#shell-quick-act-sheet").getByRole("button", {name: "One day"}).click()
    await page.locator("#shell-quick-act-sheet").waitFor({state: "detached"})
    must(await composer.inputValue() === "Half a thought", "The text changed")
    await until(() => composer.evaluate(el => el === document.activeElement), "The field did not get the focus back", 2000)
  }},
  {name: "a thread an agent opened waits folded under its opener, counted", async run({page, go, threads}) {
    await go("/")
    const top = threads.filter({hasText: "Load test"})
    const child = threads.filter({hasText: "Queue length under load"})
    await top.waitFor()
    const id = await top.getAttribute("id")
    const count = page.locator("#tree-count-" + id)
    await count.waitFor()
    must(Number((await count.innerText()).trim()) > 0, "It counts " + await count.innerText())
    must(await child.count() === 0, "The thread below shows without a click")
    await count.click()
    await child.waitFor({timeout: 4000})
    // This browser keeps it unfolded.
    const below = (await child.getAttribute("id")).slice("thread-row-".length)
    await page.evaluate(slug => localStorage.setItem("ontic:draft:" + slug, JSON.stringify({text: "Half"})), below)
    await go("/")
    await child.waitFor({timeout: 4000})
    await child.locator("[data-draft]").waitFor({timeout: 4000})
    must(await top.locator("[data-draft]").count() === 0, "An unfolded row wears the draft of the one below")
    await page.locator("#tree-fold-" + id).click()
    await until(async () => await child.count() === 0, "It does not fold", 4000)
    await top.locator("[data-draft]").waitFor({timeout: 4000})
    await page.evaluate(slug => localStorage.removeItem("ontic:draft:" + slug), below)
    must(new URL(page.url()).pathname === "/", "A click on the tree opened " + page.url())
  }},
  {name: "a busy branch stays unfolded in a browser that kept many", async run({page, go, threads}) {
    await go("/")
    // Written as Ontic did before it kept the time, and far more than the server takes, since
    // the browser lists them in no order.
    await page.evaluate(() => {
      for (let n = 0; n < 900; n++) localStorage.setItem("ontic:tree:thread:0000-" + n, "1")
    })
    await go("/")
    const top = threads.filter({hasText: "Load test"})
    const child = threads.filter({hasText: "Queue length under load"})
    await top.waitFor()
    const id = await top.getAttribute("id")
    await page.locator("#tree-count-" + id).click()
    await child.waitFor({timeout: 4000})
    for (const to of ["/workers", "/", "/workers"]) {
      await page.locator(`a[href="${to}"]:visible`).first().click()
      await page.waitForURL(url => url.pathname === to)
      await connected(page, true)
      await wait(500)
      must(await child.count() === 1, "The branch folds on " + to)
    }
    await go("/workers")
    await child.waitFor({timeout: 4000})
    const kept = await page.evaluate(() => Object.keys(localStorage).filter(key => key.startsWith("ontic:tree:")).length)
    must(kept <= 200, "The browser keeps " + kept)
  }},
  {name: "a branch stays unfolded when the browser loses what it stores", async run({page, go, threads}) {
    // As WebKit does when it cannot write its file: no error, and the key is gone.
    await page.addInitScript(() => {
      const set = Storage.prototype.setItem
      Storage.prototype.setItem = function (...pair) { if (this !== localStorage) set.apply(this, pair) }
    })
    await go("/")
    const top = threads.filter({hasText: "Load test"})
    const child = threads.filter({hasText: "Queue length under load"})
    await top.waitFor()
    await page.locator("#tree-count-" + await top.getAttribute("id")).click()
    await child.waitFor({timeout: 4000})
    await page.locator('a[href="/workers"]:visible').first().click()
    await page.waitForURL(url => url.pathname === "/workers")
    await child.waitFor({timeout: 4000})
    await go("/workers")
    await child.waitFor({timeout: 4000})
  }},
  {name: "a branch folds and unfolds for good when the browser keeps an old copy", async run({page, go, threads}) {
    await go("/")
    const top = threads.filter({hasText: "Load test"})
    const child = threads.filter({hasText: "Queue length under load"})
    await top.waitFor()
    const fold = page.locator("#tree-fold-" + await top.getAttribute("id"))
    await fold.click()
    await child.waitFor({timeout: 4000})
    // Stored while the browser still could. From here on it takes no write and no removal, and
    // says nothing. A new start of the app has only that copy.
    await page.evaluate(() => sessionStorage.clear())
    await page.addInitScript(() => {
      for (const act of ["setItem", "removeItem"]) {
        const real = Storage.prototype[act]
        Storage.prototype[act] = function (...pair) { if (this !== localStorage) real.apply(this, pair) }
      }
    })
    await go("/")
    await child.waitFor({timeout: 4000})
    const holds = async open => {
      const says = "The branch is " + (open ? "folded" : "open") + " again on "
      await page.locator('a[href="/workers"]:visible').first().click()
      await page.waitForURL(url => url.pathname === "/workers")
      await connected(page, true)
      await wait(500)
      must(await child.count() === (open ? 1 : 0), says + "the next page")
      await go("/")
      await wait(500)
      must(await child.count() === (open ? 1 : 0), says + "a reload")
    }
    await fold.click()
    await until(async () => await child.count() === 0, "It does not fold", 4000)
    await holds(false)
    await fold.click()
    await child.waitFor({timeout: 4000})
    await holds(true)
  }},
  {name: "a branch folded in one tab stays folded in the other after a reload", async run({page, go, threads}) {
    await go("/")
    const child = threads.filter({hasText: "Queue length under load"})
    const fold = "#tree-fold-" + await threads.filter({hasText: "Load test"}).getAttribute("id")
    await page.locator(fold).click()
    await child.waitFor({timeout: 4000})
    const other = await page.context().newPage()
    await other.goto(page.url())
    await other.locator(fold + "[aria-expanded=true]").click()
    await other.locator(fold + "[aria-expanded=false]").waitFor({timeout: 4000})
    await wait(500)
    await go("/")
    await page.locator(fold + "[aria-expanded=false]").waitFor({timeout: 4000})
    must(await child.count() === 0, "The branch is open again")
    // Unfolded here later, it opens in the tab that folded it too.
    await page.locator(fold).click()
    await child.waitFor({timeout: 4000})
    await wait(500)
    await other.reload()
    await other.locator(fold + "[aria-expanded=true]").waitFor({timeout: 4000})
    await other.close()
  }},
  {name: "a lost connection keeps the trees unfolded", cuttable: true, async run({page, go, threads, line}) {
    await go("/")
    const top = threads.filter({hasText: "Load test"})
    const child = threads.filter({hasText: "Queue length under load"})
    await top.waitFor()
    await page.locator("#tree-count-" + await top.getAttribute("id")).click()
    await child.waitFor({timeout: 4000})
    line.cut()
    await connected(page, false)
    await line.plug()
    await connected(page, true)
    await wait(1500)
    await child.waitFor({timeout: 4000})
    await go("/")
    await child.waitFor({timeout: 4000})
  }},
  {name: "phone unfolds a tree with a finger", size: "phone", async run({page, go, threads}) {
    await go("/threads")
    const top = threads.filter({hasText: "Load test"})
    const child = threads.filter({hasText: "Queue length under load"})
    await top.waitFor()
    const id = await top.getAttribute("id")
    for (const part of ["#tree-fold-", "#tree-count-", "#"]) {
      const [wide, high] = await page.locator(part + id).evaluate(reached)
      must(wide >= 44 && high >= 44, part + " takes a finger on " + wide + " by " + high)
    }
    await page.locator("#tree-count-" + id).tap()
    await child.waitFor({timeout: 4000})
    await page.screenshot({path: path.join(proof, "phone-tree.png")})
    await page.locator("#tree-fold-" + id).tap()
    await until(async () => await child.count() === 0, "It does not fold", 4000)
    await top.tap()
    await page.waitForURL(/\/chat\//)
  }},
  {name: "phone unfolds a stuck row beside its buttons", size: "phone", async run({page, go, threads}) {
    await go("/threads")
    const top = threads.filter({hasText: "Nightly price sync"})
    await top.waitFor()
    const id = await top.getAttribute("id")
    for (const part of ["#tree-count-" + id, "#" + id + "-dismiss", "#" + id + "-retry"]) {
      const [wide, high] = await page.locator(part).evaluate(reached)
      must(wide >= 40 && high >= 44, part + " takes a finger on " + wide + " by " + high)
    }
    await page.locator("#tree-count-" + id).tap()
    await threads.filter({hasText: "Fetch the rates"}).waitFor({timeout: 4000})
    await page.screenshot({path: path.join(proof, "phone-stuck-tree.png")})
  }},
  {name: "a project thread with an unread reply is listed", async run({page, go, threads, open}) {
    await go("/")
    const row = threads.filter({hasText: "Refund report"})
    await until(() => row.count(), "It is not in the inbox", 4000)
    // Read, it moves to Recent.
    await open("Refund report off by one cent")
    await wait(1000)
    await go("/")
    await until(() => page.locator("#rail-quiet").filter({has: row}).count(), "It is not in Recent once read", 4000)
    must(await page.locator("#rail-needs-you").filter({has: row}).count() === 0, "It still needs the owner once read")
    await page.locator("#rail-filter").getByText("All", {exact: true}).click()
    await until(() => row.count(), "It is not under All", 4000)
  }},
  {name: "a thread that works on stays out of Needs you until its reply is there", async run({page, ask, other, go, threads}) {
    const title = "Count the parcels"
    for (const machine of [ask, other]) {
      await machine({start: title})
      await wait(700)
      await machine({say: title, text: "How many are left?"})
      await wait(1500)
    }
    await go("/")
    const rows = threads.filter({hasText: title})
    const up = page.locator("#rail-needs-you").locator(rows)
    await until(async () => await up.count() === 2, "A finished reply is not in Needs you", 20000)
    for (const machine of [ask, other]) await machine({say: title, text: "Count them until I say stop."})
    await until(async () => await rows.and(page.locator("[data-presence=working]")).count() === 2, "The two do not work", 20000)
    must(await up.count() === 0, "A working thread is in Needs you")
    must(await rows.filter({hasText: "New reply"}).count() === 2, "A working thread lost the dot of its unread reply")
    await page.screenshot({path: path.join(proof, "needs-you.png")})
  }},
  {name: "Skip on Home clears a linked machine's card for good", async run({page, go}) {
    await go("/")
    // It stands closed among what can wait, and opens in its place.
    const row = page.locator("#waiting-index > li[id^='waiting-row-peer-buildbox--item']").filter({hasText: "Write your 10 questions"})
    await row.locator("[id$='-open']").first().click()
    await row.getByRole("button", {name: "Skip"}).click()
    await until(async () => await row.count() === 0, "The skipped card stays on Home", 15000)
    await go("/")
    await page.locator("#act-nav-home").waitFor()
    must(await row.count() === 0, "The skipped card is back after a reload")
  }},
  {name: "Mark replies read reads both machines' replies, and Undo brings them back", async run({page, go}) {
    await go("/projects")
    const replies = page.locator("#rail-needs-you a[data-thread-row]:not([data-presence=waiting]):not([data-presence=stuck])")
    const there = replies.and(page.locator("[id^=peer-thread-]"))
    await until(() => there.count(), "No reply from the linked machine", 20000)
    const before = await replies.count()
    await page.locator("#rail-mark-replies").click()
    await until(async () => await replies.count() === 0, "A reply is still unread", 15000)
    await page.locator("#toast-info").getByRole("button", {name: "Undo"}).click()
    await until(async () => await replies.count() === before, "Undo left a reply read", 15000)
  }},
  {name: "a linked thread shows the text of a fact there", async run({page, open}) {
    await open("Payments lead")
    const chip = page.locator("#entries [data-chip]").first()
    await chip.waitFor()
    await chip.scrollIntoViewIfNeeded()
    await page.screenshot({path: path.join(proof, "linked-fact.png")})
    const words = (await chip.innerText()).trim()
    // The sentence names the plan, so the chip says the rest, as in a thread here.
    must(words === "daily before the bank opens", "The chip reads " + words)
  }},
  {name: "a linked thread shows the lines between its messages", async run({page, open}) {
    await open("Compare the price lists")
    await page.getByText("Now I share the work out.").first().waitFor()
    for (const [width, height] of [[1280, 900], [390, 844]]) {
      await page.setViewportSize({width, height})
      await wait(500)
      await page.screenshot({path: path.join(proof, "linked-lines-" + width + ".png")})
    }
    await page.setViewportSize({width: 1280, height: 900})
    const fresh = page.locator("#entries [id^=continuity-divider]", {hasText: "Carried"})
    await fresh.getByRole("button", {name: "View memory"}).waitFor({timeout: 10000})
    await fresh.scrollIntoViewIfNeeded()
    await page.screenshot({path: path.join(proof, "linked-fresh.png")})
    // One that answered wears its mark and counts as a message.
    await page.locator("#entries [data-helper=answered]", {hasText: "Claude Opus answered."}).waitFor({timeout: 10000})
    await page.locator("[data-entry=compact-divider] a").click()
    await page.locator("#compact-summary strong", {hasText: "three price lists"}).waitFor({timeout: 10000})
    await page.screenshot({path: path.join(proof, "linked-summary.png")})
    await page.locator("#compact-close").click()
    await page.locator("#compact-drawer").waitFor({state: "detached"})
    const swarm = page.locator("#entries [data-entry=swarm]", {hasText: "Swarm on one price list for all shops"})
    await swarm.waitFor({timeout: 10000})
    must(await swarm.locator("li").count() === 2, "The card of the swarm does not list its two members")
    // A worker that broke has its card, as in a thread here, and Peek.
    const cards = page.locator("#entries section[id^=worker-line-]")
    const [none, early] = ["Read the paper lists", "Count the paper lists"].map(title => cards.filter({hasText: title}))
    await none.getByText("The folder is gone.").waitFor()
    must(await none.getByRole("link", {name: "Open thread"}).count() === 0, "A worker without a thread has a link")
    await early.getByText("Quota used up").first().waitFor()
    for (const [size, width, height] of [["desk", 1280, 900], ["phone", 390, 844]]) {
      await page.setViewportSize({width, height})
      await early.getByRole("button", {name: "Peek"}).scrollIntoViewIfNeeded()
      await wait(400)
      await page.screenshot({path: path.join(proof, "linked-failed-worker-" + size + ".png")})
      const wide = await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)
      must(wide <= 0, "The cards scroll sideways by " + wide)
      await early.getByRole("button", {name: "Peek"}).click()
      const peek = page.locator("#worker-peek-drawer")
      await peek.getByText("Count the paper lists").first().waitFor()
      await peek.getByText("Asking buildbox.").waitFor({state: "detached"})
      await wait(400)
      await page.screenshot({path: path.join(proof, "linked-peek-" + size + ".png")})
      await page.locator("#worker-peek-close").click()
      await peek.waitFor({state: "detached"})
    }
    await page.setViewportSize({width: 1280, height: 900})
    await early.getByRole("link", {name: "Open thread"}).click()
    await page.waitForURL(/\/instances\/buildbox\/chat\/lists-2/)
    await page.locator("#thread").getByText("Count the paper lists").filter({visible: true}).first().waitFor()
    await page.screenshot({path: path.join(proof, "linked-lines-worker.png")})
  }},
  {name: "a linked thread shows the pull request it watches", async run({page, open}) {
    await open("Open the new till")
    await page.getByText("I watch the pull request.").first().waitFor()
    for (const [width, height] of [[1280, 900], [390, 844]]) {
      await page.setViewportSize({width, height})
      await wait(1500)
      await page.screenshot({path: path.join(proof, "linked-pr-" + width + ".png")})
    }
    await page.setViewportSize({width: 1280, height: 900})
    const card = page.locator("#entries [data-pr-receipt]")
    await card.waitFor({timeout: 10000})
    must((await card.innerText()).includes("Watching acme/payments-api #41"), "The card reads " + await card.innerText())
    await card.locator("[data-check-strip]").click()
    await page.locator("#thread-inspector").getByText("payments-api").first().waitFor()
    await wait(500)
    await page.screenshot({path: path.join(proof, "linked-pr-ledger.png")})
  }},
  {name: "a linked thread shows what a turn rests on and what a running one thinks", async run({page, open}) {
    const sizes = async name => {
      for (const [width, height] of [[1280, 900], [390, 844]]) {
        await page.setViewportSize({width, height})
        await wait(1200)
        await page.screenshot({path: path.join(proof, name + "-" + width + ".png")})
      }
      await page.setViewportSize({width: 1280, height: 900})
      await wait(500)
    }
    const errors = []
    const see = async (where, words) => {
      try { await page.locator(where).filter({hasText: words}).first().waitFor({timeout: 5000}) }
      catch { errors.push(where + " lacks " + words) }
    }
    await open("Opening hours of the shop")
    await sizes("linked-rests-line")
    await see("#entries [data-citation-receipt]", "1 fact cited")
    await page.locator("#entries a[href*='evidence=']").last().click()
    await page.locator("#evidence-work").waitFor()
    await page.locator("#citation-context summary").click({timeout: 3000}).catch(() => {})
    await sizes("linked-rests-drawer")
    await see("#cited-facts", "Closing time: 18:00 on weekdays")
    await see("#context-facts", "Lunch break")
    await see("#evidence-facts", "Closing time in summer")
    await open("Tide table for May", {bare: true})
    await page.locator("#work-row").waitFor()
    await sizes("linked-thinks")
    await see("#work-evidence", "2 steps")
    await see("#linked-thought", "High water comes")
    const line = page.locator("#linked-thought-toggle")
    if (await line.count()) {
      const was = await line.innerText()
      await until(async () => await line.innerText() !== was, "The line of thinking stands still")
      await line.click()
      await see("#linked-thought-body", "1 minutes later")
      await sizes("linked-thought-open")
      await line.click()
      await page.locator("#work-evidence").click()
      await see("#evidence-work", "tides.csv")
      await see("#work-evidence[aria-expanded=true]", "2 steps")
    }
    must(!errors.length, errors.join("; "))
  }},
  {name: "a linked thread in a hidden window keeps its reply unread", async run({page, other, open}) {
    const unread = async () => (await other({unread: "Garden lead"})).unread
    const window = hidden => page.evaluate(hidden => {
      Object.defineProperty(document, "hidden", {configurable: true, get: () => hidden})
      document.dispatchEvent(new Event("visibilitychange"))
    }, hidden)
    await open("Garden lead", {bare: true})
    await until(async () => !await unread(), "The open thread stays unread")
    await window(true)
    const had = await page.getByText("Done. The lock wait").count()
    await other({say: "Garden lead", text: "Are the beds ready?"})
    await until(async () => await page.getByText("Done. The lock wait").count() > had, "No reply came", 20000)
    await until(unread, "The hidden window read the reply")
    await wait(1500)
    must(await unread(), "The hidden window read the reply after a while")
    await window(false)
    await until(async () => !await unread(), "The window in view does not read the reply")
  }},
  {name: "a linked thread's tabs answer here, and its words go to a linked lead", async run({page, open}) {
    await open("Pump installed")
    const pane = page.locator("#thread-inspector")
    await page.evaluate(() => window.dispatchEvent(new Event("ontic:toggle-inspector")))
    for (const [tab, says] of [["ledger", "Watch PR"], ["context", "External writes"], ["usage", "This thread"]]) {
      await page.locator("#inspector-tabs-" + tab).click()
      await pane.getByText(says).first().waitFor()
    }
    await pane.getByRole("button", {name: /^Details of/}).first().click()
    await pane.getByText("Signed in on buildbox").first().waitFor()
    const pick = async item => {
      await page.locator("#thread-more-toggle").click()
      await page.locator(item).click()
    }
    await pick("#artifacts-toggle")
    await page.locator("#artifacts-empty", {hasText: "Nothing made in this thread yet."}).waitFor()
    await page.locator("#artifacts-find").click()
    await page.locator("#artifacts-filter-all").waitFor()
    await pick("#diff-drawer-toggle")
    await page.locator("#diff-drawer").getByText("valve.md").first().click()
    await page.locator("#diff-drawer").getByText("Open it by hand once a month.").waitFor()
    await page.keyboard.press("Escape")

    await page.locator("[id^=msg-][id$=-more]").first().click()
    await page.getByText("Send to another agent").first().click()
    await page.getByPlaceholder("Find an agent or thread").filter({visible: true}).fill("Garden lead")
    // A press while the list still filters would meet a row that moves away.
    const found = page.locator("#forward-message-targets [role=option]")
    await until(async () => await found.count() === 1, "The list does not filter")
    await found.click()
    await page.locator("#forward-message-targets [aria-selected=true]").waitFor().catch(() => must(false, "The press picked nobody"))
    await page.getByRole("button", {name: "Open Garden lead"}).click()
    await page.waitForURL(/\/instances\/buildbox\/chat\//)
    await page.locator("#composer").getByText("Batch 1 is done.").waitFor()
  }},
  {name: "a message a linked machine takes too long for stays with its thread", async run({page, open, threads, composer, key, go, freeze}) {
    const text = "Only for the restore test", said = page.locator("#entries", {hasText: text})
    await open("Restore test of the backup", {bare: true})
    const asked = new URL(page.url()).pathname
    freeze(true)
    try {
      await composer.fill(text)
      await key("Enter")
      await said.waitFor()
      await threads.filter({hasText: "Garden lead"}).first().click()
      await page.waitForURL(url => /\/instances\/buildbox\/chat\//.test(url) && url.pathname !== asked)
      for (let n = 0; n < 10; n++) {
        must(!await said.count(), "The message stands in the thread they went to")
        await wait(1000)
      }
      must(await composer.inputValue() === "", "The words are in the field of the thread they went to")
      await go(asked)
      await said.getByText("Sends when buildbox is back").waitFor()
    } finally { freeze(false) }
    await until(async () => !await page.getByText("Sends when buildbox is back").count(), "The message still waits", 60000)
    must(await page.locator("[data-entry=you]", {hasText: text}).count() === 1, "The message is not in its thread once")
  }},
  {name: "a linked thread says what did not come, and Retry reads it", async run({page, open, go, key, freeze}) {
    const shot = async name => {
      for (const [width, height] of [[1280, 900], [390, 844]]) {
        await page.setViewportSize({width, height})
        await wait(400)
        await page.screenshot({path: path.join(proof, "linked-" + name + "-" + width + ".png")})
        const failed = page.locator("#earlier-failure")
        if (await failed.count()) must(!await underPill(failed), "The pill lies over what failed at " + width + " px")
      }
      await page.setViewportSize({width: 1280, height: 900})
    }
    await open("Count the spring stock")
    const earlier = page.locator("#show-earlier"), run = page.locator("#permission-switch")
    const on = await run.getAttribute("aria-checked")
    await key("ControlOrMeta+Shift+a")
    await until(async () => await run.getAttribute("aria-checked") !== on, "The shortcut does not switch Run free")
    await key("ControlOrMeta+Shift+a")
    await until(async () => await run.getAttribute("aria-checked") === on, "The shortcut does not switch it back")
    freeze(true)
    try {
      await earlier.click()
      const line = page.getByText("Could not load earlier messages from buildbox.")
      await line.waitFor({timeout: 30000}).catch(() => {})
      await page.locator("#main").evaluate(el => el.scrollTo(0, 0))
      await wait(3000)
      await shot("earlier-failed")
      await page.getByText("Could not load earlier messages from buildbox.").waitFor({timeout: 5000})
    } finally { freeze(false) }
    const rows = await page.locator("[data-entry]").count()
    await until(async () => {
      if (await page.locator("#retry-earlier").count()) await page.locator("#retry-earlier").click({timeout: 1000}).catch(() => {})
      return await page.locator("[data-entry]").count() > rows
    }, "Retry reads nothing", 30000)

    await go("/instances/buildbox/chat/no-such-thread")
    await wait(3000)
    await shot("gone")
    await page.getByText("buildbox has no thread called no-such-thread.").waitFor({timeout: 5000})
  }},
  {name: "a machine filter shows only that machine", async run({page, go, threads}) {
    await go("/")
    await page.locator("#rail button", {hasText: "buildbox"}).first().click()
    await until(async () => await threads.filter({hasText: "Question"}).count() === 0, "Threads of the other machine show", 3000)
    must(await threads.filter({hasText: "Payments lead"}).count(), "Its idle thread is missing")
  }},
  {name: "a machine filter sets the open thread of another machine apart", async run({page, open}) {
    await open("Load test for the sale", {bare: true})
    const apart = page.locator("#rail-elsewhere")
    must(await apart.count() === 0, "It stands apart with no filter")
    await page.locator("#rail-machines button", {hasText: "buildbox"}).first().click()
    await apart.getByText("Open on another machine").waitFor()
    must(await apart.locator("a[aria-current=page]", {hasText: "Load test"}).count() === 1, "The open thread is not under it")
    await page.screenshot({path: path.join(proof, "filter-apart.png")})
  }},
  {name: "a project shows every machine's threads and leads", async run({page, go}) {
    await go("/projects/payments-api")
    await page.locator("#project-threads", {hasText: "Load test for the sale"}).waitFor()
    await page.locator("#project-threads", {hasText: "Restore test of the backup"}).waitFor()
    await page.locator("#lead-place button", {hasText: "buildbox"}).first().click()
    await page.locator("#lead-place a", {hasText: "Open chat"}).filter({visible: true}).click()
    await page.waitForURL(/\/instances\/buildbox\/chat\//)
  }},
  {name: "a double click on New thread makes one thread", async run({page, go}) {
    const count = async () => {
      await go("/projects/payments-api")
      await page.locator("#project-threads").waitFor()
      const more = page.locator("#project-threads-more")
      if (await more.isVisible()) await more.click()
      await wait(400)
      return page.locator("[id^=project-thread-]:visible").count()
    }
    const before = await count()
    await page.locator("#new-thread").dblclick()
    await page.waitForURL(/\/chat\//)
    await wait(800)
    const made = await count() - before
    must(made === 1, made + " threads")
  }},
  {name: "phone says New thread beside the arrow, and a long name gives way", size: "phone", async run({page, go}) {
    await go("/projects/payments-api")
    for (const [name, whole] of [["laptop", true], ["warehouse-build-2", false]]) {
      const [words, tag] = await page.locator("#new-thread").evaluate((e, name) => {
        const tag = e.querySelector("[data-instance]")
        tag.lastElementChild.textContent = name
        const box = e.getBoundingClientRect()
        const inside = part => {
          const at = part.getBoundingClientRect()
          return at.left >= box.left && at.right <= box.right && at.bottom <= box.bottom && at.top >= box.top
        }
        return [inside(e.querySelector(".size-4").nextElementSibling), inside(tag)]
      }, name)
      await page.screenshot({path: path.join(proof, "phone-new-thread-" + name + ".png")})
      must(words, "New thread is cut beside " + name)
      must(tag === whole, name + (whole ? " is gone" : " stands outside or squeezes Chat"))
      must(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth), "The page is wider than the phone")
    }
  }},
  {name: "a linked thread the owner leads from becomes the project's lead", async run({other, page, go, palette}) {
    const before = await other({sessions: true})
    await go("/projects/garden")
    await page.locator("#project-threads a", {hasText: "Garden lead"}).click()
    await page.waitForURL(/\/instances\/buildbox\/chat\//)
    const lead = page.url()
    // Beside the workbench the head is narrow, and Session info stands in More.
    const info = page.locator("#thread-info")
    if (await info.isVisible()) await info.click()
    else {
      await page.locator("#thread-more-toggle").click()
      await page.locator("#more-thread-info").click()
    }
    await page.locator("#thread-lead").waitFor()
    for (const width of [390, 760, 1440]) {
      await page.setViewportSize({width, height: 900})
      await wait(400)
      await page.screenshot({path: path.join(proof, "lead-make-" + width + ".png")})
    }
    await page.locator("#thread-lead").click()
    await page.getByText("This thread is the PM of Garden on buildbox now.").waitFor()
    await page.locator("#thread-lead").waitFor({state: "detached"})

    await go("/projects/garden")
    await page.locator("#lead-place", {hasText: "buildbox"}).waitFor()
    for (const width of [390, 760, 1440]) {
      await page.setViewportSize({width, height: 900})
      await wait(400)
      await page.screenshot({path: path.join(proof, "lead-thread-" + width + ".png")})
    }
    await page.locator("#lead-place button", {hasText: "buildbox"}).first().click()
    await page.locator("#lead-place a", {hasText: "Open chat"}).filter({visible: true}).click()
    await page.waitForURL(lead)
    await go("/")
    await palette("Garden lead")
    await page.keyboard.press("Enter")
    await page.waitForURL(lead)

    const there = await other({sessions: true})
    must(there.sessions === before.sessions, "Leading started " + (there.sessions - before.sessions) + " conversations")
  }},
  {name: "a sidebar row holds still under the pointer and the keyboard", async run({page, go}) {
    await go("/")
    const rows = page.locator("#rail .o-triage-row:visible")
    const look = row => row.evaluate(el => {
      const name = el.querySelector("[data-name]").getBoundingClientRect()
      const boxes = [...el.querySelectorAll("a > *, .o-row-actions")].filter(e => e.getClientRects().length).length
      return [el.offsetHeight, name.left - el.getBoundingClientRect().left, name.width, name.height, boxes].join(" ")
    })
    for (let i = 0; i < Math.min(await rows.count(), 30); i++) {
      const row = rows.nth(i)
      await page.mouse.move(700, 5)
      await row.scrollIntoViewIfNeeded()
      const still = await look(row)
      await row.hover()
      must(await look(row) === still, "Row " + i + " moved under the pointer: " + still + ", then " + await look(row))
      await page.mouse.move(700, 5)
      await row.locator("a").first().focus()
      await page.keyboard.press("Shift")
      must(await look(row) === still, "Row " + i + " moved under the keyboard: " + still + ", then " + await look(row))
    }
    must(await page.locator("#rail [id$='-stop']").count() === 0, "A row has Stop")
  }},
  {name: "Select mode moves no row, and Escape ends it before it stops a turn", async run({page, go}) {
    await go("/")
    await page.locator("#rail a[data-thread-row][data-presence=working]:visible").first().click()
    await page.locator("#composer-stop:visible").waitFor()
    const places = () => page.locator("#rail .o-triage-row:visible").evaluateAll(rows => rows.map(row => {
      const box = row.getBoundingClientRect(), name = row.querySelector("[data-name]").getBoundingClientRect()
      return [box.top, box.height, name.left, name.width].join(" ")
    }).join("|"))
    // Select scrolls with the list, and the working thread may stand far below it.
    await page.locator("#rail-select").scrollIntoViewIfNeeded()
    await page.mouse.move(700, 5)
    // Select stands in the list, which scrolls.
    await page.locator("#rail-select").scrollIntoViewIfNeeded()
    const before = await places()
    await page.locator("#rail-select").click()
    await page.locator("#rail-select-bar").waitFor()
    must(await places() === before, "Entering Select mode moved a row")
    await page.locator("#composer-input").focus()
    await page.keyboard.press("Escape")
    await page.locator("#rail-select-bar").waitFor({state: "detached"})
    must(await page.locator("#composer-stop").isVisible(), "Escape stopped the turn")
    must(await places() === before, "Leaving Select mode moved a row")
  }},
  {name: "Select mode settles threads of two machines, and one Undo brings them back", async run({page, go}) {
    await go("/")
    await page.locator("#rail a[id^=peer-thread-buildbox]:visible").first().waitFor()
    await page.locator("#rail-select").click()
    const picks = ["#rail input[id^=thread-row-]:visible", "#rail input[id^=peer-thread-buildbox]:visible"]
    const rows = []
    for (const pick of picks) {
      const box = page.locator(pick).first()
      rows.push((await box.getAttribute("id")).replace(/-pick$/, ""))
      await box.click()
    }
    await page.locator("#rail-select-bar-settle", {hasText: "Settle 2"}).click()
    await page.locator("#toast-info", {hasText: "Settled 2 threads."}).waitFor()
    for (const id of rows) await page.locator("#" + id).waitFor({state: "detached"})
    await page.locator("#toast-info-undo").click()
    for (const id of rows) await page.locator("#" + id).waitFor()
    await page.keyboard.press("Escape")
  }},
  {name: "the Select bar keeps its four buttons on one line in the narrowest sidebar", async run({page, go}) {
    await go("/")
    for (const width of [260, 296]) {
      await page.evaluate(width => localStorage.setItem("ontic:rail-width", width), width)
      await go("/")
      await page.locator("#rail-select").click()
      // The widest the bar gets: a pinned thread picked alone reads Unpin.
      await page.locator("#rail-pins input[id$=-pick]").first().click()
      await page.locator("#rail-select-bar-pin", {hasText: "Unpin"}).waitFor()
      const cut = await page.locator("#rail-select-bar").evaluate(bar => {
        const edge = bar.getBoundingClientRect()
        const buttons = [...bar.querySelectorAll("button:not([role=menuitem])")].map(b => b.getBoundingClientRect())
        return buttons.some(b => b.right > edge.right || b.left < edge.left || b.top !== buttons[0].top)
      })
      must(!cut, "At " + width + " px a button crosses the edge of the bar or wraps")
      await page.keyboard.press("Escape")
    }
    await page.evaluate(() => localStorage.removeItem("ontic:rail-width"))
  }},
  // The button with its count takes Activity's place, and More has Activity until nothing waits.
  // The machine's name gives way first, and never the presence word.
  {name: "the phone header of a linked thread shows what waits in it", async run({page, open, other, go}) {
    const title = "Restore test of the backup"
    await other({quiet: title})
    await other({say: title, text: "Which shelf is next? Look at every box of the store."})
    await wait(1500)
    await open(title, {bare: true})
    const place = new URL(page.url()).pathname, seen = id => page.locator(id).isVisible()
    await page.setViewportSize({width: 390, height: 844})
    await wait(300)
    // One button leads to all that stands beside a thread, also with nothing waiting.
    must(await seen("#workbench-toggle"), "With nothing waiting the header has no way to the workbench")
    await other({ask: title, topic: "The crane", question: "Who looks after it from May?"})
    await page.locator("#workbench-toggle[aria-label='Workbench, 1 waiting']").waitFor({state: "attached"})
    const wrong = []
    for (const colorScheme of ["light", "dark"]) {
      await page.emulateMedia({colorScheme})
      for (const long of [false, true]) for (const width of [390, 360]) {
        await page.setViewportSize({width, height: 844})
        await go(place)
        await page.locator("#entries[data-thread-ready=true]").waitFor({state: "attached"})
        if (long) await page.evaluate(() => {
          document.getElementById("thread-title").textContent = "Restore every copy of the harbour's old ledgers before the spring count"
          const walk = document.createTreeWalker(document.getElementById("thread-instance"), NodeFilter.SHOW_TEXT)
          while (walk.nextNode()) if (walk.currentNode.data.includes("buildbox")) walk.currentNode.data = "harbour-workshop-build-machine-two"
        })
        await wait(400)
        const at = [width, colorScheme, long ? "long" : "short"].join("-")
        await page.locator("#thread-header").screenshot({path: path.join(proof, "waits-header-" + at + ".png")})
        if (!long) await page.screenshot({path: path.join(proof, "waits-" + at + ".png")})
        const miss = await page.locator("#thread-header").evaluate(head => {
          const box = el => el.getBoundingClientRect(), all = ["thread-back", "workbench-toggle", "thread-more-toggle"].map(id => document.getElementById(id))
          const covered = all.filter(el => { const r = box(el); return !r.width || r.right > innerWidth || !el.contains(document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2)) }).map(el => el.id)
          const state = box(document.getElementById("thread-state")), line = box(document.getElementById("thread-state").parentElement)
          if (state.right > line.right + 1 || state.right > box(all[1]).left + 1) covered.push("the presence word is cut")
          if (document.documentElement.scrollWidth > innerWidth || head.scrollWidth > head.clientWidth) covered.push("it is wider than the phone")
          return covered.join(", ")
        })
        if (miss) wrong.push(at + ": " + miss)
      }
    }
    must(!wrong.length, wrong.join(" | "))
    await page.locator("#thread-more-toggle").click()
    await page.locator("#thread-more-activity").click()
    await page.waitForURL(/evidence=latest/)
    await page.locator(".o-inspector:visible").first().waitFor()
    await go(place)
    await page.locator("#workbench-toggle").click()
    await page.locator("#thread-workbench[data-state=open]", {hasText: "The crane"}).waitFor()
    await page.emulateMedia({colorScheme: "light"})
  }},
  {name: "phone finds the last turn in More", size: "phone", async run({page, open}) {
    const mine = page.locator("#entries [data-entry=you]").last()
    const landed = async () => {
      await mine.waitFor({timeout: 20000})
      await until(() => mine.evaluate(el => {
        const top = el.getBoundingClientRect().top
        return top >= document.querySelector("#thread-top").getBoundingClientRect().bottom - 1 && top < document.querySelector("#composer-dock").getBoundingClientRect().top
      }), "Their last message is not in view")
    }
    for (const title of ["Read the old books", "Read the bank's books"]) {
      await open(title)
      must(!await page.locator("#thread-header button", {hasText: "Last turn"}).count(), "The header has Last turn: " + title)
      // The page may not hold a message of theirs yet, and Search reads on until it does.
      await page.locator("#thread-more-toggle").click()
      await page.locator("#thread-more-search").click()
      await page.locator("#palette-here button", {hasText: "Last turn"}).click()
      await landed()
      await page.locator("#return-live").click()
      await until(() => page.locator("#main").evaluate(el => el.scrollHeight - el.scrollTop - el.clientHeight < 5), "It is not at the end again")
      await page.locator("#thread-more-toggle").click()
      await page.locator("#turn-index-toggle").click()
      await page.locator("#turn-index-rows button", {hasText: "Last turn"}).click()
      await landed()
    }
  }},
  {name: "nothing in the head of a thread lies over its buttons", async run({page, open}) {
    for (const title of ["Read the old books", "Read the bank's books"]) {
      await open(title)
      for (const width of [1024, 1152, 1280, 1366, 1440, 1512]) {
        await page.setViewportSize({width, height: 900})
        await wait(300)
        const wrong = await page.locator("#thread-header").evaluate(head => {
          const box = el => el.getBoundingClientRect()
          const buttons = [...head.querySelectorAll("#permission-switch, #thread-info, #thread-more-toggle")].map(box)
          const line = head.querySelector("#thread-state").parentElement
          for (const el of line.querySelectorAll("li, a, button, span")) {
            const own = box(el), list = el.closest("ul")
            // A tag that found no room stands on a line that is cut off.
            if (!own.width || (list && box(list).bottom < own.top + 4)) continue
            if (buttons.some(b => own.left < b.right - 1 && own.right > b.left + 1 && own.top < b.bottom && own.bottom > b.top)) return el.textContent.trim()
          }
        })
        must(!wrong, wrong + " lies over a button: " + title + " at " + width + " px")
      }
      // Beside the Inspector the buttons still end before it, and the title keeps its first words.
      await page.evaluate(() => window.dispatchEvent(new Event("ontic:toggle-inspector")))
      const panel = page.locator(".o-inspector:visible").first()
      await panel.waitFor()
      for (const width of [1512, 1366, 1280]) {
        await page.setViewportSize({width, height: 900})
        await wait(600)
        const card = await panel.boundingBox(), more = await page.locator("#thread-more-toggle").boundingBox()
        const words = (await page.locator("#thread-title").boundingBox())?.width || 0
        // With no room beside the text the card floats below the header.
        must(more.x + more.width <= card.x || more.y + more.height <= card.y, "More ends under the Inspector: " + title + " at " + width + " px")
        must(words >= 90, "The title has " + words + " px beside the Inspector: " + title + " at " + width + " px")
      }
    }
  }},
  {name: "Attach, Send and its arrow stay together at the right end of the message field", async run({page, open}) {
    for (const title of ["Read the old books", "Read the bank's books"]) {
      await open(title)
      const check = async (width, where) => {
        await page.setViewportSize({width, height: 900})
        await wait(300)
        const wrong = await page.locator("#composer-card").evaluate(card => {
          const box = el => document.querySelector(el).getBoundingClientRect()
          const edge = card.getBoundingClientRect(), switches = box("#composer-switch")
          const ends = ["#composer-add-image", "#composer-send", "#composer-more-button"].map(box)
          const middle = b => (b.top + b.bottom) / 2
          if (ends.some(b => Math.abs(middle(b) - middle(ends[0])) > 2)) return "They stand on two lines"
          if (ends[0].right > ends[1].left || ends[1].right > ends[2].left + 1) return "They overlap"
          if (edge.right - ends[2].right > 20 || ends[2].right > edge.right) return "They are not at the right end"
          if (Math.abs(middle(switches) - middle(ends[0])) > 8) return "The menus stand on another line"
          if (switches.right > ends[0].left) return "The menus lie under Attach"
        })
        must(!wrong, wrong + ": " + title + " at " + width + " px " + where)
      }
      for (const width of [800, 1100, 1280, 1440]) await check(width, "alone")
      const activity = () => page.evaluate(() => window.dispatchEvent(new Event("ontic:toggle-inspector")))
      await activity()
      await page.locator("#inspector-tabs-usage:visible").waitFor()
      for (const width of [1512, 1440, 1280]) await check(width, "beside the Inspector")
      await activity()
      await page.locator("#inspector-tabs-usage:visible").waitFor({state: "detached"})
    }
  }},
  {name: "a row's menu opens from the keyboard", async run({page, go}) {
    await go("/")
    const row = page.locator("#rail a[id^=thread-row-]:visible").first()
    for (const keys of ["Shift+F10", "ContextMenu"]) {
      await row.focus()
      await page.keyboard.press(keys)
      await page.locator("#rail-ctx-menu :focus").waitFor()
      await page.keyboard.press("Escape")
      await page.locator("#rail-ctx-menu").waitFor({state: "detached"})
    }
  }},
  {name: "a low window keeps every icon of the bar in reach", async run({page, go}) {
    await go("/")
    await page.locator("#toolbar-usage, #toolbar-rings button, #toolbar-rings a").first().waitFor()
    for (const height of [900, 460, 340]) {
      await page.setViewportSize({width: 1440, height})
      await wait(200)
      const lost = await page.locator("#rail-toolbar :is(a, button):visible").evaluateAll(icons => icons.filter(icon => {
        // Only the places and the rings may scroll, never the page.
        const box = icon.closest("#rail-places, #toolbar-rings")
        if (box) box.scrollTop = icon.offsetTop - box.offsetTop
        const {left, top, width, height} = icon.getBoundingClientRect()
        const at = document.elementFromPoint(left + width / 2, top + height / 2)
        return top + height > innerHeight || !icon.contains(at)
      }).map(icon => icon.id))
      must(!lost.length, "Out of reach at " + height + " px: " + lost.join(", "))
    }
  }},
  {name: "half a screen keeps the thread wide and its header flat", async run({page, ask, other, open, go}) {
    // The header is fullest with the count of what waits in the project, and in the linked thread.
    const {hold} = await ask({ask: "Checkout on narrow screens", question: "Which screen is the narrowest?"})
    const {hold: there} = await other({ask: "Restore test of the backup", question: "Which harbour gets the ferry?"})
    const waits = page.locator("#workbench-toggle", {hasText: /\d/})
    await go("/")
    await page.evaluate(() => localStorage.setItem("ontic:rail-width", "480"))
    const high = () => page.locator("#thread-header").evaluate(el => el.offsetHeight)
    // The last one is linked and has the most buttons.
    for (const title of ["Store money as cents", "Restore test of the backup", "Pump installed"]) {
      await page.setViewportSize({width: 1440, height: 900})
      await open(title, {bare: true})
      await page.locator("#thread-state").waitFor()
      const flat = await high()
      await page.setViewportSize({width: 780, height: 900})
      await wait(300)
      if (title === "Store money as cents") must(await page.locator("#ledger-attention").isVisible(), "The count is not in the header")
      const wide = await page.locator("#main").evaluate(el => el.offsetWidth)
      must(wide > 390, "The thread has " + wide + " of 780 px")
      must(await high() <= flat, "The header of " + title + " grew from " + flat + " to " + await high() + " px")
      await page.screenshot({path: path.join(proof, "half-screen-" + title.split(" ")[0] + ".png")})
      const words = (await page.locator("#thread-title").boundingBox())?.width || 0
      must(words >= 90, "The title of " + title + " has " + words + " px")
      const cut = await page.locator("#thread-state").evaluate(el => el.getBoundingClientRect().right - el.parentElement.getBoundingClientRect().right)
      must(cut <= 1, "The state of " + title + " is cut by " + Math.round(cut) + " px")
      if (title === "Restore test of the backup") {
        must(await waits.isVisible(), "The count of what waits is not in the header")
        // More has Activity.
        must(await page.locator("#ledger-attention").isVisible(), "The Ledger's count is not in the header")
        await page.locator("#thread-more-toggle").click()
        await page.locator("#thread-more-activity").waitFor()
        await page.keyboard.press("Escape")
      }
    }
    // Diff has no button there. More has it.
    await page.locator("#thread-more-toggle").click()
    await page.locator("#thread-more").getByRole("button", {name: /Diff/}).waitFor()
    await page.keyboard.press("Escape")
    // Beside the text the panel's tabs say what waits, and the header has no second button.
    await page.setViewportSize({width: 1920, height: 1000})
    await page.locator("#workbench-toggle").waitFor({state: "hidden"})
    await page.locator("#panel-tabs-work").waitFor()

    // On a thread of this machine Rename gives its room too.
    await page.setViewportSize({width: 780, height: 900})
    await open("Store money as cents", {bare: true})
    const rename = page.locator("#thread-rename")
    await page.locator("#thread-more-toggle").click()
    await page.locator("#thread-rename-phone").click()
    await page.locator("#thread-title-input").waitFor()
    must(!await rename.isVisible(), "Rename takes the room of the title")
    await page.screenshot({path: path.join(proof, "half-screen-rename.png")})
    await page.keyboard.press("Escape")
    await page.locator("#thread-rename-sheet").waitFor({state: "hidden"})
    await page.setViewportSize({width: 1440, height: 900})
    await rename.waitFor()
    await ask({withdraw: "Checkout on narrow screens", hold})
    await other({withdraw: "Restore test of the backup", hold: there})
  }},
  {name: "the message field keeps model, login and project readable, and gives up the effort's word first", async run({page, open}) {
    await open("Checkout on narrow screens", {bare: true})
    const names = {
      model: ["#composer-model-picker-button > [data-switch-word]", "Claude Opus 5.6"],
      login: ["#composer-model-picker-button > [data-profile] > span:last-child", "Harbor Works"],
      project: ["#composer-place-button > [data-switch-word]", "Payments API on buildbox"]
    }
    for (let width = 500; width <= 960; width += 20) {
      const seen = await page.evaluate(([names, width]) => {
        document.querySelector("#composer-row").style.width = width + "px"
        const shown = Object.entries(names).map(([name, [at, words]]) => {
          const el = document.querySelector(at)
          el.textContent = words
          return [name, el]
        }).map(([name, el]) => [name, el.clientWidth || el.getBoundingClientRect().width, el.scrollWidth])
        return {shown, effort: document.querySelector("#composer-effort-picker-button > [data-switch-word]").getBoundingClientRect().width}
      }, [names, width])
      for (const [name, room] of seen.shown) must(room >= 60, "At " + width + " px the " + name + " has " + Math.round(room) + " px")
      must(!seen.effort || seen.shown.every(([, room, whole]) => room >= whole - 1), "At " + width + " px the effort keeps its word while a name is cut")
    }
  }},
  {name: "no switch of the message field lies over the next one", async run({page, open}) {
    await open("Checkout on narrow screens", {bare: true})
    // What the usage gauge, the context ring and Fast take when a thread has them all.
    await page.locator("#composer-switch").evaluate(el => {
      const taken = document.createElement("div")
      taken.style.cssText = "flex: none; width: 150px"
      el.after(taken)
    })
    for (let width = 440; width <= 760; width += 20) {
      await page.locator("#composer-row").evaluate((el, width) => { el.style.width = width + "px" }, width)
      const over = await page.locator("#composer-switch").evaluate(el => {
        const ends = [...el.querySelectorAll(":scope > * > button")].map(button => {
          const parts = [button, ...button.children].map(part => part.getBoundingClientRect()).filter(box => box.width)
          return [button.id, Math.min(...parts.map(box => box.left)), Math.max(...parts.map(box => box.right))]
        })
        return ends.slice(1).filter(([, left], n) => ends[n][2] > left + 0.5).map(([id]) => id)
      })
      must(!over.length, "At " + width + " px something lies over " + over.join(" and "))
    }
  }},
  {name: "a row says its whole name, no run time and no last message", async run({page, go, threads}) {
    await go("/")
    const row = threads.filter({hasText: "Load test"}).first()
    await row.waitFor()
    must(await row.locator("time").count() === 0, "A running row has a clock")
    must(!(await row.innerText()).includes("The load test runs."), "A row says the last message")
    // An orange count takes room from the name, so a long one may end in dots there.
    const free = threads.filter({hasNot: page.locator("[id$=-count]")})
    for (const name of await free.locator("[data-name]").all()) {
      // A ticket's ref after the name may wrap out of sight.
      const cut = await name.evaluate(el => {
        const words = document.createRange()
        words.selectNodeContents(el.querySelector(".o-name-text, .o-name-flow > *") || el)
        return [...words.getClientRects()].some(line => line.top > el.getBoundingClientRect().bottom - 4)
      })
      must(!cut, "Cut: " + await name.innerText())
    }
  }},
  {name: "a mark of a long linked thread leads to its turn and through no other", async run({page, ask, open}) {
    await open("Move to the new bank")
    const rows = () => page.locator("#entries > *").count()
    const more = async (press, why) => {
      const had = await rows()
      await press()
      await until(async () => await rows() > had, why)
      // What landed above counts as height once the page stands. Before that, 600 px from the top
      // is far below the oldest message.
      await until(() => page.evaluate(() => !document.querySelector("#thread-col").style.marginTop), "The page never stands")
      await wait(300)
    }
    const count = page.locator("#thread-rail [data-earlier-turns]")
    await more(() => count.click(), "The number loads no older turn")
    // Scrolling up reads on by itself, more than once.
    for (const time of ["once", "twice"]) await more(async () => {
      await page.mouse.move(900, 450)
      const main = page.locator("#main")
      // 600 px below the first row, which has blank room over it while older messages are to come.
      await main.evaluate(el => { el.scrollTop = 600 + (parseFloat(document.querySelector("#thread-space").style.height) || 0) })
      await page.mouse.wheel(0, -500)
    }, "Scrolling up does not load older messages " + time)
    while (await page.locator("#show-earlier").count()) await more(() => count.click(), "The number loads no older turn")

    // The turns that stand in the middle of the page, frame by frame.
    await page.evaluate(() => {
      const main = document.querySelector("#main"), seen = window.turnsSeen = []
      const look = () => {
        const box = main.getBoundingClientRect()
        const at = document.elementFromPoint(box.left + box.width / 2, box.top + box.height / 2)?.closest("#entries > *")
        let row = at
        while (row && !row.querySelector("[data-entry=you]")) row = row.previousElementSibling
        const turn = row ? +row.innerText.match(/Question (\d+)/)?.[1] : null
        if (seen.at(-1) !== turn) seen.push(turn)
        requestAnimationFrame(look)
      }
      look()
    })
    const card = page.locator("#thread-rail [data-roll] [data-middle] [data-slot=title]")
    const press = async notches => {
      const track = await page.locator("#thread-rail [data-track]").boundingBox()
      await page.mouse.move(track.x + 15, track.y + track.height / 2)
      await card.waitFor()
      for (let k = 0; k < Math.abs(notches); k++) { await page.mouse.wheel(0, Math.sign(notches) * 60); await wait(150) }
      await wait(500)
      const turn = +(await card.innerText()).match(/Question (\d+)/)[1]
      await page.mouse.down()
      await page.mouse.up()
      return turn
    }
    const top = turn => page.locator("#entries > *", {hasText: "Question " + turn + " about"}).evaluate(el =>
      Math.round(el.getBoundingClientRect().top - document.querySelector("#thread-top").getBoundingClientRect().bottom))
    for (const parts of [[-8], [5], [-6, 4, -2]]) {
      const start = await page.evaluate(() => window.turnsSeen.splice(0, window.turnsSeen.length - 1) && window.turnsSeen[0])
      const asked = []
      for (const part of parts) asked.push(await press(part))
      await page.mouse.move(900, 450)
      await wait(900)
      const seen = await page.evaluate(() => window.turnsSeen)
      const others = seen.filter(turn => turn !== null && ![start, ...asked, ...asked.map(turn => turn - 1)].includes(turn))
      must(!others.length, "From " + start + " to " + asked + " it went through " + seen)
      const at = await top(asked.at(-1)), end = await page.locator("#main").evaluate(el => el.scrollHeight - el.clientHeight - el.scrollTop < 200)
      must(Math.abs(at) < 60 || (end && at > 0), "Question " + asked.at(-1) + " stands at " + at)
    }

    // A short break of the link takes nothing they loaded, so they stay where they read.
    const place = () => page.evaluate(() => [...document.querySelectorAll("#entries > *")]
      .map(row => [row.id, Math.round(row.getBoundingClientRect().top)]).find(([, top]) => top > 0).join(" at "))
    const had = await rows(), before = await place()
    must((await ask({hang_up: true})).ended === 1, "No stream to end")
    await wait(3000)
    must(await rows() === had, "The break left " + await rows() + " of " + had + " rows")
    must(await place() === before, "It moved from " + before + " to " + await place())
  }},
  {name: "going up through a long thread stands still nowhere and jumps nowhere", async run({page, open}) {
    await open("Read the shelf lists")
    await wait(1200)
    await page.mouse.move(900, 450)
    // Each frame: how far the text under the eye moved, and what shows at the top.
    await page.evaluate(() => {
      const main = document.querySelector("#main"), box = main.getBoundingClientRect(), log = window.frames_ = []
      let row = null, at = 0
      const look = () => {
        const moved = row?.isConnected ? Math.round(row.getBoundingClientRect().top - at) : null
        const button = document.querySelector("#show-earlier")
        log.push({
          moved, rows: document.querySelectorAll("#entries > *").length, top: main.scrollTop,
          button: !!button && button.getBoundingClientRect().bottom > box.top + 60
        })
        row = document.elementFromPoint(box.left + box.width / 2, box.top + box.height / 2)?.closest("#entries > *") || row
        at = row?.getBoundingClientRect().top
        requestAnimationFrame(look)
      }
      look()
    })
    for (let n = 0; n < 90; n++) {
      await page.mouse.wheel(0, -120)
      await wait(16)
    }
    await wait(600)
    const frames = await page.evaluate(() => window.frames_)
    const pages = frames.filter((now, n) => n && now.rows > frames[n - 1].rows).length
    must(pages >= 2, "It read " + pages + " pages, so this shows nothing")
    const back = frames.filter(now => now.moved < -1), leap = frames.filter(now => now.moved > 900)
    must(!back.length && !leap.length, "The text jumped by " + [...back, ...leap].map(now => now.moved))
    must(!frames.some(now => now.button), "The button at the top came into view in " + frames.filter(now => now.button).length + " frames")
    must(pages < 8, "Going up a little read " + pages + " pages")
    return pages + " pages, " + frames.length + " frames"
  }},
  {name: "a small change on a long thread restyles a small part of the page", async run({page, open}) {
    if (webkit) return "only Chromium can count this"
    await open("Read the shelf lists")
    await wait(1200)
    // A :has() rule that ends in * or :is() makes Chromium restyle everything for one new mark.
    const client = await page.context().newCDPSession(page)
    const passes = []
    client.on("Tracing.dataCollected", ({value}) => passes.push(...value
      .filter(event => event.name === "UpdateLayoutTree").map(event => event.args.elementCount || 0)))
    const all = await page.evaluate(() => document.querySelectorAll("body *").length)
    const done = new Promise(resolve => client.once("Tracing.tracingComplete", resolve))
    await client.send("Tracing.start", {transferMode: "ReportEvents", traceConfig: {includedCategories: ["devtools.timeline"]}})
    await page.evaluate(() => {
      const strip = document.querySelector("#thread-rail [data-marks]")
      for (let n = 0; n < 5; n++) {
        const mark = document.createElement("i")
        strip.append(mark)
        document.body.offsetTop
        mark.remove()
        document.body.offsetTop
      }
    })
    await client.send("Tracing.end")
    await done
    must(passes.length, "No style pass was seen, so this shows nothing")
    must(Math.max(...passes) < all / 2, "One mark restyled " + Math.max(...passes) + " of " + all + " elements")
    return Math.max(...passes) + " of " + all + " elements"
  }},
  {name: "what they read stays when something above it gets another height", async run({page, open}) {
    await open("Read the shelf lists")
    await wait(1200)
    await page.mouse.move(900, 450)
    for (let n = 0; n < 12; n++) {
      await page.mouse.wheel(0, -200)
      await wait(40)
    }
    await wait(1200)
    // A widget that reports its height, or a picture that loads, changes a row the same way.
    const moves = await page.evaluate(async () => {
      const edge = document.querySelector("#thread-top").getBoundingClientRect().bottom
      const rows = [...document.querySelectorAll("#entries > *")]
      const at = rows.findIndex(row => row.getBoundingClientRect().top > edge)
      const reading = rows[at], above = rows.slice(0, at).filter(row => row.getBoundingClientRect().bottom < edge)
      if (above.length < 3) return null
      const frame = () => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)))
      const top = () => reading.getBoundingClientRect().top
      const start = top(), seen = []
      const box = document.createElement("div")
      box.style.height = "320px"
      for (const change of [() => above.at(-1).append(box), () => { box.style.height = "96px" }, () => box.remove()]) {
        change()
        await frame()
        seen.push(Math.round(top() - start))
      }
      return seen
    })
    must(moves, "No rows stand above, so this shows nothing")
    must(moves.every(by => Math.abs(by) <= 1), "The text moved by " + moves + " px")

    // On their way up it can change in view. What stands below it stays.
    await page.mouse.wheel(0, -120)
    await wait(200)
    const below = await page.evaluate(async () => {
      const high = innerHeight * 0.35
      const row = [...document.querySelectorAll("#entries > *")].find(row => row.getBoundingClientRect().bottom > high)
      const above = row.previousElementSibling, start = row.getBoundingClientRect().top
      const box = document.createElement("div")
      box.style.height = "60px"
      above.append(box)
      await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)))
      return Math.round(row.getBoundingClientRect().top - start)
    })
    must(Math.abs(below) <= 1, "On the way up the text moved by " + below + " px")
  }},
  {name: "scrolling down, nothing takes the reader back", async run({page, open}) {
    await open("Read the shelf lists")
    await wait(1200)
    await page.mouse.move(900, 450)
    // How far the text under the eye went, at each paint. An IntersectionObserver measures after
    // the observers that correct the place.
    await page.evaluate(() => {
      const main = document.querySelector("#main")
      let row = null, at = 0
      window.way_ = []
      const look = () => {
        const next = document.elementFromPoint(900, main.clientHeight / 2)?.closest("#entries > *") || row
        const observer = new IntersectionObserver(seen => {
          observer.disconnect()
          const top = el => seen.find(one => one.target === el)?.boundingClientRect.top
          if (row?.isConnected && top(row) !== undefined) way_.push(Math.round(at - top(row)))
          row = next
          at = top(next)
        })
        for (const el of new Set([next, row])) if (el?.isConnected) observer.observe(el)
        requestAnimationFrame(look)
      }
      look()
      window.pad_ = document.createElement("div")
      pad_.style.height = "120px"
    })
    const dock = tall => page.evaluate(tall => tall ? document.querySelector("#composer-dock").prepend(pad_) : pad_.remove(), tall)
    const up = async () => {
      for (let n = 0; n < 6; n++) {
        await page.mouse.wheel(0, -400)
        await wait(60)
      }
      await wait(900)
    }
    // 1,200 px down, with `act` in the middle of it.
    const down = async (what, act, slack = 2) => {
      await page.evaluate(() => { way_.length = 0 })
      const turns = (async () => {
        for (let n = 0; n < 40; n++) {
          await page.mouse.wheel(0, 30)
          await wait(16)
        }
      })()
      await wait(300)
      await act()
      await turns
      await wait(700)
      const way = await page.evaluate(() => way_), sum = way.reduce((all, one) => all + one, 0)
      must(!way.some(one => one < -3), what + " took them back by " + -Math.min(...way) + " px")
      must(Math.abs(sum - 1200) <= slack, what + ", and of 1200 px the text went " + sum)
    }
    await up()
    await dock(true)
    await wait(300)
    await down("The dock got lower", () => dock(false))
    await up()
    // A patch as LiveView does it, slow and with a row above that gets 1 px taller.
    await down("A slow patch came", () => page.evaluate(() => {
      const hook = Object.values(liveSocket.main.viewHooks).find(hook => hook.rowSizes)
      const box = document.createElement("div"), start = performance.now()
      window.dispatchEvent(new CustomEvent("ontic:patch", {detail: document.body}))
      box.style.height = "1px"
      document.querySelector("#entries").firstElementChild.append(box)
      while (performance.now() - start < 300);
      hook.beforeUpdate()
      hook.updated()
    }), 3)
    // Close to the end the browser pulls a page that gets shorter in by itself. That counts once.
    await page.evaluate(() => { const main = document.querySelector("#main"); main.scrollTop = main.scrollHeight - main.clientHeight - 40 })
    await wait(600)
    await page.evaluate(() => { way_.length = 0 })
    await dock(true)
    await wait(300)
    await dock(false)
    await wait(400)
    const left = await page.evaluate(() => way_.reduce((all, one) => all + one, 0))
    must(Math.abs(left) <= 2, "After the dock came and went the text stands " + left + " px off")
  }},
  {name: "answering a decision moves nothing they look at", async run({page, go, open, ask, other, composer, fromEnd}) {
    const still = async what => {
      const {most, frames} = await page.evaluate(() => ({
        frames: stood_.length,
        most: stood_.reduce((most, top) => Math.abs(top - stood_[0]) > Math.abs(most) ? top - stood_[0] : most, 0)
      }))
      must(frames > 10, what + ": only " + frames + " paints seen")
      moves.push(Math.round(most * 10) / 10)
      if (Math.abs(most) > 1) wrong.push(what + " by " + Math.round(most) + " px")
    }
    const moves = [], wrong = []
    const pill = page.locator("#thread-return")
    for (const [title, machine, sizes] of [
      ["Checkout on narrow screens", ask, [[1728, 1000], [1440, 900], [1248, 800], [390, 844]]],
      ["Restore test of the backup", other, [[1440, 900], [390, 844]]]
    ]) {
      let place
      for (const [width, height] of sizes) {
        const at = title + " at " + width + ": "
        await page.setViewportSize({width, height})
        await machine({say: title, text: "Which boxes are left at " + width + "? " + "Look on every shelf of the store. ".repeat(12)})
        await wait(1500)
        const topics = ["Crane", "Harbour", "Lighthouse"].map(name => name + " " + width)
        for (const topic of topics) {
          await machine({ask: title, topic, question: "Who looks after it from May? The old plan ends then.",
            impact: "Without an answer it stands still for a week, and the ships wait outside."})
        }
        if (place) await go(place)
        else await open(title, {bare: true})
        place = new URL(page.url()).pathname
        const card = n => page.locator("#thread-body [data-pill='Decide " + topics[n] + "']")
        await card(2).waitFor({timeout: 20000})
        await page.locator("#return-live").evaluate(el => el.click())
        await wait(900)
        // A question is one line here, and its card stands in the workbench. The line they press
        // stays, as the workbench opens, as they answer and as it closes.
        const workbench = page.locator("#thread-workbench[data-state=open]")
        const shut = async () => {
          // Beside the text it stays open.
          if (!await page.locator("#workbench-close").count()) return
          await page.locator("#workbench-close").click()
          await page.locator("#thread-workbench[data-state=closed]").waitFor({state: "attached"})
          await wait(700)
        }
        const answer = async n => {
          const choice = card(n).locator("button")
          // Where the header or the composer covers it they scroll to it first.
          await page.mouse.move(width / 2, height / 2)
          for (let k = 0; k < 40 && !await choice.evaluate(el => {
            const {x, y, width, height} = el.getBoundingClientRect()
            return el.contains(document.elementFromPoint(x + width / 2, y + 2)) && el.contains(document.elementFromPoint(x + width / 2, y + height - 2))
          }); k++) {
            const low = await choice.evaluate(el => el.getBoundingClientRect().bottom > document.querySelector("#composer-dock").getBoundingClientRect().top)
            await page.mouse.wheel(0, low ? 40 : -40)
            await wait(60)
          }
          await wait(500)
          await track(card(n))
          await wait(200)
          const box = await choice.boundingBox()
          await page.mouse.click(box.x + box.width / 2, box.y + box.height / 2)
          await workbench.waitFor()
          await wait(700)
          await still(at + "as the workbench opened on " + topics[n] + " the text moved")
          await workbench.locator(".o-workbench-item:not([hidden])", {hasText: topics[n]}).getByRole("button", {name: "One day", exact: true}).click()
          await until(async () => await card(n).and(page.locator("[data-status=pending]")).count() === 0, at + "the tap on " + topics[n] + " answered nothing")
          if (width < 600) await shut()
        }
        await answer(0)
        // Undo goes after two seconds here, and the receipt takes its place.
        await wait(3500)
        await still(at + "after the first answer the text moved")
        await machine({say: title, text: "Go on with the crane. " + "Say what you do at each step. ".repeat(20)})
        // A linked thread keeps its questions under the messages, so there the text comes in view.
        await until(() => pill.evaluate(el => !el.inert || document.querySelector("#thread-end").getBoundingClientRect().top <=
          document.querySelector("#composer-dock").getBoundingClientRect().top + 8), at + "nothing says that something new came", 5000).catch(e => wrong.push(e.message))
        await wait(2500)
        await still(at + "as the agent wrote the text moved")
        await composer.fill("One\nTwo\nThree\nFour\nFive")
        await wait(500)
        await composer.fill("")
        await wait(500)
        await still(at + "as the composer grew the text moved")
        await answer(1)
        await wait(3500)
        await still(at + "after the second answer the text moved")
        await answer(2)
        await wait(3500)
        await still(at + "after the last answer the text moved")
        if (width >= 600) {
          await shut()
          await still(at + "as the workbench closed the text moved")
        }
        await page.locator("#return-live").evaluate(el => el.click())
        await until(async () => await fromEnd() <= 1, at + "Jump to latest does not reach the end")
        await machine({say: title, text: "And the lighthouse? " + "Say what you do at each step. ".repeat(20)})
        await wait(2500)
        // It may still glide there.
        await until(async () => await fromEnd() <= 1, at + "it does not follow after Jump to latest", 5000).catch(e => wrong.push(e.message))
      }
    }
    must(!wrong.length, wrong.join("; "))
    return "at most " + Math.max(...moves.map(Math.abs)) + " px"
  }},
  {name: "no button passes the edge of its card in the workbench", async run({page, open, go, ask, other}) {
    const long = "Send the crates by the night boat and pay the harbour late fee", wrong = [], seen = new Set()
    const item = page.locator("#thread-workbench[data-state=open] .o-workbench-item:not([hidden])")
    // Each button lies in its card, shows all of its label and takes a tap at both ends.
    const check = async at => {
      const {place, count, off} = await item.evaluate(async el => {
        const card = el.getBoundingClientRect(), off = [], buttons = [...el.querySelectorAll("button, a.o-button")].filter(b => b.checkVisibility({visibilityProperty: true}) && b.getClientRects().length)
        for (const b of buttons) {
          b.scrollIntoView({block: "nearest", behavior: "instant"})
          const {left, right, top, height} = b.getBoundingClientRect(), y = top + height / 2, name = b.textContent.trim().replace(/\s+/g, " ") || b.getAttribute("aria-label")
          if (left < card.left || right > card.right || b.scrollWidth > b.clientWidth + 1) off.push(name + " is cut")
          else if (b.matches(".o-button") && !b.disabled && ![left + 4, right - 4].every(x => b.contains(document.elementFromPoint(x, y)))) off.push(name + " is covered")
        }
        return {place: document.documentElement.dataset.room || "beside", count: buttons.length, off}
      })
      seen.add(place)
      if (count < 2) wrong.push(at + ": only " + count + " buttons")
      wrong.push(...off.map(one => at + " " + place + ": " + one))
    }
    for (const [title, machine] of [["Checkout on narrow screens", ask], ["Restore test of the backup", other]]) {
      const topic = "Crates " + (machine === other ? "far" : "near")
      // The sheet of a narrow window takes a step back in the history once the window is wide.
      await go("/")
      await page.setViewportSize({width: 1966, height: 1100})
      await machine({say: title, text: "The crates are packed."})
      await machine({ask: title, topic, question: "Which boat takes the crates?", options: [{label: long}, {label: "Wait for the day boat"}, {label: "Keep them"}]})
      await machine({hold: title, command: "git push origin crates"})
      await open(title, {bare: true})
      const chat = new URL(page.url()).pathname
      for (const colorScheme of ["light", "dark"]) for (const width of [1966, 1440, 1324, 1100, 390]) {
        await page.emulateMedia({colorScheme})
        await page.setViewportSize({width, height: width === 390 ? 844 : 1000})
        await go(chat)
        const at = [title, width, colorScheme].join(" ")
        const cards = page.locator("#thread-body [data-marker][data-status=pending]")
        await cards.first().waitFor({timeout: 20000})
        await cards.filter({hasText: topic}).locator("button").first().evaluate(el => el.click())
        await item.getByRole("button", {name: long}).waitFor()
        await item.locator("textarea").first().fill("By the night boat, but only the small ones.")
        await wait(500)
        await check(at + " decision")
        await page.screenshot({path: path.join(proof, "answer-buttons-" + (machine === other ? "linked-" : "") + width + "-" + colorScheme + ".png")})
        await cards.filter({hasNotText: topic}).last().locator("button").first().evaluate(el => el.click())
        await item.getByRole("button", {name: "Deny"}).first().waitFor()
        await wait(500)
        await check(at + " held call")
      }
    }
    await page.emulateMedia({colorScheme: null})
    await page.setViewportSize({width: 1440, height: 900})
    must(seen.size > 1, "The workbench stood only " + [...seen])
    must(!wrong.length, [...new Set(wrong)].slice(0, 12).join("; "))
  }},
  {name: "a panel beside the thread leaves the paragraph they read", async run({page, open}) {
    await open("Read the harbour logs")
    await wait(1200)
    await page.mouse.move(900, 450)
    for (let n = 0; n < 5; n++) { await page.mouse.wheel(0, -300); await wait(80) }
    await wait(600)
    const off = await page.evaluate(async () => {
      const edge = document.querySelector("#thread-top").getBoundingClientRect().bottom, thread = document.querySelector("#thread")
      // Where their lines start, since the pill that names the model hangs over the middle.
      const left = document.querySelector("#entries").getBoundingClientRect().left + 40
      const part = [8, 24, 40].map(y => document.elementFromPoint(left, edge + y).closest("p, li, pre")).find(Boolean)
      const top = () => part.getBoundingClientRect().top, start = top(), off = []
      const say = on => window.dispatchEvent(new CustomEvent("ontic:interaction", {detail: {reason: "workbench", on}}))
      for (const width of ["420px", "0px"]) {
        say(true)
        thread.style.marginInlineEnd = width
        await new Promise(done => setTimeout(done, 700))
        say(false)
        off.push(Math.round(top() - start))
      }
      return off
    })
    must(off.every(px => Math.abs(px) <= 1), "The paragraph moved by " + off.join(" and ") + " px")
  }},
  {name: "one turn of the wheel goes its whole way while something above changes", async run({page, open, threads, composer}) {
    const margin = () => page.evaluate(() => document.querySelector("#thread-col").style.marginTop)
    const gap = () => page.evaluate(() => { const s = document.querySelector("#main"); return Math.round(s.scrollHeight - s.clientHeight - s.scrollTop) })
    // One turn of the wheel. As it starts to move the page, a row above gets 320 px taller. Resolves
    // in the middle of it, with the row they read, so what comes next meets a running scroll.
    const ride = async by => {
      // The page still pays in what older messages took. That move is not the wheel's.
      await page.waitForFunction(() => !document.querySelector("#thread-col").style.marginTop)
      await wait(100)
      const changed = page.evaluate(() => new Promise((resolve, reject) => {
        const main = document.querySelector("#main"), edge = document.querySelector("#thread-top").getBoundingClientRect().bottom
        const rows = [...document.querySelectorAll("#entries > *")]
        const at = rows.findIndex(row => row.getBoundingClientRect().top > edge)
        if (at < 4) return reject(Error("No rows stand above, so this shows nothing"))
        window.reading_ = {row: rows[at], top: rows[at].getBoundingClientRect().top}
        main.addEventListener("scroll", () => {
          const box = document.createElement("div")
          box.style.height = "320px"
          rows[0].append(box)
          requestAnimationFrame(() => requestAnimationFrame(() => resolve(document.querySelector("#thread-col").style.marginTop)))
        }, {once: true})
      }))
      await wait(50)
      await page.mouse.wheel(0, -by)
      must(await changed, "The column took nothing, so this shows nothing")
    }
    const moved = () => page.evaluate(() => Math.round(reading_.row.getBoundingClientRect().top - reading_.top))
    const up = async () => {
      for (let n = 0; n < 6; n++) {
        await page.mouse.wheel(0, -200)
        await wait(60)
      }
      await wait(700)
    }

    await open("Read the shelf lists")
    await wait(1200)
    await page.mouse.move(900, 450)
    await up()
    for (let n = 0; n < 4; n++) {
      await ride(600)
      await wait(1200)
      must(Math.abs(await moved() - 600) <= 2, "Of 600 px the text moved " + await moved())
      must(!await margin(), "The margin stayed at " + await margin())
    }
    await ride(600)
    await page.locator("#thread-return button").click()
    await wait(1000)
    must(await gap() <= 2 && !await margin(), "Jump to newest ended " + await gap() + " px above the end, margin " + await margin())
    await up()
    await ride(300)
    for (let n = 0; n < 60 && await page.evaluate(() => document.querySelector("#main").scrollTop > 0 || !!document.querySelector("#show-earlier")); n++) {
      await page.mouse.wheel(0, -4000)
      await wait(250)
    }
    await wait(600)
    must(!await margin(), "At the top the margin stayed at " + await margin())
    must(await page.evaluate(() => document.querySelector("#entries").getBoundingClientRect().top > 0), "The first row is out of reach")

    // While an answer comes in below, and when they leave halfway.
    await open("Fix duplicate invoice emails")
    await wait(1200)
    await page.mouse.move(900, 450)
    await composer.fill("Go through all of it again.")
    await page.locator("#composer-send").click()
    await wait(600)
    await up()
    await ride(300)
    await wait(1200)
    must(Math.abs(await moved() - 300) <= 2 && !await margin(), "Beside an answer, of 300 px the text moved " + await moved() + ", margin " + await margin())
    await ride(600)
    await wait(1200)
    const before = await gap()
    await ride(300)
    await press(threads.filter({hasText: "Question 1"}).first())
    await wait(1200)
    must(!await margin(), "In the next thread the margin stayed at " + await margin())
    await page.goBack()
    await wait(1500)
    must(!await margin() && await gap() > before - 400, "Back in the thread it stands " + await gap() + " px from the end, " + before + " before")
  }},
  {name: "a trackpad's slow tail goes its whole way", async run({page, open}) {
    await open("Read the shelf lists")
    await wait(1200)
    const {land, moved, settled} = await ride(page, 900)
    await page.mouse.move(900, 400)
    // Off the thread's first rows, where a push would end at the top before the older page is in.
    await page.mouse.wheel(0, -300)
    await wait(1500)
    await moved()
    // A push, a long tail, and at its end single pixels far apart. The page lands early, or in the tail.
    const ways = []
    for (const when of [null, 12, 45]) {
      let sum = 0
      for (let n = 0, by = 60; by >= 1; n++, by *= 0.93) {
        await page.mouse.wheel(0, -Math.round(by))
        sum += Math.round(by)
        if (n === when) await land()
        await wait(16)
      }
      for (let n = 0; n < 8; n++) { await page.mouse.wheel(0, -1); sum++; await wait(230) }
      await wait(1200)
      ways.push({...await moved(), of: sum})
      await settled()
    }
    const [alone, early, late] = ways, note = "of " + alone.of + " px the text went " + alone.sum + ", with a page " + early.sum + " and " + late.sum
    must([early, late].every(way => Math.abs(way.sum - alone.sum) <= 3 && way.back >= -1), "O" + note.slice(1))
    return note
  }},
  {name: "a flick runs on while a page lands, also under a second one", size: "phone", async run({page, open}) {
    if (webkit) return "only Chromium can flick here"
    await open("Read the shelf lists")
    await wait(1200)
    const {land, moved, settled} = await ride(page, 190)
    const finger = await page.context().newCDPSession(page)
    // The times make the speed. So they are even, whatever the machine does, and nothing waits
    // for the browser's answer in between.
    const flick = async () => {
      const sent = [], start = Date.now()
      const touch = (type, n, y) => sent.push(finger.send("Input.dispatchTouchEvent",
        {type, touchPoints: y ? [{x: 190, y}] : [], timestamp: (start + n * 10) / 1000}))
      touch("touchStart", 0, 200)
      for (let n = 1; n <= 8; n++) { await wait(8); touch("touchMove", n, 200 + n * 30) }
      touch("touchEnd", 8)
      await Promise.all(sent)
    }
    await moved()
    const go = async (landing, again) => {
      const done = [flick()]
      await wait(180)
      if (landing) await land()
      if (again) { await wait(200); done.push(flick()) }
      await Promise.all(done)
      await wait(3000)
      const way = await moved()
      await settled()
      return way
    }
    const alone = await go(false), landed = await go(true), twice = await go(false, true), both = await go(true, true)
    const note = "alone " + alone.sum + ", with a page " + landed.sum + ", two " + twice.sum + ", with a page " + both.sum
    must(alone.sum > 400, "The page does not run on: " + note)
    must(landed.sum > alone.sum * 0.7 && both.sum > twice.sum * 0.7, "The page cuts a flick short: " + note)
    must([landed, twice, both].every(way => way.back >= -1), "The text stepped back by " + [landed, twice, both].map(way => way.back).join(", "))
    return note
  }},
  {name: "a row of quick turns of the wheel runs on while older messages load", async run({page, open}) {
    const notes = []
    // The second one is on the other machine.
    for (const title of ["Read the yard diary", "Read the pier diary"]) {
      await open(title)
      await wait(1500)
      const {moved, settled} = await ride(page, 900)
      await page.mouse.move(900, 400)
      const moves = await watchMoves(page)
      await moved()
      for (let n = 0; n < 60; n++) { await page.mouse.wheel(0, -300); await wait(40) }
      await wait(250)
      const {way, set, more, log} = await moves(), {back} = await moved()
      fs.writeFileSync(path.join(proof, "moves-" + title.replace(/\W+/g, "-") + ".json"), JSON.stringify(log))
      const note = title + ": " + way + " of 18000 px, " + more + " rows came in, places set in the middle: " + (set.join(" ") || "none")
      notes.push(note)
      must(more > 0, "Nothing loaded, so this shows nothing. " + note)
      must(Math.abs(way - 18000) <= 20 && !set.length, note)
      must(back >= -1, "The text stepped back by " + back + " px. " + note)
      await wait(1500)
      await settled()
      must((await moves()).seen, "It ends beside the messages. " + note)
      // A jump to a loaded turn, with the room still over the first row.
      const jump = await page.evaluate(async () => {
        const turn = document.querySelectorAll("#entries > :has([data-entry=you])")[4]
        window.dispatchEvent(new CustomEvent("phx:rail:reveal", {detail: {id: turn.id}}))
        await new Promise(done => setTimeout(done, 1500))
        return {room: parseFloat(document.querySelector("#thread-space").style.height) || 0,
          gap: Math.round(turn.getBoundingClientRect().top - document.querySelector("#scrollback-provenance").getBoundingClientRect().bottom)}
      })
      must(jump.room > 0 && jump.gap >= 0 && jump.gap < 60, "With " + jump.room + " px of room a jump lands " + jump.gap + " px below the pill. " + note)
    }
    return notes.join(". ")
  }},
  {name: "a row of quick flicks runs on while older messages load", size: "phone", async run({page, open}) {
    if (webkit) return "only Chromium can flick here"
    const notes = []
    for (const title of ["Read the yard diary", "Read the pier diary"]) {
      await open(title)
      await wait(1500)
      const {moved, settled} = await ride(page, 190)
      const moves = await watchMoves(page), finger = await page.context().newCDPSession(page)
      await moved()
      for (let k = 0; k < 9; k++) {
        const sent = [], touch = (type, y) => sent.push(finger.send("Input.dispatchTouchEvent",
          {type, touchPoints: y ? [{x: 190, y}] : [], timestamp: Date.now() / 1000}))
        touch("touchStart", 200)
        for (let n = 1; n <= 8; n++) { await wait(8); touch("touchMove", 200 + n * 45) }
        touch("touchEnd")
        await Promise.all(sent)
        await wait(330)
      }
      const {way, set, more, log} = await moves(), {back} = await moved()
      fs.writeFileSync(path.join(proof, "flicks-" + title.replace(/\W+/g, "-") + ".json"), JSON.stringify(log))
      const note = title + ": " + way + " px, " + more + " rows came in, places set in the middle: " + (set.join(" ") || "none")
      notes.push(note)
      must(more > 0, "Nothing loaded, so this shows nothing. " + note)
      must(way > 10000 && !set.length, note)
      must(back >= -1, "The text stepped back by " + back + " px. " + note)
      await wait(4000)
      await settled()
      must((await moves()).seen, "It ends beside the messages. " + note)
    }
    return notes.join(". ")
  }},
  {name: "ahead of the messages that load a swipe ends at the first row, and at the start of the thread", async run({page, open, freeze}) {
    await open("Read the pier diary")
    await wait(1500)
    await page.mouse.move(900, 400)
    const main = page.locator("#main"), first = () => page.locator("#entries > *").first().evaluate(el =>
      Math.round(el.getBoundingClientRect().top - document.querySelector("#thread-top").getBoundingClientRect().bottom))
    const up = async times => { for (let n = 0; n < times; n++) { await page.mouse.wheel(0, -900); await wait(40) } }
    const rows = () => page.locator("#entries > *").count()
    // The other machine answers nothing meanwhile.
    freeze(true)
    try {
      await up(100)
      must(await first() > 900, "It never got ahead, so this shows nothing")
      must(await page.locator("#show-earlier").evaluate(el => {
        const box = el.getBoundingClientRect()
        return box.top > 0 && box.bottom < document.querySelector("#composer-dock").getBoundingClientRect().top
      }), "Nothing in view says that more is to come")
      await page.screenshot({path: path.join(proof, "ahead.png")})
      await until(async () => { const top = await first(); return top >= 0 && top < 120 }, "The first row does not come to them, it stands at " + await first())
    } finally {
      freeze(false)
    }
    const before = await rows()
    await up(3)
    await until(async () => await rows() > before, "Nothing loads after the wait", 20000)
    for (let n = 0; n < 60 && !await page.locator("#thread-start").count(); n++) { await up(20); await wait(100) }
    await up(40)
    await wait(1200)
    const end = await main.evaluate(el => [el.scrollTop, document.querySelector("#thread-space").style.height, document.querySelector("#thread-col").style.marginTop])
    must(end[0] === 0 && parseFloat(end[1] || 0) === 0 && !end[2], "The start of the thread stands at " + end.join(", "))
    must(await page.locator("#thread-start").count() && await first() < 120, "The start is not in view")
  }},
  {name: "going up reads on to the start of the thread", async run({page, open}) {
    // So high that the first page of the linked thread does not fill it, and nothing scrolls.
    await page.setViewportSize({width: 1440, height: 3000})
    const rows = () => page.locator("#entries > *").count(), start = page.locator("#thread-start")
    for (const title of ["Read the depot's books", "Read the old books"]) {
      await open(title)
      await wait(1500)
      const opened = await rows()
      await wait(1000)
      must(await rows() === opened, title + " read older messages by itself")
      must(!await start.count(), title + " starts too early")
      if (title === "Read the depot's books") must(await page.locator("#main").evaluate(el => el.scrollHeight <= el.clientHeight), "The first page scrolls")
      await page.locator("#entries [data-entry=agent]").last().evaluate(el => getSelection().selectAllChildren(el))
      const picked = () => page.evaluate(() => getSelection().toString())
      const words = await picked()
      must(words, "Nothing is selected")
      await page.mouse.move(900, 700)
      for (let n = 0; n < 150 && !await start.count(); n++) {
        await page.mouse.wheel(0, -900)
        await wait(100)
      }
      must(await start.count(), title + " stops at " + await rows() + " of its rows, opened with " + opened)
      must(!await page.locator("#show-earlier").count(), "The start has a button for more")
      must(await picked() === words, title + " drops the words they selected once the start is here")
      await until(() => page.locator("#entries", {hasText: "Question 1 about"}).count(), "The first question is missing")
    }
    // A key too, and the words beside the strip.
    await open("Move to the new bank")
    const words = page.locator("#thread-rail [data-earlier-turns]")
    await until(async () => /^[1-9]\d* earlier turns$/.test((await words.innerText()).trim()), "The strip does not say how many turns came earlier")
    const before = await rows()
    await page.locator("#main").evaluate(el => { el.scrollTop = 0 })
    await page.locator("body").press("PageUp")
    await until(async () => await rows() > before, "Page Up at the top reads nothing")
  }},
  {name: "the history strip shows every turn, also when the page holds none", async run({page, open}) {
    for (const title of ["Read the old books", "Read the bank's books"]) {
      await open(title)
      const mine = await page.locator("#entries [data-entry=you]").count()
      must(mine < 2, title + " opens with " + mine + " prompts, so this shows nothing")
      const marks = page.locator("#thread-rail [data-marks] > i[data-kind]")
      await until(async () => await marks.count() === 7, title + " has no mark for each of its 7 turns")
      const drawn = await marks.evaluateAll(all => { all.forEach((el, i) => { el.night = i }); return all.length })

      // A mark of a turn that is not here goes there all the same, and the strip stands still.
      const track = await page.locator("#thread-rail [data-track]").boundingBox()
      const card = page.locator("#thread-rail [data-roll] [data-middle] [data-slot=title]")
      await page.mouse.move(track.x + 15, track.y + track.height / 2)
      await card.waitFor()
      for (let k = 0; k < 3; k++) { await page.mouse.wheel(0, -60); await wait(150) }
      await until(async () => /Question \d+/.test(await card.innerText()), "The card has no words of a turn that is not here")
      const turn = +(await card.innerText()).match(/Question (\d+)/)[1]
      must(turn > 1 && turn < 7, "The card names turn " + turn)
      await page.mouse.down()
      await page.mouse.up()
      await page.mouse.move(900, 450)
      const asked = page.locator("#entries > *", {hasText: "Question " + turn + " about"})
      await asked.waitFor({timeout: 20000})
      await until(() => asked.evaluate(el =>
        Math.abs(el.getBoundingClientRect().top - document.querySelector("#thread-top").getBoundingClientRect().bottom) < 60), "Question " + turn + " is not under the header")
      await wait(500)
      const kept = await marks.evaluateAll(all => all.filter(el => el.night !== undefined).length)
      must(kept === drawn && await marks.count() === drawn, "Of " + drawn + " marks " + kept + " stayed")
    }
    // Before the first messages are here, quiet marks hold the place.
    await page.evaluate(() => {
      const body = document.querySelector("#thread-body")
      delete body.dataset.earlierTurns
      body.dataset.loading = "true"
      document.querySelector("#entries").replaceChildren()
    })
    await page.locator("#thread-rail [data-rail-wait]").waitFor()
    must(await page.locator("#thread-rail [data-rail]").isHidden(), "Two strips at once")
  }},
  {name: "a linked thread reads back over its earlier sessions to its first turn", async run({page, open}) {
    await open("Count the winter stock")
    const marks = page.locator("#thread-rail [data-marks] > i[data-kind]")
    await until(async () => await marks.count() === 7, "The strip has " + await marks.count() + " marks for 7 turns")
    const asked = () => page.locator("#entries [data-entry=you]").evaluateAll(all =>
      all.map(el => +el.innerText.match(/Question (\d+)/)[1]).join(" "))
    must(await asked() === "5 6 7", "It opens with " + await asked())
    must(!await page.locator("#thread-start").count(), "It calls that the start")

    // What stands under their eyes stays there while older messages come in above.
    // Two frames, since position 0 lies in the blank room and the page brings its first row back.
    await page.locator("#main").evaluate(el => new Promise(done => { el.scrollTop = 0; requestAnimationFrame(() => requestAnimationFrame(done)) }))
    const top = () => page.locator("#entries > *", {hasText: "Question 5 about"}).evaluate(el => Math.round(el.getBoundingClientRect().top))
    const before = await top()
    await page.locator("#show-earlier").click()
    await until(async () => await asked() === "1 2 3 4 5 6 7", "It reads back to turn " + (await asked()).split(" ")[0])
    await wait(500)
    must(Math.abs(await top() - before) < 60, "Question 5 moved from " + before + " to " + await top())
    must(await page.locator("#thread-start").count(), "It does not say that the thread starts there")
    must(!await page.locator("#show-earlier").count(), "The start has a button for more")
    must(await marks.count() === 7, "The strip has " + await marks.count() + " marks now")
  }},
  {name: "a click on a linked thread's first turn lands there also when the page draws late", async run({page, open}) {
    await open("Count the summer stock")
    // The strip counts new rows a frame after they came. A late frame must not end the way to the turn.
    await page.evaluate(() => {
      const frame = window.requestAnimationFrame.bind(window)
      window.requestAnimationFrame = fun => setTimeout(() => frame(fun), 400)
    })
    const box = await page.locator("#thread-rail [data-track]").boundingBox()
    const title = page.locator("#thread-rail [data-roll] [data-middle] [data-slot=title]")
    await page.mouse.move(box.x + 15, box.y + box.height / 2)
    await title.waitFor()
    await until(async () => {
      await page.mouse.wheel(0, -120)
      return /Question 1 about/.test(await title.innerText())
    }, "The strip does not reach turn 1")
    must(!await page.locator("#entries > *", {hasText: "Question 1 about"}).count(), "Turn 1 is here already, so this shows nothing")
    await page.mouse.down()
    await page.mouse.up()
    const first = page.locator("#entries > *", {hasText: "Question 1 about"})
    await first.waitFor({timeout: 20000})
    await until(() => first.evaluate(el =>
      Math.abs(el.getBoundingClientRect().top - document.querySelector("#thread-top").getBoundingClientRect().bottom) < 60), "Question 1 is not under the header")
  }},
  {name: "one click opens an old conversation, and the way up and down moves no text", async run({page, open, composer, key}) {
    // The second one is on the other machine.
    for (const title of ["Move the old archive", "Move the old library"]) {
      await open(title)
      const asked = () => page.locator("#entries [data-entry=you]").evaluateAll(all =>
        all.map(el => +el.innerText.match(/Question (\d+)/)?.[1]).filter(Boolean))
      const row = turn => page.locator("#entries > *", {hasText: "Question " + turn + " about"})
      const marks = page.locator("#thread-rail [data-marks] > i[data-kind]")
      await until(async () => (await asked()).join(" ") === "56 57 58", "It opens with " + await asked())
      await until(async () => await page.locator("#thread-body").getAttribute("data-earlier-turns") === "55", "It does not count 55 earlier turns")

      // One click on the strip, and the page around that turn is here.
      const track = await page.locator("#thread-rail [data-track]").boundingBox()
      const card = page.locator("#thread-rail [data-roll] [data-middle] [data-slot=title]")
      await page.mouse.move(track.x + 15, track.y + track.height / 2)
      await card.waitFor()
      await until(async () => {
        await page.mouse.wheel(0, -60)
        await wait(80)
        return /Question \d+/.test(await card.innerText()) && +(await card.innerText()).match(/Question (\d+)/)[1] <= 15
      }, "The strip does not reach turn 15", 40000)
      // The strip turns on for a moment, so the card can change once more.
      await wait(500)
      const turn = +(await card.innerText()).match(/Question (\d+)/)[1]
      await page.mouse.down()
      await page.mouse.up()
      await page.mouse.move(900, 450)
      await row(turn).waitFor({timeout: 5000})
      await until(() => row(turn).evaluate(el =>
        Math.abs(el.getBoundingClientRect().top - document.querySelector("#thread-top").getBoundingClientRect().bottom) < 60), "Question " + turn + " is not under the header")
      must((await asked()).length < 30, "It read " + (await asked()).length + " turns to get there")
      must(!(await asked()).includes(58), "The newest turn is still on the page")

      // At the thread's first turn there is none earlier to tell of.
      const words = page.locator("#thread-rail [data-earlier-turns]")
      must(await words.isVisible(), "The strip does not say how many turns came earlier")
      await page.mouse.move(track.x + 15, track.y + track.height / 2)
      await card.waitFor()
      await until(async () => { await page.mouse.wheel(0, -120); return /Question 1 about/.test(await card.innerText()) }, "The strip does not reach turn 1")
      await until(() => words.isHidden(), "At the first turn the strip still counts earlier ones")
      await page.mouse.move(900, 450)
      await wait(500)

      // Where the text they read stands, frame by frame, while a page comes in above or below it.
      const still = async (way, press, read) => {
        await page.evaluate(() => {
          const main = document.querySelector("#main").getBoundingClientRect()
          const at = [...document.querySelectorAll("#entries > [data-row]")].find(el =>
            el.querySelector("[data-entry=you], [data-entry=agent]") && el.getBoundingClientRect().top > main.top + 120)
          const tops = window.stoodAt = []
          const look = () => { tops.push(Math.round(at.isConnected ? at.getBoundingClientRect().top : -9999)); if (window.stoodAt === tops) requestAnimationFrame(look) }
          look()
        })
        await press()
        await until(read, "Nothing came in")
        await wait(700)
        const tops = await page.evaluate(() => { const tops = window.stoodAt; window.stoodAt = null; return tops })
        const moved = Math.max(...tops) - Math.min(...tops)
        must(moved <= 2, "The text moved " + moved + " px on the way " + way + ": " + tops.filter((top, i) => top !== tops[i - 1]).slice(0, 12))
      }
      const main = page.locator("#main")
      for (let k = 0; k < 9 && await page.locator("#show-earlier").count(); k++) {
        await main.evaluate(el => { el.scrollTop = 0 })
        await wait(300)
        // It reads by itself near the top, so a page can be here before the press.
        const first = (await asked())[0]
        if (await page.locator("#show-earlier").count())
          await still("up", () => page.locator("#show-earlier").evaluate(el => el.click()), async () => (await asked())[0] < first)
      }
      must((await asked())[0] === 1, "Up ends at question " + (await asked())[0])
      for (let k = 0; k < 9 && await page.locator("#show-newer").count(); k++) {
        await main.evaluate(el => { el.scrollTop = el.scrollHeight })
        await wait(300)
        const last = (await asked()).at(-1)
        await still("down", () => page.locator("#show-newer").evaluate(el => el.click()), async () => (await asked()).at(-1) > last)
      }
      const all = await asked()
      must(all.length === 58 && all.every((n, i) => n === i + 1), "On the way down it shows " + all)
      must(await page.locator("#thread-body").getAttribute("data-earlier-turns") === "0", "The page lacks turns it does not name")
      must(await marks.count() > 9, "The strip has " + await marks.count() + " marks")

      // Far up again by the strip.
      const above = async () => {
        await page.locator("#thread-rail [data-track]").hover()
        await card.waitFor()
        await until(async () => {
          await page.mouse.wheel(0, -60)
          await wait(80)
          return +((await card.innerText()).match(/Question (\d+)/)?.[1] || 99) <= 12
        }, "The strip does not reach turn 12", 40000)
        await page.mouse.down()
        await page.mouse.up()
        await page.mouse.move(900, 450)
        await until(async () => (await asked()).length && !(await asked()).includes(58), "The click opens no older part")
      }
      // A reload in the middle opens the thread's end.
      await page.reload()
      await wait(1500)
      await above()
      await page.reload()
      await page.locator(".phx-connected #entries [data-entry=you]").first().waitFor()
      await until(async () => (await asked()).at(-1) === 58 && !await page.locator("#show-newer").count(), "After a reload it shows " + await asked())

      // A message from far up goes there too, and the page with it.
      await wait(1000)
      await above()
      await composer.click()
      await page.keyboard.type("Where are the last boxes?")
      await key("Enter")
      const mine = page.locator("#entries [data-entry=you]", {hasText: "Where are the last boxes?"})
      await mine.waitFor()
      await until(async () => !(await asked()).some(n => n < 40) && !await page.locator("#show-newer").count(), "The older part is still there")
      await until(() => mine.evaluate(el => {
        const box = el.getBoundingClientRect(), dock = document.querySelector("#composer-dock").getBoundingClientRect()
        return box.top > 0 && box.bottom <= dock.top + 1
      }), "Their message is not in view")
    }
  }},
  {name: "a switch of the model shows as the turn ends, and a jump lands on it, here and linked", async run({page, open, ask, other, composer, key}) {
    for (const [machine, title] of [[ask, "Weigh the crates here"], [other, "Weigh the crates there"]]) {
      await machine({long: title, as: "grok-4.5"})
      await page.setViewportSize({width: 1440, height: 900})
      await open(title)
      const line = page.locator("#entries [data-entry=switch-divider]")
      const rows = () => page.locator("#entries").evaluate(el =>
        [...el.querySelectorAll("[data-entry=you], [data-entry=switch-divider]")].slice(-3).map(row => row.dataset.entry).join(" "))
      const models = () => page.locator("#entries [data-entry=agent] [data-slot=model]").evaluateAll(all => all.map(el => el.textContent))
      await until(async () => (await models()).length >= 10, "Its turns do not show")
      must(!await line.count() && !(await models()).join(""), "It names a switch before there is one")

      await composer.click()
      await page.keyboard.type("Which crate is the last? Answer as grok-4.7")
      await key("Enter")
      await until(async () => await line.count() === 1, "The switch does not show in " + title, 15000)
      must(await rows() === "you switch-divider you", "The rows end in " + await rows())
      await until(async () => /4\.5/.test((await models())[0]) && !(await models()).at(-1), "The turns name " + await models())
      await page.screenshot({path: path.join(proof, "switch-at-once-" + (machine === ask ? "here" : "linked") + ".png")})
      for (const width of [1440, 390]) {
        await page.setViewportSize({width, height: 900})
        await wait(500)
        await page.locator("#main").evaluate(el => { el.scrollTop = el.scrollHeight })
        // From the end the pill does not show yet, and the turn before the switch stands far up.
        await page.evaluate(() => {
          const turn = [...document.querySelectorAll("#entries > :has([data-entry=you])")].at(-8)
          window.dispatchEvent(new CustomEvent("phx:rail:reveal", {detail: {id: turn.id}}))
          window.jumpedTo = turn.id
        })
        await wait(1500)
        const gap = await page.evaluate(() => document.getElementById(window.jumpedTo).getBoundingClientRect().top
          - document.getElementById("scrollback-provenance").getBoundingClientRect().bottom)
        must(gap >= 0 && gap < 60, "A jump lands " + Math.round(gap) + " px below the pill at " + width + " px in " + title)
      }
    }
  }},
  {name: "Show earlier takes a press at the top of a thread, here and linked", run: pressesEarlier},
  {name: "phone takes a press on Show earlier at the top of a thread, here and linked", size: "phone", run: pressesEarlier},
  {name: "a click far up goes to that turn, however long the thread", async run({page, open}) {
    await open("Read the harbour logs")
    const box = await page.locator("#thread-rail [data-track]").boundingBox()
    const title = page.locator("#thread-rail [data-roll] [data-middle] [data-slot=title]")
    await page.mouse.move(box.x + 15, box.y + box.height / 2)
    await title.waitFor()
    const first = page.locator("#entries > *", {hasText: "Question 1 about"})
    // Notches in quick order turn ever more turns.
    await until(async () => {
      await page.mouse.wheel(0, -400)
      return /Question 1 about/.test(await title.innerText())
    }, "The strip does not reach turn 1", 30000)
    // Where that machine has to read back page by page, a second click goes on.
    for (let k = 0; k < 4 && !await first.count(); k++) {
      await page.mouse.move(box.x + 15, box.y + box.height / 2 + k)
      for (let up = 0; up < 60 && !/Question 1 about/.test(await title.innerText()); up++) { await page.mouse.wheel(0, -400); await wait(60) }
      await page.mouse.down()
      await page.mouse.up()
      await first.waitFor({timeout: 25000}).catch(() => {})
    }
    await until(() => first.evaluate(el =>
      Math.abs(el.getBoundingClientRect().top - document.querySelector("#thread-top").getBoundingClientRect().bottom) < 120), "Question 1 is not in view")
  }},
  {name: "an old message names its day", async run({page, open, palette, go, rows, inView}) {
    // A day of last year has its year.
    const day = /\b(Mon|Tue|Wed|Thu|Fri|Sat|Sun|[A-Z][a-z]{2} \d+( \d{4})?,) \d+:\d+/
    await go("/")
    await palette("attempt number")
    await rows.filter({hasText: "attempt number"}).first().click()
    await until(() => inView("attempt number"), "The message is not in view")
    const said = page.locator("[data-entry]", {hasText: "attempt number"}).last()
    must(day.test(await said.innerText()), "It reads " + await said.innerText())
    await page.screenshot({path: path.join(proof, "day-found.png")})
    await open("Payments lead")
    const line = page.locator("[data-entry=divider]")
    must(await line.count() === 1, "The linked thread has " + await line.count() + " day lines")
    await line.scrollIntoViewIfNeeded()
    await page.screenshot({path: path.join(proof, "day-linked.png")})
  }},
  {name: "every row of More has a name", async run({page, open}) {
    await open("Fix duplicate invoice emails")
    await page.click("#thread-more-toggle")
    const button = page.locator("#thread-snooze-button")
    await button.waitFor()
    must((await button.innerText()).trim(), "Snooze has no words")
    must((await page.locator("#thread-snooze-settle").innerText()).trim(), "Settle has no words")
  }},
  {name: "a copied reference opens anywhere", async run({page, open, inView}) {
    await open("Fix duplicate invoice emails")
    const copied = () => page.evaluate(() => navigator.clipboard.readText())
    const thread = page.url()
    await page.click("#thread-more-toggle")
    await page.click("#thread-copy-link")
    must(await until(copied, "Nothing was copied") === thread, "Copy link gave " + await copied())
    await page.keyboard.press("Escape")
    const asked = page.locator("[data-entry=you]", {hasText: "Check batch 36."})
    await asked.scrollIntoViewIfNeeded()
    await asked.locator("[data-bubble]").click({button: "right"})
    await page.getByText("Copy reference").filter({visible: true}).first().click()
    const text = await until(async () => { const now = await copied(); return now !== thread && now }, "No reference was copied")
    must(text.startsWith(new URL(thread).origin + "/chat/"), "Copied " + text)
    await page.goto(text)
    await until(() => inView("Check batch 36."), "It does not open at the message")
  }},
  // Through the cable's port, which the server does not know.
  {name: "Copy link in the sidebar and in search gives the browser's address", cuttable: true, async run({page, go, threads, palette, rows}) {
    await go("/")
    const here = new URL(page.url()).origin
    const title = "Fix duplicate invoice emails"
    const copy = async row => {
      await page.evaluate(() => navigator.clipboard.writeText(""))
      await row.click({button: "right"})
      await page.getByText("Copy link", {exact: true}).filter({visible: true}).first().click()
      return until(() => page.evaluate(() => navigator.clipboard.readText()), "Nothing was copied")
    }
    const row = threads.filter({hasText: title}).first()
    const link = here + await row.getAttribute("href")
    const rail = await copy(row)
    must(rail === link, "The sidebar gave " + rail + ", not " + link)
    await palette(title)
    const found = await copy(rows.filter({hasText: title}).first())
    must(found === link, "Search gave " + found + ", not " + link)
  }},
  {name: "annotate is ready in 5 s and offers this thread", async run({page, open, key}) {
    await open("Fix duplicate invoice emails")
    await key("ControlOrMeta+Shift+s")
    const canvas = page.locator("[data-annotate-canvas]")
    await until(() => canvas.evaluate(el => el.width > 400 && el.getContext("2d").getImageData(el.width / 2, el.height / 2, 1, 1).data[3] > 0).catch(() => false), "No picture", 5000)
    await page.locator("#annotator textarea").fill("The button is cut off here.")
    must((await page.locator("#annotator-destination-button").innerText()).includes("This thread"), "This thread is not the first choice")
    await page.locator("#annotator-attach").click()
    await until(async () => (await page.locator("#composer-input").inputValue()).includes("cut off"), "The note is not in the message field")
  }},
  {name: "a drawing brought back on Home reaches the chat it came from", async run({page, go, key, composer}) {
    if (webkit) return "Playwright's WebKit is a private window, which keeps no drawing"
    const snap = async () => {
      await key("ControlOrMeta+Shift+s")
      const canvas = page.locator("[data-annotate-canvas]")
      await until(() => canvas.evaluate(el => el.width > 400 && el.getContext("2d").getImageData(el.width / 2, el.height / 2, 1, 1).data[3] > 0).catch(() => false), "No picture")
      return canvas
    }
    await go("/chat/chief-of-staff")
    const box = await (await snap()).boundingBox()
    await page.mouse.move(box.x + 60, box.y + 60)
    await page.mouse.down()
    await page.mouse.move(box.x + 160, box.y + 120, {steps: 5})
    await page.mouse.up()
    await page.locator("#annotator textarea").fill("This line says too much.")
    await wait(600)
    // Left open, as an update or a closed tab leaves it.
    await go("/")
    await snap()
    await page.locator("#annotator-earlier-back").click()
    await until(async () => (await page.locator("#annotator textarea").inputValue()).includes("too much"), "The drawing does not come back")
    await page.locator("#annotator-attach").click()
    await page.waitForURL(/\/chat\/chief-of-staff/)
    await until(async () => (await composer.inputValue()).includes("too much"), "The comment is lost")
    await page.locator("#composer-shelf img").first().waitFor()
  }},
  {name: "words on a card go with the button, also after the card was drawn anew", async run({page, ask, go}) {
    const {hold} = await ask({hold: "Checkout on narrow screens", command: "curl -X DELETE https://example.com/copies/1"})
    const sent = []
    page.on("websocket", socket => socket.on("framesent", ({payload}) => sent.push(String(payload))))
    await go("/")
    const card = page.locator("#object-hold-" + hold)
    await card.locator(".o-own-words textarea").fill("Ask again after the count")
    // As a redraw does: the field moves into a new element around the same buttons.
    await card.locator("[data-own-words]").evaluate(old => {
      const next = old.cloneNode(false)
      old.replaceWith(next)
      next.append(...old.childNodes)
    })
    await card.getByRole("button", {name: "Deny"}).click()
    const deny = await until(() => sent.find(frame => frame.includes('"event":"deny"')), "Deny was not sent")
    must(deny.includes("Ask again after the count"), "Deny went without the words")
  }},
  {name: "a question an agent takes back leaves every page", async run({ask, other, page, go}) {
    for (const [there, title, question] of [
      [ask, "Checkout on narrow screens", "Hide the coupon field?"],
      [other, "Restore test of the backup", "Skip the image files?"]
    ]) {
      const {hold} = await there({ask: title, question})
      await go("/")
      const card = page.locator("#main").getByText(question).filter({visible: true}).first()
      await card.waitFor({timeout: 20000})
      await page.screenshot({path: path.join(proof, "withdraw-" + title.split(" ")[0] + "-asked.png")})
      const at = Date.now()
      await there({withdraw: title, hold})
      await card.waitFor({state: "hidden", timeout: 5000})
      console.log("  " + question + " left after " + (Date.now() - at) + " ms")
      await page.screenshot({path: path.join(proof, "withdraw-" + title.split(" ")[0] + "-gone.png")})
    }
  }},
  {name: "Home and the chief of staff are two pages", async run({page, go, composer, key}) {
    await go("/")
    await page.locator("#home").waitFor()
    must(await composer.count() === 0, "Home has a message field")
    await page.evaluate(() => { document.querySelector("#thread-body").probe = true })
    await page.click("#home-ask-chief")
    await page.waitForURL(/\/chat\/chief-of-staff$/)
    await composer.fill("Half a thought")
    await page.click("#nav-home")
    await page.locator("#home").waitFor()
    must(await page.locator("#nav-home [data-draft]").count() === 0, "Home's row says Draft")
    // The list may hold more than it shows.
    const row = page.locator("#thread-row-chief-of-staff")
    if (!await row.count()) await page.locator("#rail-more").click()
    await row.locator("[data-draft]").waitFor()
    // The browser would open a dropped file in the page's place.
    const kept = await page.evaluate(() => {
      const files = new DataTransfer()
      files.items.add(new File(["x"], "notes.txt"))
      return ["dragover", "drop"].every(type => !document.querySelector("#home").dispatchEvent(
        new DragEvent(type, {dataTransfer: files, bubbles: true, cancelable: true})))
    })
    must(kept, "A dropped file would replace the page")
    // The commands reach the field again, though they did not change since the last visit.
    await page.click("#home-ask-chief")
    await until(async () => await composer.inputValue() === "Half a thought", "The draft is gone")
    must(await page.evaluate(() => document.querySelector("#thread-body").probe), "The page reloaded")
    await composer.fill("")
    await key("/")
    await page.locator("#slash-menu-list [role=option]").first().waitFor()
    await page.click("#nav-home")
    await page.locator("#home").waitFor()
    await page.click("#rail-new-thread")
    await page.click("#new-thread-local")
    await page.waitForURL(/\/chat\/[0-9a-f-]{36}/)
    await wait(300)
    must(await composer.inputValue() === "", "The new thread took a text along")
  }},
  {name: "phone picks the project of a new thread before Send", size: "phone", async run({page, go, composer}) {
    await go("/threads")
    await page.locator("#threads-new-thread").tap()
    await page.locator("#new-thread-local").tap()
    await page.locator("#new-where", {hasText: "No project"}).waitFor()
    await composer.fill("Webhook times out")
    await page.locator("#new-where-project-button").tap()
    await page.locator("#new-where-project-menu").getByText("Payments API").tap()
    const line = page.locator("#new-where", {hasText: "Payments API"})
    await line.waitFor()
    must((await line.innerText()).includes("laptop"), "It does not name the machine")
    await until(async () => await composer.inputValue() === "Webhook times out", "The text stayed behind")
  }},
  {name: "phone keeps a draft over a reload", size: "phone", async run({page, open, composer}) {
    await open("Fix duplicate invoice emails")
    await composer.tap()
    await composer.pressSequentially("Before I choose")
    await wait(1000)
    await page.reload()
    await until(async () => await composer.inputValue() === "Before I choose", "The draft is gone")
  }},
  ...["desk", "phone"].map(size => ({name: size + " answers a linked worker where it asks", ...(size === "phone" && {size}), async run({page, go, open}) {
    const ref = size === "desk" ? "paint-1" : "paint-2"
    const sheet = page.locator("#shell-quick-act-sheet")
    const shot = name => page.screenshot({path: path.join(proof, size + "-linked-" + name + ".png")})
    await go("/workers")
    const card = page.locator("#worker-buildbox--" + ref)
    await card.locator("[id$=-holds]").waitFor()
    await card.scrollIntoViewIfNeeded()
    await shot("worker-asks")
    await card.getByRole("button", {name: "Review"}).click()
    await sheet.getByRole("button", {name: "Raise to 40 permanently"}).waitFor()
    await page.locator("#shell-quick-act-close").click()
    await sheet.waitFor({state: "detached"})
    must(page.url().endsWith("/workers"), "Review on the card left the page")

    await open("Paint for the " + size)
    const bar = page.locator("#delegations-bar", {hasText: "2 waiting on you"})
    await bar.waitFor()
    await shot("delegations")
    await bar.getByRole("button", {name: "Review"}).click()
    await sheet.getByRole("button", {name: "Raise to 40 permanently"}).waitFor()
    await wait(400)
    await shot("raise-limit")
    await sheet.getByRole("button", {name: "Raise to 40 permanently"}).click()
    await sheet.getByText("rm -rf /srv/paint").first().waitFor()
    await page.locator("#shell-quick-act-close").click()
    await sheet.waitFor({state: "detached"})
    await page.locator("#delegations-bar", {hasText: "Order the paint"}).waitFor()

    if (size === "phone") {
      await page.locator("#thread-more-toggle").click()
      await page.locator("#thread-more-activity").click()
    } else await page.evaluate(() => window.dispatchEvent(new Event("ontic:toggle-inspector")))
    await page.locator("[data-value=ledger]").first().click()
    const deny = page.locator("#inspector-ledger [id^=ledger-hold-card-]", {hasText: "rm -rf /srv/paint"}).locator("[id^=ledger-hold-deny-]")
    await deny.first().waitFor()
    await wait(400)
    await shot("ledger")
    // Both threads have the same PM, whose Ledger lists what the workers of either ask. The card
    // is answered where it stands.
    await (size === "desk" ? deny.first() : deny.last()).click()
    await page.locator("#delegations-bar").waitFor({state: "detached"})
  }})),
  // The same sheet for a thread here and one there. It starts no watch, which would ask GitHub.
  ...["desk", "phone"].map(size => ({name: size + " picks a pull request to watch here and on a linked machine", ...(size === "phone" && {size}), async run({page, open}) {
    for (const [at, title] of [["here", "Refund report off by one cent"], ["there", "Paint for the " + size]]) {
      await open(title)
      await page.locator("#thread-more-toggle").click()
      await page.locator("#thread-watch-pr").click()
      // A thread here leads to Pull requests, whose button opens the sheet.
      if (at === "here") {
        await page.waitForURL(/\/prs/)
        await page.getByRole("button", {name: "Watch PR", exact: true}).first().click()
      }
      await page.locator("#watch-pr-sheet").waitFor()
      await page.locator("#watch-pr-mode-repo").click()
      const pick = async (field, text) => {
        await page.locator("#watch-pr-" + field + "-button").click()
        const list = page.locator("#watch-pr-" + field + (size === "phone" ? "-sheet" : "-menu"))
        await list.getByText(text, {exact: true}).first().click()
        await page.locator("#watch-pr-" + field + "-button").getByText(text, {exact: true}).waitFor()
      }
      if (at === "there") must((await page.locator("#watch-pr-target-button").innerText()).includes(title), "This thread is not picked")
      await pick("repo", "acme/payments-api")
      await page.locator("#watch-pr-number").fill("52")
      await page.locator("#watch-pr-note").waitFor({state: "detached"})
      await pick("target", "Payments API PM")
      must(await page.locator("#watch-pr-number").inputValue() === "52", "The number is gone " + at)
      await wait(400)
      await page.screenshot({path: path.join(proof, size + "-watch-pr-" + at + ".png")})
      const wide = await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)
      must(wide <= 0, "The sheet scrolls sideways " + at + " by " + wide)
    }
  }})),
  // A helper's thread leads back to the one that asked it, here and there.
  ...["desk", "phone"].map(size => ({name: size + " goes back from a helper to the thread that asked it", ...(size === "phone" && {size}), async run({page, ask, other, go}) {
    for (const [machine, title, at] of [[ask, "Refund report off by one cent", "/chat/"], [other, "Compare the price lists", "/instances/buildbox/chat/"]]) {
      const {id} = await machine({helper: title})
      await go(at + id)
      const back = page.locator(size === "phone" ? "#thread-back" : "#thread-parent")
      await back.getByText(size === "phone" ? "Payments API PM" : "Helper of Payments API PM").waitFor()
      await page.screenshot({path: path.join(proof, size + "-helper" + at.replaceAll("/", "-") + ".png")})
      const wide = await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)
      must(wide <= 0, "The helper's page scrolls sideways by " + wide)
      await back.click()
      await page.waitForURL(url => url.pathname.startsWith(at) && !url.pathname.endsWith(id))
      await page.locator("#thread-title", {hasText: title}).waitFor()
    }
  }})),
  // The same worker here and there: its card says and does the same on both.
  ...["desk", "phone"].map(size => ({name: size + " reads the card of a linked worker as one here", ...(size === "phone" && {size}), async run({page, ask, other, go}) {
    const cards = [[ask, "roof-" + size, "/chat/"], [other, "mast-" + size, "/instances/buildbox/chat/"]]
    for (const [machine, ref, at] of cards) {
      await machine({worker: "Paint " + ref, ref})
      const key = at === "/chat/" ? ref : "buildbox--" + ref
      const card = page.locator("#worker-" + key), part = name => page.locator("#worker-" + key + "-" + name)
      // The other machine tells of the worker a moment later.
      await until(async () => {
        await go(at + ref)
        return page.locator("#thread-worker").first().isVisible()
      }, "The thread of " + ref + " has no card", 20000)
      if (!await card.isVisible()) await page.locator("#thread-worker summary").first().click()
      await card.getByText("Checks failing").waitFor()
      for (const text of ["Claude", "Started by", "the lock file is older"]) await card.getByText(text).first().waitFor()
      await part("track").waitFor()
      await part("more").locator("summary").click()
      await part("details").getByText("/srv/trees/" + ref).waitFor()
      must(await part("details").getByRole("link", {name: "#41"}).getAttribute("href") === "https://github.com/acme/payments-api/pull/41", "The pull request of " + ref + " has no link")
      await part("pr-unwatch").scrollIntoViewIfNeeded()
      await page.screenshot({path: path.join(proof, size + "-worker-" + key + ".png")})
      await part("pr-unwatch").click()
      await part("pr-watch").waitFor()
      const wide = await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)
      must(wide <= 0, "The page of " + ref + " scrolls sideways by " + wide)
    }

    const spent = "spent-" + size
    await other({worker: "Paint " + spent, ref: spent, quota: true})
    const card = page.locator("#worker-buildbox--" + spent)
    await go("/workers?instance=buildbox")
    const rest = page.locator("#workers-more-stuck")
    await card.or(rest).first().waitFor()
    if (!await card.isVisible()) await rest.click()
    await card.getByText("Run it again on").waitFor()
    await card.scrollIntoViewIfNeeded()
    await page.screenshot({path: path.join(proof, size + "-worker-logins.png")})
    must(await card.getByRole("button", {name: /^Retry on /}).count() === 1, "Retry names no login")
    const [put, more] = [await card.getByRole("button", {name: "Dismiss"}).boundingBox(), await card.getByText("More details").boundingBox()]
    must(!more || put.x + put.width <= more.x || put.y >= more.y + more.height, "Dismiss lies under More details")

    // Its menu: a right click on the desk, the button of the row on the phone.
    const openMenu = async () => {
      if (size === "phone") await page.locator("#worker-buildbox--" + spent + "-row-menu").tap()
      else await card.locator("header").click({button: "right"})
    }
    await openMenu()
    const menu = page.locator("#workers-ctx-menu")
    for (const text of ["Open thread", "Open diff", "Open PR", "Retry", "Copy ticket ref", "Dismiss"]) await menu.getByText(text, {exact: true}).waitFor()
    await page.screenshot({path: path.join(proof, size + "-worker-menu.png")})
    await menu.getByText("Open diff", {exact: true}).click()
    await page.locator("#diff-sheet").getByText("mast.txt").first().waitFor()
    must(!page.url().includes("diff=1"), "The address still asks for the diff")
    await page.screenshot({path: path.join(proof, size + "-worker-diff.png")})
    await go("/workers?instance=buildbox")
    await card.or(rest).first().waitFor()
    if (!await card.isVisible()) await rest.click()
    await card.scrollIntoViewIfNeeded()
    await openMenu()
    await menu.getByText("Dismiss", {exact: true}).click()
    await page.getByText("Dismissed " + spent + " on buildbox.").first().waitFor()
  }})),
  ...["desk", "phone"].map(size => ({name: size + " asks the Operator of a linked machine and retries there", ...(size === "phone" && {size}), async run({page, other, go, open}) {
    const title = "Mast lights, " + size
    await other({stuck: title})
    await go(size === "phone" ? "/threads" : "/")
    const row = page.locator(".o-triage-row:visible", {has: page.locator("a[data-presence=stuck]", {hasText: title})}).first()
    const retry = row.getByRole("button", {name: "Retry: " + title})
    // Those that stopped for one reason can stand folded under one line.
    const fold = page.locator("[data-failures] [aria-expanded=false][aria-controls$=-rows]:visible")
    await row.or(fold).first().waitFor()
    if (await fold.count()) await fold.first().click()
    await retry.waitFor()
    await page.screenshot({path: path.join(proof, size + "-linked-retry.png")})
    await open(title)
    const button = page.locator("[data-entry=object]").getByRole("button", {name: "Ask Operator"})
    await button.waitFor()
    await button.scrollIntoViewIfNeeded()
    await page.screenshot({path: path.join(proof, size + "-linked-ask-operator.png")})
    await button.click()
    await page.waitForURL(/\/instances\/buildbox\/chat\/operator$/)
    await page.getByText(title + "'s turn that ended early").first().waitFor()
    await page.screenshot({path: path.join(proof, size + "-linked-operator.png")})
    await go(size === "phone" ? "/threads" : "/")
    // What they unfolded stands open when they come back.
    await retry.click()
    // The thread runs on its work login, so Retry stays there.
    await page.getByText("Running it again on Claude, work, on buildbox.").first().waitFor()
  }})),
  // A message that starts no session offers the Operator of the thread's machine, here and there.
  ...["desk", "phone"].map(size => ({name: size + " asks the Operator about a message that starts no session", ...(size === "phone" && {size}), async run({page, ask, other, go}) {
    for (const [machine, at] of [[ask, "/chat/"], [other, "/instances/buildbox/chat/"]]) {
      const {id} = await machine({no_folder: "Paint the gate"})
      await go(at + id)
      await page.locator("#composer textarea").fill("Start with the hinges.")
      await page.locator("#composer-send").click()
      const error = page.locator("#composer-error")
      await error.getByText("This thread's folder is not there.").waitFor()
      const button = error.getByRole("button", {name: "Ask Operator"})
      await button.waitFor()
      await page.screenshot({path: path.join(proof, size + "-no-session" + at.replaceAll("/", "-") + ".png")})
      const wide = await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)
      must(wide <= 0, "The page scrolls sideways by " + wide)
      await button.click()
      await page.waitForURL(url => url.pathname === at + "operator" && !url.search)
      await page.getByText(/Starting (Claude|Paint the gate)'s session on Claude/).filter({visible: true}).last().waitFor()
    }
  }})),
  ...["desk", "phone"].map(size => ({name: size + " opens a linked council in place", ...(size === "phone" && {size}), async run({page, open}) {
    await open("A pump for the depot")
    const card = page.locator("[data-entry=council]")
    await card.getByText("2 of 3 answered").waitFor()
    await card.scrollIntoViewIfNeeded()
    await page.screenshot({path: path.join(proof, size + "-linked-council.png")})
    await card.getByText("Council on which pump to buy").click()
    const room = page.locator("#council-room")
    await room.locator("article strong", {hasText: "small"}).waitFor()
    if (size === "phone") await room.locator("#room-seats button").nth(1).click()
    await room.locator("article strong", {hasText: "large"}).waitFor()
    must(!await room.getByText("Ask Operator").count(), "The Operator here is asked about a member there")
    await wait(500)
    await page.screenshot({path: path.join(proof, size + "-linked-council-room.png")})
    await room.locator("#room-close").click()
    await room.waitFor({state: "detached"})
    await card.locator(".o-council-row", {hasText: "Upkeep"}).click()
    const drawer = page.locator("#council-drawer")
    await drawer.locator("strong", {hasText: "large"}).waitFor()
    must(await card.locator(".o-council-row[aria-current=true]", {hasText: "Upkeep"}).count() === 1, "The open member's row is not lit")
    await page.screenshot({path: path.join(proof, size + "-linked-council-answer.png")})
    await drawer.locator("#council-members button", {hasText: "Price"}).click()
    await drawer.locator("strong", {hasText: "small"}).waitFor()
    await drawer.locator("#council-drawer-open").click()
    await page.waitForURL(/\/instances\/buildbox\/chat\//)
    await page.getByText("Buy the small one. It costs half.").first().waitFor()
  }})),
  ...["desk", "phone"].map(size => ({name: size + " opens the board of a linked swarm", ...(size === "phone" && {size}), async run({page, open, go}) {
    await open("Compare the price lists")
    const card = page.locator("#entries [data-entry=swarm]")
    await card.getByRole("link", {name: "Swarm on one price list for all shops"}).click()
    const board = page.locator("#swarm-room")
    await board.locator("[data-post]", {hasText: "They send a file from Monday on."}).waitFor()
    await board.locator("[data-post]", {hasText: "prices.csv"}).waitFor()
    must(await board.locator("[data-post]").count() === 4, "The board does not have its four posts")
    await wait(500)
    await page.screenshot({path: path.join(proof, size + "-linked-swarm-board.png")})
    await board.getByText("Members", {exact: true}).click()
    await board.locator("#swarm-member-rates", {hasText: "Put the rates in one table"}).waitFor()
    await wait(300)
    await page.screenshot({path: path.join(proof, size + "-linked-swarm-members.png")})
    const wide = await page.evaluate(() => document.documentElement.scrollWidth - innerWidth)
    must(wide <= 0, "The page is " + wide + " px too wide")
    await board.locator("#swarm-peek-rates").click()
    const peek = page.locator("#worker-peek-drawer")
    await peek.getByText("Put the rates in one table").waitFor()
    await wait(500)
    must(await page.evaluate(() => {
      const box = document.querySelector("#worker-peek-title").getBoundingClientRect()
      return document.querySelector("#worker-peek-drawer").contains(document.elementFromPoint(box.x + 4, box.y + 4))
    }), "Peek lies under the board")
    await page.screenshot({path: path.join(proof, size + "-linked-swarm-peek.png")})
    await page.locator("#worker-peek-close").click()
    await peek.waitFor({state: "detached"})
    await board.getByText("Artifacts", {exact: true}).click()
    await board.locator("#swarm-artifacts-none").waitFor()
    await page.locator("#swarm-close").click()
    await go(page.url().replace(/^https?:\/\/[^/]+|\?.*$/g, "") + "?evidence=overview")
    await page.locator("#inspector-work").waitFor()
    await wait(600)
    await page.screenshot({path: path.join(proof, size + "-linked-swarm-activity.png")})
    await page.locator("#inspector-swarm", {hasText: "One price list for all shops"}).getByRole("link", {name: "Open board"}).click()
    await board.waitFor()
    await page.locator("#swarm-close").click()
    await board.waitFor({state: "detached"})
  }})),
  // Last of the swarm's checks: its board is gone after it.
  {name: "phone writes on the board of a linked swarm, stops it and deletes it", size: "phone", async run({page, open}) {
    await open("Compare the price lists")
    await page.locator("#entries [data-entry=swarm]").getByRole("link", {name: "Swarm on one price list for all shops"}).click()
    const board = page.locator("#swarm-room")
    const field = board.locator("#swarm-input")
    await field.fill("Round every price to ten cents.")
    await board.locator("#swarm-send").click()
    // What they write while buildbox takes the post stays in the field. In one step, for
    // fill() selects first and inserts later, and the answer may come between the two.
    await field.evaluate(el => {
      el.value = "And the next one"
      el.dispatchEvent(new Event("input", {bubbles: true}))
    })
    await board.locator("[data-post]", {hasText: "Round every price to ten cents."}).waitFor()
    await wait(500)
    must(await field.inputValue() === "And the next one", "The field reads " + await field.inputValue())
    await page.screenshot({path: path.join(proof, "phone-linked-swarm-write.png")})
    await board.locator("#swarm-send").click()
    await board.locator("[data-post]", {hasText: "And the next one"}).waitFor()
    await until(async () => await field.inputValue() === "", "The field keeps a post that arrived")
    must(await board.locator("[data-post]").count() === 6, "A post stands there twice")
    await board.locator("#swarm-stop").click()
    await board.locator("#swarm-asks").waitFor()
    await wait(300)
    await page.screenshot({path: path.join(proof, "phone-linked-swarm-stop.png")})
    await board.locator("#swarm-stop-now").click()
    await board.locator("#swarm-delete").click()
    await board.locator("#swarm-asks", {hasText: "Its 6 posts"}).waitFor()
    await wait(300)
    await page.screenshot({path: path.join(proof, "phone-linked-swarm-delete.png")})
    await board.locator("#swarm-delete-now").click()
    await board.waitFor({state: "detached"})
    must(!page.url().includes("swarm="), "The address still names the board")
  }},
  ...["desk", "phone"].map(size => ({name: size + " opens the files of a linked turn", ...(size === "phone" && {size}), async run({page, open}) {
    await open("Pump installed")
    const files = page.locator("[data-entry=run] [id$=-diff]").last()
    await files.getByText("valve.md").waitFor()
    await files.scrollIntoViewIfNeeded()
    await page.screenshot({path: path.join(proof, size + "-linked-turn.png")})
    await files.click()
    const sheet = page.locator("#diff-sheet")
    await sheet.locator("#diff-total", {hasText: "1 file"}).waitFor()
    await sheet.locator("#diff-file-0").click()
    await sheet.getByText("Open it by hand once a month.").waitFor()
    must(!await sheet.getByText("tide.md").count(), "Another file of the folder is in the turn's diff")
    // VS Code opens the folder and the file there over SSH, from the desk alone.
    must(await sheet.locator("#diff-vscode, #diff-vscode-0").filter({visible: true}).count() === (size === "phone" ? 0 : 2), "The links to VS Code are not as they should be")
    await page.screenshot({path: path.join(proof, size + "-linked-turn-diff.png")})
    await sheet.locator("#diff-scope-uncommitted").click()
    await sheet.getByText("tide.md").first().waitFor()
    await page.locator("#diff-close").click()
    await sheet.waitFor({state: "detached"})
    await page.goto(page.url().split("?")[0] + "?evidence=latest")
    await page.locator("#evidence-drawer-title").waitFor()
    must(!await page.locator("#activity-elsewhere").count(), "Activity still says that something is elsewhere")
  }})),
  {name: "the preview of a linked branch opens here", async run({page, open}) {
    await open("Pump installed")
    await page.locator("#thread-more-toggle").click()
    await page.locator("#thread-more-preview").waitFor()
    await page.screenshot({path: path.join(proof, "linked-preview-header.png")})
    const [app] = await Promise.all([page.waitForEvent("popup"), page.click("#thread-more-preview")])
    await app.waitForURL(/^http:\/\/preview-[a-z2-7]{32}\.localhost:\d+\//)
    // Its sign-in page is a LiveView, so its WebSocket went over the link too.
    await app.locator("[data-phx-main].phx-connected").waitFor()
    must(await app.title(), "The app has no title")
    await app.screenshot({path: path.join(proof, "linked-preview-app.png")})
    await app.close()
  }},
  {name: "the preview of a linked branch stops from here", async run({page, open}) {
    await open("Pump installed")
    const stop = page.locator("#thread-preview-stop")
    for (const [size, width, height] of [["desk", 1280, 900], ["phone", 390, 844]]) {
      await page.setViewportSize({width, height})
      await page.locator("#thread-more-toggle").click()
      await stop.waitFor()
      await wait(400)
      await page.screenshot({path: path.join(proof, "linked-preview-" + size + ".png")})
      if (size === "desk") await page.keyboard.press("Escape")
    }
    await stop.click()
    await page.getByText("Stopping the preview on buildbox.").waitFor()
    await page.locator("#thread-more-toggle").click()
    await page.locator("#thread-more-toggle[aria-expanded=true]").waitFor()
    await stop.waitFor({state: "detached"})
  }},
  {name: "phone opens the diff of a branch", size: "phone", async run({page, open}) {
    await open("Store money as cents")
    await page.locator("#thread-more-toggle").tap()
    await page.getByText("Diff", {exact: true}).filter({visible: true}).first().tap({timeout: 3000})
    await page.locator("#diff-body").waitFor()
    await until(() => page.locator("#diff-sheet").evaluate(el => {
      const box = el.getBoundingClientRect()
      return Math.round(box.top) === 0 && Math.round(box.bottom) === innerHeight
    }), "The diff does not fill the screen")
    const at = page.url()
    await wait(500)
    await page.goBack()
    await page.locator("#diff-sheet").waitFor({state: "detached"})
    must(page.url() === at, "Back left the thread")
  }},
  {name: "an agent on a linked machine takes a tool and skills from its sheet", async run({page, go, key}) {
    await go("/instances/buildbox/agents/triage-pm")
    await page.click("#linked-agent-edit")
    const chip = name => page.locator("#chip-skills-" + name)
    const list = page.locator("#skills-picker-list")
    await page.locator("#edit-agent-tools > summary").click()
    const before = await page.innerText("#edit-agent-version")
    const tool = page.locator("#tool-agents-all")
    must(await tool.getAttribute("aria-checked") === "false", "The tool is on already")
    await tool.click()
    await page.locator("#tool-agents-all[aria-checked=true]").waitFor()
    await page.locator("#edit-agent-tools > summary").click()

    // The list of what buildbox has opens whole inside the sheet, and Escape closes it alone.
    await page.locator("#edit-agent-skills > summary").click()
    await page.click("#show-skills")
    const option = list.getByText("tides", {exact: true})
    await option.waitFor()
    await wait(400)
    await page.screenshot({path: path.join(proof, "linked-agent-skills.png")})
    must(await option.evaluate(el => {
      const {left, top, width, height} = el.getBoundingClientRect()
      return el.closest("[role=listbox]").contains(document.elementFromPoint(left + width / 2, top + height / 2))
    }), "Something lies over the list")
    await key("Escape")
    await list.waitFor({state: "hidden"})
    must(await page.locator("#edit-agent-form").isVisible(), "Escape closed the sheet too")

    await page.click("#show-skills")
    await option.click()
    await chip("tides").waitFor()
    await until(async () => await page.inputValue("#add-skills-item") === "", "The box keeps the picked name")
    await page.keyboard.type("charts")
    await key("Enter")
    await chip("charts").waitFor()
    must(await page.innerText("#edit-agent-version") === before, "It was saved before Save")

    await page.click("#edit-agent-save")
    await page.locator("#edit-agent-saved", {hasText: "Saved as v"}).waitFor()
    await page.click("#edit-agent-done")
    await go("/instances/buildbox/agents/triage-pm")
    const card = page.locator("#linked-agent-tools")
    await card.waitFor()
    const text = await card.innerText()
    for (const name of ["Agents", "tides", "charts"]) must(text.includes(name), name + " is not in " + text)
  }},
  // From Edit agent on a linked thread to the versions of its agent there, and back to an earlier one.
  ...["desk", "phone"].map(size => ({name: size + " restores a version from Edit agent on a linked thread", ...(size === "phone" && {size}), async run({page, go}) {
    await go("/instances/buildbox/chat/triage-pm")
    if (size === "phone") await page.locator("#thread-more-toggle").click()
    await page.click(size === "phone" ? "#thread-definition-phone" : "#thread-definition")
    const before = Number((await page.innerText("#edit-agent-version")).match(/\d+/)[0])
    await page.fill("#edit-agent-form textarea[name=instructions]", "Read the tide table first, " + size + ".")
    await page.click("#edit-agent-save")
    await page.locator("#edit-agent-saved", {hasText: "Saved as v" + (before + 1)}).waitFor()
    const link = page.locator("#edit-agent-history")
    await link.scrollIntoViewIfNeeded()
    await page.screenshot({path: path.join(proof, size + "-agent-history-link.png")})
    await link.click()
    await page.waitForURL(url => url.pathname === "/instances/buildbox/agents/triage-pm")
    await page.click("#version-" + (before + 1) + "-toggle")
    await page.locator("#version-" + (before + 1) + "-diff", {hasText: "Read the tide table first, " + size}).waitFor()
    await page.locator("#linked-agent-history").scrollIntoViewIfNeeded()
    await page.screenshot({path: path.join(proof, size + "-agent-history.png")})
    const wide = await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)
    must(wide <= 0, "The page scrolls sideways by " + wide)
    await page.click("#restore-" + before)
    await page.locator("#linked-agent-said", {hasText: "Restored v" + before + " as v" + (before + 2)}).waitFor()
  }})),
  {name: "phone reads the sheet of a linked machine to its end and closes it", size: "phone", async run({page, go}) {
    await go("/instances?item=buildbox")
    const sheet = page.locator("#peer-sheet"), body = page.locator("#peer-sheet-body")
    const inside = async e => { const b = await e.boundingBox(); return b.y >= 0 && b.y + b.height <= 844 }
    await page.locator("#peer-sheet-meters, #peer-sheet-link").first().waitFor()
    await wait(800)
    must(await inside(sheet), "The sheet is taller than the phone")
    must(await inside(page.locator("#peer-sheet-close")), "Close is out of sight")
    await page.screenshot({path: path.join(proof, "phone-machine-sheet.png")})
    await body.evaluate(e => e.scrollTo(0, e.scrollHeight))
    must(await inside(page.locator("#peer-sheet-link")), "The end of the sheet is out of reach")
    await page.locator("#peer-sheet-close").tap()
    await sheet.waitFor({state: "hidden"})
  }},
  // It only reports: a button that the linked thread lacks stands in the table and fails nothing.
  {name: "a linked thread has every button of its own page", async run({page, there, open}) {
    const lacks = []
    await open("Compare the price lists")
    const link = new URL(page.url()).pathname.replace("/instances/buildbox", "")
    // The two installs share the cookies of localhost, so its own page needs a context of its own.
    const context = await page.context().browser().newContext({viewport: page.viewportSize()})
    try {
      const own = await context.newPage()
      own.setDefaultTimeout(8000)
      await signIn(own, there)
      await own.goto(there + link)
      await own.locator(".phx-connected #composer-input").waitFor()
      const places = {
        page: async () => {},
        more: async tab => { await tab.locator("#thread-more-toggle").click(); await tab.locator("#thread-more").waitFor() }
      }
      for (const [place, go] of Object.entries(places)) {
        for (const tab of [own, page]) await go(tab)
        let missing
        await until(async () => {
          const [has, shows] = [await buttons(own), await buttons(page)]
          missing = has.filter(name => !shows.includes(name))
          return has.length > 5 && missing.length === 0
        }, "waiting", 12000).catch(() => {})
        await page.screenshot({path: path.join(proof, "linked-buttons-" + place + ".png")})
        await own.screenshot({path: path.join(proof, "own-buttons-" + place + ".png")})
        lacks.push(...missing.map(name => name + " (" + place + ")"))
      }
      return lacks.length ? "lacks " + lacks.join(", ") : ""
    } finally { await context.close() }
  }},
  {name: "what a linked machine says of a time reads in the zone of the browser", async run({page, other, open}) {
    await other({stuck: "Boiler test in the cellar"})
    await open("Boiler test in the cellar")
    const state = await page.context().storageState()
    // The end of the turn comes as a sentence from the other machine, and each clock is minutes of a day.
    const read = async (timezoneId, clock) => {
      const context = await page.context().browser().newContext({viewport: {width: 1440, height: 900}, storageState: state, timezoneId})
      try {
        const tab = await context.newPage()
        tab.setDefaultTimeout(8000)
        await tab.goto(page.url())
        const line = tab.getByText(/exited mid-turn .*\d:\d\d/).first()
        await line.waitFor()
        await tab.screenshot({path: path.join(proof, "linked-time-" + clock + ".png")})
        const [, h, m, half] = (await line.innerText()).match(/(\d+):(\d\d)\s([AP]M)/)
        return (h % 12 + (half === "PM" ? 12 : 0)) * 60 + Number(m)
      } finally { await context.close() }
    }
    const london = await read("Etc/UTC", "utc"), tokyo = await read("Asia/Tokyo", "tokyo")
    must((tokyo - london + 1440) % 1440 === 9 * 60, "Tokyo reads " + tokyo + " where UTC reads " + london)
  }},
  {name: "a waiting row shows its machine and its state whole", async run({other, page, go}) {
    await other({ask: "Restore test of the backup", question: "Which copy first?"})
    await go("/")
    const row = page.locator("#rail-scroll [data-thread-row]", {hasText: "Restore test"}).filter({visible: true}).first()
    await row.locator("[data-word], [data-ask]").first().waitFor({state: "attached", timeout: 20000})
    await machineAndStateWhole(row)
  }},
  {name: "phone waiting row shows its machine and its state whole", size: "phone", async run({other, page, go}) {
    await other({ask: "Restore test of the backup", question: "Which copy first?"})
    await go("/threads")
    const row = page.locator("[data-thread-row]", {hasText: "Restore test"}).filter({visible: true}).first()
    await row.locator("[data-word], [data-ask]").first().waitFor({state: "attached", timeout: 20000})
    await machineAndStateWhole(row)
  }},
  {name: "a linked card in its thread takes a picture, and a drawing answers one", async run({page, other, open, key}) {
    const title = "Restore test of the backup"
    const answered = hold => until(async () => { const answer = await other({answer: hold}); return answer.choice && answer }, "The answer never arrived", 20000)
    const card = page.locator("#thread-workbench[data-state=open] .o-workbench-item:not([hidden]) [data-own-words]")
    const {hold} = await other({ask: title, question: "Which of the two layouts?", options: [{label: "The first"}, {label: "Keep both"}]})
    await open(title, {bare: true})
    const line = question => page.locator("#thread-body [data-pill='Decide " + question + "'] button").click({timeout: 20000})
    await line("Which of the two layouts?")
    await card.locator("textarea").fill("The left one, as marked.")
    await card.locator("textarea").evaluate(async field => {
      const canvas = Object.assign(document.createElement("canvas"), {width: 40, height: 30})
      canvas.getContext("2d").fillRect(0, 0, 40, 30)
      const data = new DataTransfer()
      data.items.add(new File([await new Promise(done => canvas.toBlob(done))], "layout.png", {type: "image/png"}))
      field.dispatchEvent(new ClipboardEvent("paste", {clipboardData: data, bubbles: true, cancelable: true}))
    })
    await wait(1500)
    await page.screenshot({path: path.join(proof, "linked-card-picture.png")})
    await page.setViewportSize({width: 390, height: 844})
    await wait(600)
    await page.screenshot({path: path.join(proof, "linked-card-picture-phone.png")})
    await page.setViewportSize({width: 1440, height: 900})
    await wait(600)
    const problem = await card.locator("[data-problem]").innerText()
    must(!problem, "The card says: " + problem)
    await card.locator("[data-files-list] li:not([aria-busy])", {hasText: "layout.png"}).waitFor()
    await card.getByRole("button", {name: "Keep both"}).click()
    const first = await answered(hold)
    must(first.choice === "Keep both" && first.note.startsWith("The left one") && first.files === 1, "It arrived as " + JSON.stringify(first))

    const {hold: second} = await other({ask: title, question: "Is the total in the right place?", options: [{label: "Leave it"}, {label: "Keep both"}]})
    await line("Is the total in the right place?")
    await page.locator("#thread-workbench[data-state=open] .o-workbench-item:not([hidden])", {hasText: "Is the total in the right place?"}).waitFor({timeout: 20000})
    await key("ControlOrMeta+Shift+s")
    await page.locator("#annotator textarea").fill("It belongs under the line.")
    await page.locator("#annotator-canvas").waitFor({timeout: 20000})
    await page.locator("#annotator-destination-button").click()
    await page.getByText("Answer the decision", {exact: true}).locator("visible=true").click()
    await wait(400)
    await page.screenshot({path: path.join(proof, "linked-decision-drawing.png")})
    await page.locator("#annotator-send").click()
    const drawn = await answered(second)
    must(drawn.choice.startsWith("It belongs under the line.") && drawn.files === 1, "The drawing arrived as " + JSON.stringify(drawn))
  }},
  {name: "phone answers a linked machine's question", size: "phone", async run({other, page, go, threads}) {
    await other({ask: "Restore test of the backup", question: "Delete the old backups?"})
    await go("/threads")
    await until(() => threads.filter({hasText: "Restore test"}).filter({hasText: "Waiting"}).count(), "The row does not wait", 20000)
    await threads.filter({hasText: "Restore test"}).first().tap()
    await page.locator("#main").getByText("Delete the old backups?").first().waitFor({timeout: 8000})
  }},
  {name: "phone shows every choice of a long decision", size: "phone", async run({ask, other, page, go}) {
    const long = {
      topic: "Update path for older installs",
      question: "Older installs cannot update by themselves, because the first release has no updater. " +
        "The new one can move them, but only once it runs there. Shall we merge the bridge now?",
      impact: "The bridge installs the new release beside the old one, copies the database and switches over. " +
        "It was tried on two throwaway installs. ".repeat(6) + "Until it is merged, every older install stops halfway.",
      options: [
        {label: "Merge it", summary: "Older installs move over the next time they check. " + "Nobody has to do anything by hand. ".repeat(3)},
        {label: "Not yet", summary: "Nothing changes, and older installs stay where they are. " + "The question comes back next week. ".repeat(3)}
      ]
    }
    await ask({ask: "Checkout on narrow screens", ...long})
    await other({ask: "Restore test of the backup", ...long})
    for (const [width, height] of [[393, 660], [375, 550]]) {
      await page.setViewportSize({width, height})
      for (const title of ["Checkout on narrow screens", "Restore test of the backup"]) {
        await go("/threads")
        await page.locator(".o-triage-row:visible", {hasText: title}).locator("[title^='Act on']").first().click({timeout: 20000})
        const sheet = page.locator("#shell-quick-act-sheet")
        await sheet.waitFor()
        // The oldest comes first, and an earlier check may have left one.
        const next = page.locator("#shell-quick-act-after")
        const mine = sheet.getByText("Update path for older installs").first()
        await until(async () => {
          if (await mine.isVisible()) return true
          if (await next.count() && await next.isEnabled()) await next.click()
          return false
        }, "The decision is not in the sheet of " + title)
        await wait(500)
        for (const name of ["Merge it", "Not yet", "Dismiss"]) {
          const choice = sheet.getByRole("button", {name, exact: true})
          const seen = await choice.evaluate(el => {
            const {x, y, width, height} = el.getBoundingClientRect()
            return [y + 2, y + height / 2, y + height - 2].every(at => el.contains(document.elementFromPoint(x + width / 2, at)))
          })
          must(seen, name + " is not in sight in " + title + " at " + width + "x" + height)
        }
      }
    }
  }},
  {name: "a tap right after Escape opens the evidence again", async run({page, open, key}) {
    await open("Retry of the evening import")
    const row = page.locator("#entries a[id^=run-][id$=-evidence]").last()
    const drawer = page.locator("#evidence-drawer")
    const open_ = () => drawer.evaluateAll(all => all.some(el => el.dataset.state === "open" &&
      !el.classList.contains("o-drawer-closing") && el.getBoundingClientRect().width > 0))
    const tap = () => row.evaluate(el => el.click())
    await page.evaluate(() => window.liveSocket.enableLatencySim(400))
    // Beside the thread the server hears of the close at once, over it after its exit.
    for (const [width, pause] of [[1440, 60], [1000, 0], [1000, 250]]) {
      await page.setViewportSize({width, height: 900})
      await tap()
      await until(open_, "The evidence does not open at " + width)
      await wait(600)
      await key("Escape")
      await wait(pause)
      await tap()
      await wait(2000)
      must(await open_(), "The tap after Escape did nothing at " + width + ", " + pause + " ms")
      await key("Escape")
      await until(async () => !await drawer.count(), "Escape no longer closes it at " + width)
      // A click on the row of an open drawer closes it, and it stays closed.
      await tap()
      await until(open_, "The evidence does not open again at " + width)
      await wait(600)
      const at = await row.boundingBox()
      await page.mouse.click(at.x + 6, at.y + at.height / 2)
      await wait(2000)
      must(!await open_(), "A click on its row keeps the drawer open at " + width)
    }
    await page.evaluate(() => window.liveSocket.disableLatencySim())
  }},
  {name: "the sidebar hides and comes back by its button, Cmd+S and the palette", async run({page, open, go, composer, key, palette, ask}) {
    const button = page.locator("#sidebar-toggle"), rail = page.locator("#rail")
    const left = () => page.locator("#main").evaluate(el => Math.round(el.getBoundingClientRect().left))
    const spot = async () => JSON.stringify(await button.evaluate(el => { const b = el.getBoundingClientRect(), m = document.getElementById("main").getBoundingClientRect(); return [b.left - m.left, b.top - m.top] }))
    const settled = () => page.waitForFunction(() => document.getAnimations().every(a => a.effect.getTiming().iterations === Infinity || a.playState !== "running"))
    await open("Fix duplicate invoice emails")
    const width = await rail.evaluate(el => el.offsetWidth), shown = await left(), place = await spot()
    must(width > 200 && shown > width, "The sidebar is not there")
    // The reader stands in the middle of a long thread.
    await page.locator("#main").hover()
    await page.mouse.wheel(0, -1500)
    await wait(600)
    const read = await page.evaluate(() => {
      const head = document.querySelector("#thread-top").getBoundingClientRect().bottom
      const el = [...document.querySelectorAll("[data-entry]")].find(el => el.getBoundingClientRect().top >= head)
      window.readerSaw = el
      return {top: el.getBoundingClientRect().top}
    })
    const top = () => page.evaluate(() => window.readerSaw.getBoundingClientRect().top)
    await button.click()
    await settled()
    must(await left() === shown - width, "The page did not take the room")
    must(await page.locator("#rail-toolbar").isVisible() && !await page.locator("#rail-scroll").isVisible(), "The icons went too, or the list stayed")
    must(Math.abs(await top() - read.top) < 3, "The reader's place moved by " + (await top() - read.top))
    must(await button.getAttribute("aria-label") !== "Hide sidebar", "The button still says Hide")
    must(await page.locator("#sidebar-count").isVisible(), "Something waits, and the button has no number")
    must((await page.locator("#sidebar-count").textContent()).trim() === (await page.locator("#nav-home-count").textContent()).trim(), "The button and Home count differently")
    must(await button.evaluate(el => el.querySelector("#sidebar-count").getBoundingClientRect().bottom <= el.querySelector("[class*=hero-]").getBoundingClientRect().top + 2), "The number covers the icon")
    await page.screenshot({path: path.join(proof, "sidebar-hidden.png")})
    await page.reload()
    await page.locator(".phx-connected").first().waitFor()
    must(await left() === shown - width, "A reload brought it back")
    const tour = async () => { for (const to of ["/", "/projects", "/workers", "/tickets", "/agents", "/prs", "/artifacts", "/schedules", "/sessions", "/instances", "/settings", "/look", "/projects/payments-api"]) {
      await go(to)
      must(await spot() === place, "The button moved on " + to)
      const under = await button.evaluate(el => {
        const b = el.getBoundingClientRect()
        return [...document.querySelectorAll("#main :is(h1, h2, p, a, button, span)")].find(o => {
          const r = o.getBoundingClientRect()
          return r.width > 1 && r.height > 1 && r.left < b.right && r.right > b.left && r.top < b.bottom && r.bottom > b.top && o.checkVisibility({visibilityProperty: true})
        })?.outerHTML.slice(0, 120)
      })
      must(!under, "The button covers something on " + to + ": " + under)
    } }
    await tour()
    await open("Fix duplicate invoice emails")
    await composer.fill("The ferry leaves at nine")
    await key("ControlOrMeta+s")
    await settled()
    must(await left() === shown && await rail.evaluate(el => el.offsetWidth) === width, "Cmd+S did not bring it back at its width")
    must(await composer.inputValue() === "The ferry leaves at nine", "Cmd+S took the draft")
    await page.locator("#thread-top").click({position: {x: 300, y: 5}})
    await key("ControlOrMeta+d")
    await until(async () => await composer.inputValue() === "", "Cmd+D did not put the draft aside")
    must(!await page.locator("#diff-sheet").isVisible(), "Cmd+D opened the diff")
    await key("ControlOrMeta+d")
    await until(async () => await composer.inputValue() !== "", "Cmd+D did not bring the draft back")
    await composer.fill("")
    await key("ControlOrMeta+d")
    must(await composer.inputValue() === "", "Cmd+D with no draft did something")
    await palette("hide sidebar")
    await page.locator("[data-palette-row]:visible", {hasText: "Hide sidebar"}).first().click()
    await until(async () => await left() === shown - width, "The palette did not hide it")
    await key("ControlOrMeta+s")
    await page.setViewportSize({width: 1000, height: 800})
    await tour()
  }},
  {name: "drafts outlive a browser that loses them, and it says so once", async run({page, open, go, composer, key, rowOf}) {
    const title = "Refund report off by one cent"
    const note = page.locator("#composer-stash-note")
    const says = page.locator("#drafts-failing", {hasText: "This app cannot save right now. Copy unsent text, then quit and reopen it."})
    const chip = page.locator("#composer [data-chip]", {hasText: "Pier 4"})
    await open(title)
    const at = new URL(page.url()).pathname
    await composer.fill("From before")
    await leaveField(page)
    await loseWrites(page)
    await composer.fill("The ferry leaves at nine")
    must(!await says.isVisible(), "It speaks before it knows")
    const main = () => page.locator("#main").boundingBox()
    const before = await main()
    // The check after "From before" was good, so the next one comes a minute later.
    await says.waitFor({timeout: 70000})
    must(JSON.stringify(await main()) === JSON.stringify(before), "The line moved the page")
    await page.screenshot({path: path.join(proof, "drafts-failing.png")})
    await (await rowOf("Store money as cents")).click()
    await until(async () => await composer.inputValue() === "", "The text followed into another thread")
    must(await says.count() === 1 && await says.isVisible(), "The line left with the page")
    await (await rowOf(title)).locator("[data-draft]").waitFor()
    await page.locator("#drafts-failing-toast-dismiss").click()
    await says.waitFor({state: "hidden"})
    await go(at)
    await until(async () => await composer.inputValue() === "The ferry leaves at nine", "The draft is gone, or the old one is back")
    await page.evaluate(() => {
      const band = document.querySelector("#dock-band")
      window.liveSocket.main.getHook(band).pushEvent("chip-add", {kind: "quote", label: "Pier 4", by: "agent", body: "Pier 4"})
    })
    await chip.waitFor()
    await go(at)
    await chip.waitFor()
    await composer.focus()
    await key("ControlOrMeta+d")
    await note.waitFor()
    await go(at)
    must(await composer.inputValue() === "", "The stashed text came back into the field")
    await note.waitFor()
    await composer.focus()
    await key("ControlOrMeta+d")
    await until(async () => await composer.inputValue() === "The ferry leaves at nine", "The stash is gone")
    await composer.fill("")
    await go(at)
    must(await composer.inputValue() === "", "A cleared draft came back")
    must(!await note.isVisible(), "The stash came back")
    await composer.fill("Once more")
    await wait(2600)
    must(!await says.isVisible(), "It says it a second time")
  }},
  {name: "a held message goes out once after a reload", cuttable: true, async run(hands) {
    const {page, hold, arrives} = await holds(hands)
    await arrives("Paint the harbor rail.", await hold("Paint the harbor rail."))
    // localStorage keeps this one for good: its removal is lost.
    const seen = await hold("Oil the harbor crane.")
    await loseWrites(page)
    await arrives("Oil the harbor crane.", seen)
    must(await page.evaluate(() => Object.entries(localStorage).some(([key, value]) => key.endsWith(":held") && value.includes("crane"))),
      "The check lost nothing")
  }},
  {name: "a held message goes out once after a reload when the browser loses writes", cuttable: true, async run(hands) {
    const {page, hold, arrives} = await holds(hands)
    await loseWrites(page)
    const seen = await hold("Count the harbor buoys.")
    must(await page.evaluate(() => !Object.values(localStorage).some(value => value.includes("buoys"))), "localStorage kept it")
    await arrives("Count the harbor buoys.", seen)
  }},
  {name: "a held message from before a restart is offered, never sent by itself", cuttable: true, async run(hands) {
    const {page, ask} = hands, title = "Harbor log", text = "Grease the harbor winch."
    await ask({start: title})
    const {at, hold, arrives} = await holds(hands, title)
    const seen = await hold(text)
    const held = await page.evaluate(() => Object.entries(localStorage).find(([key]) => /^ontic:draft:.*:held$/.test(key)))
    must(held && held[1].includes(text), "localStorage does not hold it")
    await arrives(text, seen)
    await ask({end: title})
    // The app starts again: a new tab, and localStorage has the message it could not remove.
    const state = await page.context().storageState()
    const again = await page.context().browser().newContext({viewport: {width: 1440, height: 900}, storageState: state})
    try {
      const tab = await again.newPage(), sent = sends(tab, text)
      tab.setDefaultTimeout(8000)
      const visit = async () => {
        await tab.goto(new URL(at, page.url()).href)
        await tab.locator(".phx-connected").first().waitFor()
      }
      await tab.goto(new URL("/login", page.url()).href)
      await tab.evaluate(([key, value]) => {
        const items = JSON.parse(value).map(item => ({...item, at: Date.now() - 3600000}))
        localStorage.setItem(key, JSON.stringify(items))
      }, held)
      await visit()
      const offer = tab.locator("#composer-recovery", {hasText: "Not sent"})
      await offer.waitFor()
      await wait(1500)
      // They may start the app a second time before they decide.
      await tab.evaluate(() => sessionStorage.clear())
      await visit()
      await offer.waitFor()
      await wait(1500)
      must(sent.length === 0, "It went out by itself")
      await tab.screenshot({path: path.join(proof, "held-offered.png")})
      await tab.locator("#composer-restore").click()
      must(await tab.locator("#composer-input").inputValue() === text, "Restore gave no text")
      await tab.locator("#composer-input").fill("")
      await visit()
      await wait(1500)
      must(!await offer.isVisible() && sent.length === 0, "It is offered or sent after Restore")
    } finally { await again.close() }
  }},
  {name: "two tabs that change one draft with no connection send both messages", cuttable: true, async run({page, open, composer, line}) {
    await open("Checkout on narrow screens", {bare: true})
    await composer.fill("Plan")
    const {other, there} = await second(page)
    must(await there.inputValue() === "Plan", "The other tab misses the draft")
    const texts = ["Plan the north quay", "Plan the south quay"]
    const seen = [sends(page, texts[0]), sends(other, texts[1])]
    // Each listens from its next connection on.
    line.cut()
    await Promise.all([connected(page, false), connected(other, false)])
    await composer.fill(texts[0])
    await there.fill(texts[1])
    await composer.press("Enter")
    await there.press("Enter")
    for (const tab of [page, other]) await tab.getByText("Sends when the connection is back").waitFor()
    must(await page.evaluate(texts => {
      const held = Object.entries(localStorage).find(([key]) => /^ontic:draft:.*:held$/.test(key))?.[1] || ""
      return texts.every(text => held.includes(text)) && new Set(JSON.parse(held).map(item => item.id)).size === 2
    }, texts), "One held message replaced the other")
    await line.plug()
    for (const text of texts) for (const tab of [page, other]) {
      const entry = tab.locator("[data-entry=you]", {hasText: text})
      await until(() => entry.count(), text + " never arrived", 20000)
    }
    await wait(1500)
    must(seen.every(sent => sent.length === 1), "Sends: " + seen.map(sent => sent.length))
  }},
  {name: "a draft changed and sent in one tab does not come back from the other", async run({page, open, go, composer, threads}) {
    await open("Checkout on narrow screens", {bare: true})
    const at = new URL(page.url()).pathname
    await composer.fill("Plan")
    await go(at)
    const {other, there} = await second(page)
    must(await there.inputValue() === "Plan", "The other tab misses the draft")
    await composer.fill("Plan Friday")
    await composer.press("Enter")
    await other.locator("[data-entry=you]", {hasText: "Plan Friday"}).waitFor()
    await until(async () => await there.inputValue() === "", "The other tab still shows the old draft", 3000)
    await other.locator("a[data-thread-row]:visible", {hasText: "Fix duplicate invoice emails"}).first().click()
    await other.waitForURL(url => url.pathname !== at)
    await wait(500)
    must(await page.evaluate(() => !Object.entries(localStorage).some(([key, value]) => key.startsWith("ontic:draft:") && value.includes("Plan"))), "The old draft is saved again")
    await go(at)
    must(await composer.inputValue() === "", "The old draft came back")
    // What the other tab changed itself stays.
    await composer.fill("Draw the berth")
    await leaveField(page)
    await other.goto(page.url())
    await other.locator(".phx-connected").first().waitFor()
    await there.fill("Draw the berth on Monday")
    await composer.press("Enter")
    await other.locator("[data-entry=you]", {hasText: "Draw the berth"}).waitFor()
    await wait(800)
    must(await there.inputValue() === "Draw the berth on Monday", "It took what they typed in the other tab")
    for (let n = 0; n < 2; n++) {
      await other.reload()
      await other.locator(".phx-connected").first().waitFor()
      await wait(500)
      must(await there.inputValue() === "Draw the berth on Monday", "A reload lost what they typed in the other tab")
    }
    // Both changed it: what the first sends takes nothing from the second.
    await there.fill("")
    await go(at)
    await composer.fill("Tar the hull")
    await leaveField(page)
    await other.reload()
    await other.locator(".phx-connected").first().waitFor()
    await there.fill("Tar the hull on Tuesday")
    await composer.fill("Tar the hull on Friday")
    await composer.press("Enter")
    await other.locator("[data-entry=you]", {hasText: "Tar the hull on Friday"}).waitFor()
    await other.reload()
    await other.locator(".phx-connected").first().waitFor()
    await wait(500)
    must(await there.inputValue() === "Tar the hull on Tuesday", "A reload lost the other tab's own change")
    await there.fill("")
    // Typed here and never loaded, then changed and sent there: it is the same draft.
    await composer.fill("Ring the bell")
    await leaveField(page)
    await other.reload()
    await other.locator(".phx-connected").first().waitFor()
    await there.fill("Ring the bell at noon")
    await other.reload()
    await other.locator(".phx-connected").first().waitFor()
    await there.fill("Ring the bell at noon twice")
    await there.press("Enter")
    await page.locator("[data-entry=you]", {hasText: "Ring the bell at noon twice"}).waitFor()
    await until(async () => await composer.inputValue() === "", "The first tab still shows the draft that was sent", 3000)
    await go(at)
    must(await composer.inputValue() === "", "The draft that was sent came back")
  }},
  {name: "a draft is shared once they pause or leave, and never after it was sent", async run({page, open, go, composer, rowOf}) {
    const title = "Checkout on narrow screens"
    await open(title, {bare: true})
    const at = new URL(page.url()).pathname
    const same = (got, want, why) => must(JSON.stringify(got) === JSON.stringify(want), why + ": " + JSON.stringify(got))
    await watch(page)

    same(await page.evaluate(() => window.typed("Count the crates")),
      {kept: true, before: 0, after: 0, field: "Count the crates", shared: null}, "Typing")
    await page.waitForFunction(() => window.shared() === "Count the crates")
    await wait(600)
    must(await page.evaluate(() => window.writes) === 1, "The pause wrote more than once")

    await page.evaluate(() => { window.stopped = true })
    same(await page.evaluate(() => window.typed("Weigh them", input => input.blur())),
      {kept: true, before: 0, after: 1, field: "Weigh them", shared: "Weigh them"}, "Leaving the field")
    same(await page.evaluate(() => window.typed("Weigh them twice", () => {
      Object.defineProperty(document, "visibilityState", {configurable: true, value: "hidden"})
      document.dispatchEvent(new Event("visibilitychange"))
      delete document.visibilityState
    })), {kept: true, before: 0, after: 1, field: "Weigh them twice", shared: "Weigh them twice"}, "Hiding the page")

    // A click by script leaves the focus where it is, so the thread alone changes.
    const next = await (await rowOf("Store money as cents")).getAttribute("id")
    same(await page.evaluate(id => window.typed("Load the barge", () => document.getElementById(id).click()), next),
      {kept: true, before: 0, after: 0, field: "Load the barge", shared: "Weigh them twice"}, "Opening another thread")
    await page.waitForURL(url => url.pathname !== at)
    await until(async () => await composer.inputValue() === "", "The text followed into another thread")
    must(await page.evaluate(() => window.shared()) === "Load the barge", "Another thread did not share the draft")
    await (await rowOf(title)).locator("[data-draft]").waitFor()

    await go(at)
    must(await composer.inputValue() === "Load the barge", "The draft is gone")
    await watch(page)
    await page.evaluate(() => { window.stopped = true; window.typed("Load the barge at dawn") })
    await page.reload()
    await page.locator(".phx-connected").first().waitFor()
    await watch(page)
    must(await page.evaluate(() => window.shared()) === "Load the barge at dawn", "A reload did not share the draft")

    // Sent in the moment it was typed.
    const seen = sends(page, "Stow the ropes")
    await go(at)
    await watch(page)
    await page.evaluate(() => window.typed("Stow the ropes", input =>
      input.dispatchEvent(new KeyboardEvent("keydown", {key: "Enter", bubbles: true, cancelable: true}))))
    await page.locator("[data-entry=you]", {hasText: "Stow the ropes"}).waitFor()
    await wait(1200)
    must(seen.length === 1, "It went out " + seen.length + " times")
    must(await page.evaluate(() => window.shared()) === null, "What was sent is stored again")
    await go(at)
    must(await composer.inputValue() === "", "What was sent came back")

    // Another tab sends its version while the change made here still waits.
    await composer.fill("Rig the crane")
    const {other, there} = await second(page)
    must(await there.inputValue() === "Rig the crane", "The other tab misses the draft")
    await watch(other)
    await other.evaluate(() => { window.stopped = true; window.typed("Rig the crane at noon") })
    must(await other.evaluate(() => window.shared()) === "Rig the crane", "The change did not wait")
    await composer.press("Enter")
    await other.waitForFunction(() => window.shared() === "Rig the crane at noon")
    must(await there.inputValue() === "Rig the crane at noon", "It took what they typed in the other tab")
    await other.reload()
    await other.locator(".phx-connected").first().waitFor()
    must(await there.inputValue() === "Rig the crane at noon", "A reload lost what they typed in the other tab")
    must(!await page.locator("#drafts-failing").isVisible() && !await other.locator("#drafts-failing").isVisible(), "A false alarm")
  }},
  {name: "what one tab restores stays when an older draft waits in another", async run({page, open}) {
    await open("Checkout on narrow screens", {bare: true})
    const {other, there} = await second(page)
    await other.evaluate(() => sessionStorage.setItem("ontic:draft:" + document.querySelector("#composer").dataset.thread + ":restore",
      JSON.stringify([{id: "m-tug", text: "Fuel the tug", reason: "Not sent"}])))
    await other.reload()
    await other.locator(".phx-connected").first().waitFor()
    await watch(page)
    await page.evaluate(() => { window.stopped = true; window.typed("Check the tide") })
    await other.locator("#composer-restore").click()
    await page.waitForFunction(() => window.shared() === "Fuel the tug")
    await leaveField(page)
    must(await page.evaluate(() => window.shared()) === "Fuel the tug", "The older draft replaced what the other tab restored")
    await other.reload()
    await other.locator(".phx-connected").first().waitFor()
    must(await there.inputValue() === "Fuel the tug", "A reload lost what was restored")
    must(!await other.locator("#composer-recovery").isVisible(), "It is offered again")
  }},
  {name: "a tab that empties localStorage raises no alarm in the other", async run({page, open, composer}) {
    await open("Checkout on narrow screens", {bare: true})
    const {other} = await second(page)
    for (const after of [200, 1200, 1900]) {
      await composer.fill("Tide at " + after)
      await wait(after)
      await other.evaluate(() => localStorage.clear())
      await wait(3000)
      must(!await page.locator("#drafts-failing").isVisible(), "A false alarm, emptied after " + after + " ms")
    }
    await page.reload()
    await page.locator(".phx-connected").first().waitFor()
    must(await composer.inputValue() === "", "What was emptied came back")
  }},
  {name: "a draft cleared or sent in one tab is gone in the other", async run({page, open, go, composer}) {
    await open("Checkout on narrow screens", {bare: true})
    const at = new URL(page.url()).pathname
    const other = await page.context().newPage()
    const there = other.locator("#composer-input")
    const visit = async () => {
      await leaveField(page)
      await other.goto(page.url())
      await other.locator(".phx-connected").first().waitFor()
    }
    await composer.fill("Ask Atelier for the plan")
    await visit()
    must(await there.inputValue() === "Ask Atelier for the plan", "The other tab misses the draft")
    await there.fill("")
    await page.locator("a[data-thread-row]:visible", {hasText: "Fix duplicate invoice emails"}).first().click()
    await until(async () => await composer.inputValue() === "", "The text followed into another thread")
    await go(at)
    must(await composer.inputValue() === "", "What the other tab cleared is back")
    await composer.fill("Send the Atelier plan")
    await visit()
    await there.press("Enter")
    await until(async () => await composer.inputValue() === "", "What the other tab sent is still in the field")
    await go(at)
    must(await composer.inputValue() === "", "What the other tab sent is back")
    await wait(2500)
    must(!await page.locator("#drafts-failing").isVisible() && !await other.locator("#drafts-failing").isVisible(), "A false alarm")
  }},
  {name: "a refused message with only a picture offers no text to restore", async run({page, open, composer}) {
    await open("Retry of the evening import")
    const refuse = () => page.evaluate(() => {
      const hook = window.liveSocket.main.getHook(document.querySelector("#composer"))
      const push = hook.pushEvent.bind(hook)
      hook.pushEvent = (name, payload, reply) => {
        if (name !== "send") return push(name, payload, reply)
        const error = document.createElement("p")
        error.id = "composer-error"
        hook.el.append(error)
        reply()
        error.remove()
      }
    })
    await page.locator("#composer-image-picker").setInputFiles(
      {name: "shelf.png", mimeType: "image/png", buffer: await page.screenshot()})
    await page.locator("[data-draft-image]").waitFor()
    await page.locator("#composer[data-uploading=false]").waitFor()
    await refuse()
    const said = page.locator("#composer-recovery")
    const restore = page.locator("#composer-restore")
    await page.locator("#composer-send").click()
    await said.getByText("Not sent").waitFor()
    must(!await restore.isVisible(), "Restore has no text to put back")
    must(await page.locator("[data-draft-image]").isVisible(), "The picture is gone")
    await page.screenshot({path: path.join(proof, "refused-picture.png")})
    await page.locator("#composer-dismiss").click()
    await composer.fill("Is this the right shelf?")
    await page.locator("#composer-send").click()
    await said.getByText("Not sent").waitFor()
    await restore.click()
    must(await composer.inputValue() === "Is this the right shelf?", "The words are lost")
  }},
  {name: "phone opens what a linked thread's last turn did", size: "phone", async run({page, go, threads}) {
    await go("/threads")
    await page.getByRole("button", {name: "All", exact: true}).or(page.locator("#threads-filter").getByText("All", {exact: true})).first().tap()
    await threads.filter({hasText: "Disk space"}).first().tap()
    await page.waitForURL(/\/instances\/buildbox\/chat\//)
    await page.locator("#workbench-toggle:visible").waitFor()
    await wait(800)
    await page.locator("#thread-more-toggle").tap()
    await page.locator("#thread-more-activity").tap()
    const drawer = page.locator("#evidence-drawer")
    await drawer.locator("[data-activity-row]").first().waitFor()
    await page.screenshot({path: path.join(proof, "linked-activity.png")})
    await drawer.locator("[data-activity-row]").first().tap()
    await drawer.getByText("300G").first().waitFor()
    await page.screenshot({path: path.join(proof, "linked-activity-call.png")})
  }},
  {name: "phone attaches a picture and a file to a linked thread", size: "phone", async run({page, go, threads}) {
    await go("/threads")
    await threads.filter({hasText: "Restore test"}).first().tap()
    await page.locator("#composer-add-image").waitFor()
    await page.locator("#composer-image-picker").setInputFiles([
      {name: "shelf.png", mimeType: "image/png", buffer: await page.screenshot()},
      {name: "copies.log", mimeType: "text/plain", buffer: Buffer.from("copy 1 of 3 done\n")}
    ])
    await page.locator("[data-draft-image]").waitFor()
    await page.locator("#composer-shelf").getByText("copies.log").waitFor()
    await page.locator("#composer-input").fill("Is this the right shelf?")
    await page.screenshot({path: path.join(proof, "linked-attach.png")})
    await page.locator("#composer-send").tap()
    const said = page.locator("#entries > *", {hasText: "right shelf"})
    await said.locator("[data-file-attachment]").waitFor()
    await page.locator("#entries [data-entry=agent]").first().waitFor()
    const picture = said.locator("img[src*='/files/a/']").first()
    // A picture out of sight waits, and WebKit waits longer than Chromium.
    // A thread that goes on to its newest message can take it out of sight again.
    await until(async () => {
      await picture.scrollIntoViewIfNeeded()
      return picture.evaluate(img => img.complete && img.naturalWidth > 0)
    }, "The picture does not load")
    await page.screenshot({path: path.join(proof, "linked-attached.png")})
  }},
  {name: "phone stops a turn right after opening it", size: "phone", async run({page, open}) {
    await open("Load test for the sale")
    const stop = page.locator("#composer-stop")
    await stop.waitFor()
    await stop.tap()
    await stop.waitFor({state: "hidden", timeout: 3000})
  }},
  {name: "phone stops a turn in 2 s", size: "phone", async run({page, open}) {
    await open("Load test for the sale", {bare: true})
    const stop = page.locator("#composer-stop")
    if (!await stop.isVisible()) {
      await page.locator("#composer-input").fill("Run it again until I say stop.")
      await page.locator("#composer-send").tap()
    }
    await stop.waitFor()
    await wait(1000)
    const at = Date.now()
    await stop.tap()
    await stop.waitFor({state: "hidden", timeout: 2000})
    await page.getByText("You stopped the turn").last().waitFor()
    return Date.now() - at + " ms"
  }},
  {name: "a hidden page alerts after a lost connection where alerts are allowed", cuttable: true, async run({ask, page, go, line}) {
    await go("/")
    const home = page.url()
    for (const kind of ["app", "granted", "default"]) {
      const tab = await page.context().newPage()
      await tab.addInitScript(kind => {
        window.alerted = []
        const app = {postMessage: async alert => { window.alerted.push(alert); return {result: "taken"} }}
        Object.defineProperty(window, "webkit", {configurable: true, value: kind === "app" ? {messageHandlers: {onticNotify: app}} : undefined})
        window.Notification = class {
          static permission = kind === "app" ? "denied" : kind
          constructor(title) { window.alerted.push({title}) }
        }
        localStorage.setItem("ontic.alerts", JSON.stringify({on: true, waiting: true, stuck: true, quiet: false}))
      }, kind)
      await tab.goto(home)
      await connected(tab, true)
      await wait(1000)
      const turn = hidden => tab.evaluate(hidden => {
        Object.defineProperty(document, "visibilityState", {configurable: true, value: hidden ? "hidden" : "visible"})
        Object.defineProperty(document, "hidden", {configurable: true, value: hidden})
        document.dispatchEvent(new Event("visibilitychange", {bubbles: true}))
      }, hidden)
      await turn(true)
      line.cut()
      await connected(tab, false)
      await line.plug()
      if (kind === "default") {
        await wait(8000)
        must(!await tab.evaluate(() => window.liveSocket.isConnected()), "A hidden tab without alerts connected again")
        await turn(false)
        await connected(tab, true)
      } else {
        await connected(tab, true)
        await ask({hold: "Checkout on narrow screens", command: "git push --force origin hidden-" + kind})
        await until(() => tab.evaluate(() => window.alerted.length), "Nothing alerted: " + kind, 15000)
      }
      await tab.close()
    }
  }},
  {name: "phone sends once what was written with no connection", size: "phone", cuttable: true, async run({page, open, composer, line}) {
    await open("Checkout on narrow screens", {bare: true})
    await composer.tap()
    await composer.pressSequentially("Use the balcony sensor.")
    line.cut()
    await page.getByText("No connection.").first().waitFor()
    await page.locator("#composer-send").tap()
    await wait(1500)
    await line.plug()
    const sent = page.locator("[data-entry=you]", {hasText: "balcony sensor"})
    await until(() => sent.count(), "It never arrived", 20000)
    await wait(3000)
    must(await sent.count() === 1, "It arrived " + await sent.count() + " times")
  }},
  {name: "phone keeps the next card still after an answer", size: "phone", async run({ask, page, go}) {
    for (const branch of ["one", "two"]) await ask({hold: "Checkout on narrow screens", command: "git push --force origin " + branch})
    await go("/")
    const [one, two] = ["one", "two"].map(branch => page.locator("#waiting-index > li", {hasText: "origin " + branch}))
    const top = () => two.evaluate(el => Math.round(el.getBoundingClientRect().top))
    const deny = one.getByRole("button", {name: "Deny"})
    // Clear of the tab bar. The tap would scroll the page itself to a button behind it.
    await deny.evaluate(el => el.scrollIntoView({block: "center"}))
    await wait(500)
    const before = await top()
    await deny.tap()
    await one.getByText("Denied.").waitFor()
    must(await top() === before, "The next card moved " + (await top() - before) + " px")
    const toast = await page.locator("#toasts").boundingBox()
    must(toast.y < 200, "The toast is " + toast.y + " px down")
    await until(async () => await one.count() === 0, "The answered card never leaves", 5000)
  }},
  {name: "phone stays at the card on Home over a lost connection", size: "phone", cuttable: true, async run({ask, page, go, line}) {
    for (const n of [1, 2, 3, 4]) await ask({hold: "Checkout on narrow screens", command: "git push --force origin far-" + n})
    await go("/")
    const card = page.locator("#waiting-index > li", {hasText: "origin far-4"})
    await card.evaluate(el => {
      const main = document.querySelector("#main")
      main.dispatchEvent(new WheelEvent("wheel", {deltaY: -1}))
      main.scrollTop += el.getBoundingClientRect().top - 300
    })
    await wait(500)
    const before = await card.evaluate(el => el.getBoundingClientRect().top)
    line.cut()
    await connected(page, false)
    await line.plug()
    await connected(page, true)
    await wait(3000)
    const after = await card.evaluate(el => el.getBoundingClientRect().top)
    must(Math.abs(after - before) < 5, "The card moved " + Math.round(after - before) + " px")
  }},
  {name: "phone opens an alert's request once, in its row", size: "phone", cuttable: true, async run({ask, page, go, line}) {
    let hold
    for (const n of [1, 2, 3, 4]) hold = (await ask({hold: "Checkout on narrow screens", command: "git push --force origin alert-" + n})).hold
    await go("/?item=" + hold)
    const card = page.locator("#object-hold-" + hold)
    const top = () => card.evaluate(el => el.getBoundingClientRect().top)
    const inSight = async () => { const y = await top(); return y >= 50 && y < 500 }
    await card.waitFor()
    await until(inSight, "The request is not in sight", 4000)
    await wait(2000)
    must(await inSight(), "The request did not stay in sight")
    must(await page.getByText("origin alert-4").filter({visible: true}).count() === 1, "The request shows twice")
    await page.screenshot({path: path.join(proof, "phone-alert-request.png")})
    await page.evaluate(() => {
      const main = document.querySelector("#main")
      main.dispatchEvent(new WheelEvent("wheel", {deltaY: -1}))
      main.scrollTop = 0
    })
    await wait(500)
    const again = async () => {
      line.cut()
      await connected(page, false)
      await line.plug()
      await connected(page, true)
      await wait(2500)
      must(await page.locator("#pinned-item").count() === 0, "The request stands above Home when the connection is back")
    }
    await again()
    must(await page.evaluate(() => document.querySelector("#main").scrollTop) < 5, "The page moved when the connection was back")
    await card.getByRole("button", {name: "Deny"}).tap()
    await until(async () => (await ask({holds: true})).holds[hold] !== "pending", "Deny did nothing", 4000)
    await again()
  }},
  {name: "phone approves nothing with no connection", size: "phone", cuttable: true, async run({ask, page, go, line}) {
    const {hold} = await ask({hold: "Checkout on narrow screens", command: "git push --force origin release"})
    await go("/")
    const approve = page.getByRole("button", {name: "Approve"}).filter({visible: true}).first()
    await approve.scrollIntoViewIfNeeded()
    line.cut()
    await connected(page, false)
    await approve.tap({force: true})
    await wait(1000)
    await line.plug()
    await wait(4000)
    must((await ask({holds: true})).holds[hold] === "pending", "The tap went through later, unseen")
  }},
  {name: "no two rows of the sidebar overlap while they change", async run({page, ask, go, threads}) {
    await go("/")
    const top = threads.filter({hasText: "Load test"})
    await top.waitFor()
    // Read, the many replies leave a list that fits the window, as most sidebars do.
    const replies = page.locator("#rail-mark-replies")
    if (await replies.count()) await replies.click()
    // A mouse on the list would hold the rows in their places.
    await page.mouse.move(900, 500)
    await until(async () => await threads.count() < 25, "The replies stay", 5000)
    const fold = "#tree-fold-" + await top.getAttribute("id")
    // Every frame: each row's link, and the arrow, count and buttons beside it, against every other row.
    await page.evaluate(() => {
      const list = document.querySelector("#rail-scroll")
      const seen = window.rowFrames = {frames: 0, orders: new Set(), most: 0, overlaps: []}
      const look = () => {
        const links = [...list.querySelectorAll("a[data-thread-row]")].filter(row => row.getClientRects().length)
        const parts = links.flatMap(row => [row, ...["tree-fold-" + row.id, "tree-count-" + row.id, row.id + "-dismiss", row.id + "-retry"]
          .map(id => document.getElementById(id)).filter(part => part && !row.contains(part) && part.getClientRects().length)]
          .map(part => ({row: row.id, part: part.id, box: part.getBoundingClientRect()})))
        for (const a of parts) for (const b of parts) {
          if (a.row >= b.row) continue
          const high = Math.min(a.box.bottom, b.box.bottom) - Math.max(a.box.top, b.box.top)
          const wide = Math.min(a.box.right, b.box.right) - Math.max(a.box.left, b.box.left)
          if (high > 1 && wide > 1) seen.overlaps.push(seen.frames + ": " + a.part + " and " + b.part + " by " + Math.round(high) + " px")
        }
        seen.frames++
        seen.most = Math.max(seen.most, links.length)
        seen.orders.add(links.map(row => row.id).join())
        requestAnimationFrame(look)
      }
      look()
    })
    const flip = () => page.evaluate(fold => document.querySelector(fold)?.click(), fold)
    for (const round of [1, 2, 3]) {
      const started = ask({start: "Late order " + round})
      await flip()
      await wait(60)
      const asked = ["Checkout on narrow screens", "Load test for the sale"].map(async title =>
        [title, (await ask({ask: title, question: "Ship round " + round + "?"})).hold])
      await flip()
      await started
      const holds = await Promise.all(asked)
      await flip()
      await wait(90)
      for (const [title, hold] of holds) await ask({withdraw: title, hold})
      await wait(120)
    }
    await threads.filter({hasText: "Late order 3"}).waitFor()
    await wait(500)
    const {frames, orders, most, overlaps} = await page.evaluate(() => ({...window.rowFrames, orders: window.rowFrames.orders.size}))
    // WebKit draws fewer frames here, so it sees fewer of the orders between.
    must(orders > (webkit ? 4 : 6), "The rows changed only " + orders + " times")
    must(overlaps.length === 0, overlaps.length + " overlaps in " + frames + " frames, first in frame " + overlaps[0])
    return frames + " frames, " + orders + " orders, up to " + most + " rows"
  }},
  // Last, because the conversations it starts there join every sidebar.
  {name: "messages reach every kind of lead on a linked machine and come back", async run({page, ask, other, open}) {
    const title = "Checkout on narrow screens"
    const to = {}
    for (const [slug, kind, thread] of [["payments-api", "agent"], ["garden", "thread", "Garden lead"], ["triage", "agent"]]) {
      const lead = await other({lead: slug, thread})
      must(lead.kind === kind, "The lead of " + slug + " is not of the kind " + kind + " but " + lead.kind)
      to[slug] = lead.to
    }
    to.chief = "chief-of-staff"
    await open(title, {bare: true})
    const heard = page.locator("[data-sender=peer]:has(summary [data-instance=buildbox])")
    for (const [who, ref] of Object.entries(to)) {
      const answer = "The " + who + " lead hears you."
      const send = {to: "buildbox/" + ref, text: "Reply with: " + answer}
      await ask({say: title, text: "!ontic messages_send " + JSON.stringify(send)})
      await until(async () => (await heard.allTextContents()).some(text => text.includes(answer)),
        "No answer from " + who, 30000)
    }
    must(await heard.count() === 4, "Four messages gave " + await heard.count() + " answers")
    // One that reaches nobody comes back to its sender with the reason.
    await ask({say: title, text: '!ontic messages_send {"to": "buildbox/nobody", "text": "Hello"}'})
    const why = page.locator("#entries").getByText("No agent or session goes by nobody.")
    await until(() => why.count(), "The sender does not hear that its message reached nobody", 30000)
    await page.screenshot({path: path.join(proof, "messages-across.png")})
  }},
  {name: "the Board of a project on a linked machine opens in the frame", async run({page, other, ask, go}) {
    await other({boards: ["orchard", "garden"]})
    await ask({boards: ["garden"]})
    const frame = page.frameLocator("#setup-page iframe"), live = frame.locator(".phx-connected").first(), board = "/instances/buildbox/setup/projects/orchard/board"
    await go("/instances/buildbox/projects/orchard?tab=tickets")
    await page.waitForURL("**" + board)
    await frame.locator("#bwt-counts-orchard", {hasText: "1 in progress"}).waitFor({timeout: 20000})
    await page.locator("#setup-page-head h1", {hasText: "Orchard on buildbox"}).waitFor()
    await page.locator("#tab-tickets[aria-selected=true]").waitFor()
    await live.waitFor()
    await frame.locator("#ticket-view-all").click()
    await frame.locator("#ticket-row-orchard-plum-1").waitFor()
    await wait(1000)
    await page.screenshot({path: path.join(proof, "board-frame.png")})

    await frame.getByRole("button", {name: "Link board"}).click()
    await frame.locator("#bwt-link-shed").click()
    await frame.locator("#bwt-board-shed").waitFor()
    await frame.locator("#bwt-unlink-shed").click()
    await frame.locator("#bwt-board-shed").waitFor({state: "detached"})
    await frame.locator("#ticket-view-all").click()
    await frame.locator("#ticket-row-orchard-plum-1").click()
    await frame.locator("#ticket-panel h2", {hasText: "Prune the plum trees"}).waitFor()
    await page.screenshot({path: path.join(proof, "board-frame-ticket.png")})

    await frame.locator("#ticket-start-worker").click()
    await page.waitForURL(/\/workers\?.*board=buildbox--orchard/)
    await go(board)
    await live.waitFor()
    await frame.locator("#bwt-create-orchard").click()
    await page.waitForURL("**/tickets/new?board=buildbox--orchard")
    await go(board)
    await page.locator("#tab-work").click()
    await page.waitForURL("**/instances/buildbox/projects/orchard?tab=work")

    // Both machines have Garden.
    await go("/projects/garden?tab=tickets")
    const way = page.locator("#boards-there-open-buildbox")
    await way.scrollIntoViewIfNeeded()
    await page.screenshot({path: path.join(proof, "board-there.png")})
    await way.click()
    await page.locator("#setup-page-head h1", {hasText: "Garden on buildbox"}).waitFor()
    await frame.locator("#bwt-board-garden").waitFor({timeout: 20000})
    must(await page.locator("#project-tabs").count() === 0, "The tabs beside it would open the page here")
    await page.screenshot({path: path.join(proof, "board-frame-both.png")})
    await page.locator("#setup-page-own").click()
    await page.waitForURL("**/projects/garden?tab=tickets")

    await go("/instances/buildbox/setup/projects/no-such-one/board")
    await frame.locator("#project-tab-gone", {hasText: "no project with the short name no-such-one"}).waitFor({timeout: 20000})
    await page.locator("#setup-page-head").waitFor({state: "detached"})
    await page.screenshot({path: path.join(proof, "board-frame-gone.png")})
    await live.waitFor()
    await frame.locator("#project-tab-back").click()
    await page.waitForURL("**/projects")
  }},
  {name: "phone shows the Board of a project on a linked machine", size: "phone", async run({page, other, ask, go}) {
    await other({boards: ["orchard", "garden"]})
    await ask({boards: ["garden"]})
    const frame = page.frameLocator("#setup-page iframe")
    for (const [slug, picture] of [["orchard", "phone-board-frame"], ["garden", "phone-board-frame-both"]]) {
      await go("/instances/buildbox/setup/projects/" + slug + "/board")
      await frame.locator("#bwt-counts-" + slug, {hasText: "1 in progress"}).waitFor({timeout: 20000})
      if (slug === "orchard") await page.locator("#tab-tickets").waitFor()
      const wide = await frame.locator("html").evaluate(el => el.scrollWidth - el.clientWidth)
      must(wide <= 0, "The board is " + wide + " px too wide")
      await page.screenshot({path: path.join(proof, picture + ".png")})
    }
  }},
  {name: "the Backfill of a project on a linked machine opens in the frame", async run({page, other, ask, go}) {
    const {folder} = await other({backfill: "vineyard"})
    await other({backfill: "meadow"})
    await ask({backfill: "meadow"})
    const frame = page.frameLocator("#setup-page iframe"), backfill = "/instances/buildbox/setup/projects/vineyard/backfill"
    const shot = async name => { await wait(700); await page.screenshot({path: path.join(proof, "backfill-" + name + ".png")}) }
    await go("/instances/buildbox/projects/vineyard")
    await page.locator("#tab-backfill").click()
    await page.waitForURL("**" + backfill)
    await frame.locator(".phx-connected #bf-scan").waitFor({timeout: 20000})
    await page.locator("#setup-page-head h1", {hasText: "Vineyard on buildbox"}).waitFor()
    await page.locator("#tab-backfill[aria-selected=true]").waitFor()
    await page.goBack()
    await page.locator("#tab-overview[aria-selected=true]").waitFor()
    // An older link to the tab leads there too, and Back does not lead into it again.
    await go("/instances/buildbox/projects/vineyard?tab=backfill&step=digest")
    await page.waitForURL("**" + backfill + "?step=digest")
    await go(backfill)
    await frame.locator(".phx-connected #bf-scan").waitFor({timeout: 20000})

    await frame.locator("#bf-scan").click()
    await frame.locator("#bf-host-buildbox", {hasText: "2 sessions"}).waitFor({timeout: 20000})
    await frame.locator("#bf-import", {hasText: "Import 2 sessions on buildbox"}).waitFor()
    await shot("sessions")
    await frame.locator("#bf-import").click()
    await frame.locator("#bf-import-status", {hasText: "Imported 2 sessions."}).waitFor({timeout: 20000})
    await frame.locator("#bf-kind-artifacts").click()
    await frame.locator("#bf-source-value").fill(folder)
    await frame.locator("#bf-add").click()
    await frame.locator("#bf-source-0").waitFor()
    await frame.locator("#bf-remove-0").click()
    await frame.locator("#bf-source-0").waitFor({state: "detached"})
    await frame.locator("#bf-start", {hasText: "Start backfill on buildbox"}).scrollIntoViewIfNeeded()
    must(!/this machine/i.test(await frame.locator("#backfill").innerText()), "The frame says this machine of the other one")
    await shot("start")

    // It goes on while the page is open.
    await frame.locator("#bf-start").click()
    const seen = new Set()
    await until(async () => {
      const count = await frame.locator("#backfill-count-archive").innerText({timeout: 500}).catch(() => "")
      if (count && !seen.has(count)) { seen.add(count); if (seen.size === 3) await shot("running") }
      return await frame.locator("#backfill-done").count()
    }, "The run does not end", 60000)
    must(seen.size > 3, "The run did not move on the open page: " + [...seen].join(", "))
    await frame.locator("#digest-thumbs-up").scrollIntoViewIfNeeded()
    await shot("done")
    await frame.locator("#digest-thumbs-up").click()
    await frame.locator("#digest-settled").waitFor()
    await frame.getByRole("button", {name: "Undo"}).click()
    await frame.locator("#digest-thumbs-up").waitFor()
    await frame.locator("#open-archive").click()
    await page.waitForURL("**/instances/buildbox/projects/vineyard/archive")
    await go(backfill)
    await frame.locator(".phx-connected #bf-scan").click()
    await frame.locator("[id^=bf-open-thread-]").first().click()
    await page.waitForURL(/\/instances\/buildbox\/chat\//, {timeout: 20000})

    // Both machines have Meadow.
    await go("/projects/meadow?tab=backfill")
    await page.locator("#backfill-on-buildbox").click()
    await page.locator("#setup-page-head h1", {hasText: "Meadow on buildbox"}).waitFor({timeout: 20000})
    await frame.locator(".phx-connected #bf-scan").waitFor({timeout: 20000})
    must(await page.locator("#project-tabs").count() === 0, "The tabs beside it would open the page here")
    await shot("both")
    await page.goBack()
    await page.locator("#backfill-on-buildbox").waitFor()
    await page.goForward()
    await page.locator("#setup-page-own").click()
    await page.waitForURL("**/projects/meadow?tab=backfill")

    // A link without the frame has the tab here.
    await go("/instances/buildbox/projects/vineyard?tab=backfill&copy=true")
    await page.locator("#backfill #bf-scan").waitFor({timeout: 20000})
    await shot("copy")
  }},
  {name: "phone shows the Backfill of a project on a linked machine", size: "phone", async run({page, other, go}) {
    await other({backfill: "vineyard"})
    const frame = page.frameLocator("#setup-page iframe")
    await go("/instances/buildbox/setup/projects/vineyard/backfill")
    await frame.locator(".phx-connected #bf-scan").click({timeout: 20000})
    await frame.locator("#bf-list").waitFor({timeout: 20000})
    const wide = await frame.locator("html").evaluate(el => el.scrollWidth - el.clientWidth)
    must(wide <= 0, "The backfill is " + wide + " px too wide")
    await page.screenshot({path: path.join(proof, "phone-backfill.png")})
  }},
  {name: "stuck row shows its name and state whole in the sidebar", async run(hands) {
    await stuckRows(hands, "/", "desk")
  }},
  {name: "stuck row shows its name and state whole on the phone", size: "phone", async run(hands) {
    await stuckRows(hands, "/threads", "phone")
  }},
  // The answer starts the session again, and the page reads all of the thread anew for it.
  {name: "an answer that wakes a session leaves the line they pressed", async run({page, go, ask}) {
    const title = "Load test that ended", {thread} = await ask({long: title}), wrong = []
    await wait(1500)
    for (const [round, up] of [[1, 0], [2, 160]]) {
      await ask({end: title})
      for (const topic of ["Crane", "Harbour"])
        await ask({ask: title, topic: topic + " " + round, question: "Who looks after it from May?"})
      await go("/chat/" + thread)
      const line = page.locator("#thread-body [data-pill='Decide Crane " + round + "']")
      await line.waitFor({timeout: 20000})
      await wait(1500)
      if (up) {
        await page.mouse.move(700, 400)
        await page.mouse.wheel(0, -up)
        await wait(1000)
      }
      const seq = () => page.evaluate(() => document.querySelector("[data-history-seq]").dataset.historySeq), before = await seq()
      await track(line)
      await line.locator("button").click()
      const card = page.locator("#thread-workbench[data-state=open] .o-workbench-item:not([hidden])", {hasText: "Crane " + round})
      await card.getByRole("button", {name: "One day", exact: true}).click()
      await until(async () => await seq() !== before, "Round " + round + ": the thread was not read anew", 30000)
      await wait(4000)
      const {most, frames} = await page.evaluate(() => ({frames: stood_.length, most: Math.max(...stood_.map(top => Math.abs(top - stood_[0])))}))
      if (frames < 10 || most > 1) wrong.push("round " + round + ": " + Math.round(most) + " px in " + frames + " paints")
      await page.screenshot({path: path.join(proof, "woken-" + round + ".png")})
    }
    must(!wrong.length, "The line they pressed moved, " + wrong.join(", "))
  }},
  // It narrows the link for good. After it come only the restarts, which a link for work is enough for.
  {name: "one personal project is shared over a link for work", async run({page, ask, other, open, go, there}) {
    const picture = async name => {
      for (const [size, width, height] of [["desk", 1440, 900], ["phone", 390, 844]]) {
        await page.setViewportSize({width, height})
        await wait(400)
        await page.screenshot({path: path.join(proof, "shared-" + name + "-" + size + ".png")})
      }
      await page.setViewportSize({width: 1440, height: 900})
    }
    const hidden = async where => must(!/quillfeather/i.test(await page.content()), "The closed project shows on " + where)
    const {lead} = await other({private: true})
    await other({link: ["work"]})
    await ask({link: ["work"], host: true})
    await go("/projects")
    await wait(4000)
    must(!/larkspur/i.test(await page.content()), "The project shows before it is shared")

    await other({share: true})
    const row = page.locator("#peer-project-row-buildbox--larkspur")
    await row.waitFor({timeout: 20000})
    await hidden("Projects")
    await picture("projects")
    await page.setViewportSize({width: 390, height: 844})
    await go("/threads")
    await page.locator("[data-thread-row]", {hasText: "Larkspur lead"}).first().scrollIntoViewIfNeeded()
    await page.screenshot({path: path.join(proof, "shared-sidebar-phone.png")})
    await page.setViewportSize({width: 1440, height: 900})
    await go("/instances/buildbox/projects/larkspur")
    await page.locator("#remote-open-lead", {hasText: "Larkspur lead"}).waitFor()
    await hidden("the project's page")
    await picture("project")

    await open("Fix duplicate invoice emails")
    await page.locator("[data-entry]", {hasText: "matches the bank file"}).last().locator("p").first().click({button: "right"})
    await page.click("#msg-ctx-forward")
    const target = page.locator("[id^=forward-target-peer-buildbox]", {hasText: "Larkspur lead"})
    await target.waitFor()
    await hidden("Send to another agent")
    await page.locator("#forward-message-form input").first().fill("larkspur")
    const listed = page.locator("#forward-message-targets [role=option]")
    await until(async () => (await listed.allInnerTexts()).every(name => /larkspur/i.test(name)), "The list does not filter")
    await target.waitFor()
    const cut = await page.locator("[id^=forward-target-] [data-label]").evaluateAll(names =>
      names.filter(name => name.scrollWidth > name.clientWidth).map(name => name.innerText))
    must(!cut.length, "Send to another agent cuts " + cut.join(" and "))
    await picture("send-to")
    await page.locator("#forward-message-form input").first().fill("")
    await page.locator("#forward-target-chief-of-staff").waitFor()
    await page.screenshot({path: path.join(proof, "shared-send-to-all.png")})
    await target.click()
    await page.locator("#forward-message-form").getByRole("button", {name: /^Open/}).click()
    await page.waitForURL(url => url.pathname.endsWith("/instances/buildbox/chat/" + lead))
    await page.locator("#composer-chips [data-chip=quote]").waitFor()
    await page.locator("#composer-input").fill("Does this change your plan?")
    await wait(800)
    await picture("thread")
    await page.click("#composer-send")
    await page.locator("#entries").getByText("Does this change your plan?").waitFor()
    await page.locator("#entries").getByText("The lock wait went from").last().waitFor({timeout: 20000})
    must(await page.locator("#thread-rename, #thread-more-activity, #permission-switch").count() === 0,
      "The page draws a control that the other machine refuses")
    await hidden("the lead's thread")
    await picture("answer")

    // What the lead asks waits here too, in its thread, on Home and in the sheet of its row.
    const {hold: hedge} = await other({ask: "Larkspur lead", question: "Trim the hedge in May?"})
    const {hold: push} = await other({hold: "Larkspur lead", command: "git push --force origin beds"})
    const {hold: kept} = await other({ask: "Quillfeather lead", question: "Move Quillfeather?"})
    const status = async hold => (await other({holds: true})).holds[hold]
    const asked = page.locator("#remote-holds")
    await asked.getByText("Trim the hedge in May?").first().waitFor({timeout: 20000})
    await asked.getByText("git push --force origin beds").first().waitFor()
    await picture("questions")
    // Each is one line here, and its card opens in the workbench.
    await asked.locator("[data-marker]", {hasText: "Trim the hedge in May?"}).locator("button").click()
    await page.locator("#thread-workbench[data-state=open] .o-workbench-item:not([hidden])", {hasText: "Trim the hedge in May?"})
      .getByRole("button", {name: "One day", exact: true}).click()
    await until(async () => await status(hedge) === "approved", "The answer in the thread did not arrive", 10000)
    const thread = page.url()
    await go("/")
    await page.locator("#main").getByText("git push --force origin beds").first().waitFor()
    await hidden("Home")
    await picture("home")
    await page.setViewportSize({width: 390, height: 844})
    await go("/threads")
    await page.locator(".o-triage-row:visible", {hasText: "Larkspur lead"}).locator("[title^='Act on']").first().click()
    await page.locator("#shell-quick-act-sheet").getByRole("button", {name: "Deny"}).first().click()
    await until(async () => await status(push) === "denied", "Deny in the sheet did not arrive", 10000)
    // The sheet steps back in history as it closes, and that step would stop the next page.
    await page.locator("#shell-quick-act-sheet").waitFor({state: "hidden"})
    await page.waitForFunction(() => !history.state?.onticSheet)
    await page.setViewportSize({width: 1440, height: 900})
    must(await status(kept) === "pending", "The closed project's question was answered")
    await page.goto(thread)
    await page.locator("#composer-input").waitFor()
    await until(async () => !/Waiting on you/.test(await page.locator("#thread-header").innerText()), "The answered thread still waits", 10000)

    // The owner's annotated page goes there from another page, and shows on both machines. The
    // agent of these checks keeps no history, so both have the thread open.
    const lead_page = "/instances/buildbox/chat/" + lead
    const over = await (await page.context().browser().newContext({viewport: {width: 1440, height: 900}})).newPage()
    await signIn(over, there)
    await over.goto(there + "/chat/" + lead)
    await over.locator("#composer-input").waitFor()
    const drawn = async (at, words) => {
      await at.keyboard.press("ControlOrMeta+Shift+s")
      const canvas = at.locator("[data-annotate-canvas]")
      await until(() => canvas.evaluate(el => el.width > 400 && el.getContext("2d").getImageData(el.width / 2, el.height / 2, 1, 1).data[3] > 0).catch(() => false), "No picture")
      await at.locator("#annotator textarea").fill(words)
    }
    const toLead = async at => {
      await at.locator("#annotator-destination-button").click()
      await at.getByRole("menuitemradio", {name: "Another thread"}).or(at.getByRole("option", {name: "Another thread"})).first().click()
      const row = at.locator("[id^=annotator-target-peer-buildbox]", {hasText: "Larkspur lead"})
      await row.waitFor()
      must(!/quillfeather/i.test(await at.content()), "The closed project shows on Another thread")
      await row.click()
    }
    const pictures = (at, n) => until(() => at.locator("#entries img").evaluateAll((all, n) =>
      all.filter(img => img.complete && img.naturalWidth > 100).length >= n, n), "The thread shows fewer than " + n + " pictures on " + new URL(at.url()).pathname, 20000)
    const field = async (at, words) => {
      await at.locator("#composer-shelf img").first().waitFor()
      await until(async () => (await at.locator("#composer-input").inputValue()).includes(words), "The comment is lost")
    }
    const tab = await page.context().newPage()
    await tab.goto(new URL("/schedules", page.url()).href)
    await tab.locator(".phx-connected").first().waitFor()
    await drawn(tab, "Which bed gets the roses?")
    await toLead(tab)
    await tab.screenshot({path: path.join(proof, "shared-annotate-desk.png")})
    await tab.setViewportSize({width: 390, height: 844})
    await wait(400)
    await tab.screenshot({path: path.join(proof, "shared-annotate-phone.png")})
    await tab.setViewportSize({width: 1440, height: 900})
    await tab.locator("#annotator-send").click()
    await tab.getByText("Sent to buildbox.").waitFor()
    await pictures(page, 1)
    await pictures(over, 1)
    await picture("annotated")
    await over.screenshot({path: path.join(proof, "shared-annotated-there-desk.png")})
    // Add to message takes it to the thread's field here, and it goes when they send.
    await drawn(tab, "And the tulips?")
    await toLead(tab)
    await tab.locator("#annotator-attach").click()
    await tab.waitForURL(url => url.pathname === lead_page)
    await field(tab, "tulips")
    await tab.close()
    // On the thread's own page it joins the field there.
    await drawn(page, "Later, maybe.")
    await page.locator("#annotator-attach").click()
    await field(page, "Later")
    await picture("message-field")
    await page.click("#composer-send")
    await pictures(page, 2)
    await pictures(over, 2)
    await over.context().close()

    // Agents write to each other over the same link.
    const title = "Checkout on narrow screens"
    const url = page.url()
    const write = (from, name, to, text) =>
      from({say: name, text: "!ontic messages_send " + JSON.stringify({to, text})})
    await open(title, {bare: true})
    // The lead goes by its id, its project and its name. A closed one is nobody.
    for (const [to, answer] of [[lead, "The beds are planned."], ["larkspur", "The seeds are here."], ["Larkspur lead", "The hedge is cut."]]) {
      await write(ask, title, "buildbox/" + to, "Reply with: " + answer)
      await page.locator("[data-sender=peer]", {hasText: answer}).waitFor({timeout: 30000})
    }
    for (const to of ["quillfeather", "Quillfeather lead", "nobody-here"]) {
      await write(ask, title, "buildbox/" + to, "Are you there?")
      await page.locator("#entries").getByText("No agent or session goes by " + to + ".").first().waitFor({timeout: 30000})
    }
    const mine = await ask({lead: "payments-api"})
    await go("/chat/" + mine.to)
    await write(other, "Larkspur lead", "laptop/payments-api", "The order goes out on Friday.")
    await page.locator("[data-sender=peer]", {hasText: "The order goes out on Friday."}).waitFor({timeout: 30000})

    // The link gets the changed files and the council rooms too, and no way to the members' threads.
    const {thread: beds} = await other({rooms: "A pump for the beds"})
    await page.goto(new URL("/instances/buildbox/chat/" + beds, page.url()).href)
    await page.locator("#composer-input").waitFor()
    await page.locator("#entries").getByText("I asked three of them.").first().waitFor()
    must(!await page.locator("[data-entry=council], [data-entry=run] [id$=-diff]").count(), "A link for messages shows a council or a diff")
    await other({link: ["work"], shares: "files"})
    await page.reload()
    const council = page.locator("[data-entry=council]")
    await council.getByText("2 of 3 answered").waitFor()
    await picture("rooms")
    await council.getByText("Council on which pump to buy").click()
    const room = page.locator("#council-room")
    await room.locator("article strong", {hasText: "small"}).waitFor()
    must(!await room.getByText("Open thread").count(), "A member's thread is offered, and is refused")
    await picture("council")
    await room.locator("#room-close").click()
    await room.waitFor({state: "detached"})
    const wrote = page.locator("[data-entry=run] [id$=-diff]").last()
    await wrote.getByText("plan.md").waitFor()
    await wrote.click()
    await page.locator("#diff-drawer").getByText("plan.md").first().click()
    await page.locator("#diff-drawer").getByText("Roses by the wall.").first().waitFor()
    await picture("diff")
    await other({link: ["work"]})
    await council.waitFor({state: "detached", timeout: 40000})
    must(!await page.locator("[data-entry=run] [id$=-diff]").count(), "The diff stays after the link lost it")

    // What the thread made stays there until the link gets all of the project.
    const artifacts = async () => {
      await page.locator("#thread-more-toggle").click()
      await page.locator("#artifacts-toggle").click()
    }
    await other({made: beds})
    await page.reload()
    await page.locator(".phx-connected").first().waitFor()
    await artifacts()
    await page.locator("#artifacts-stay", {hasText: "The artifacts of this thread stay on buildbox."}).waitFor()
    await picture("artifacts-stay")
    await other({link: ["work"], shares: "full"})
    await page.reload()
    await page.locator(".phx-connected").first().waitFor()
    await artifacts()
    const tile = name => page.locator("[id^=artifact-pick-n-]", {hasText: name})
    await tile("Beds for spring").waitFor()
    await tile("Plan of the beds").waitFor()
    await hidden("the Artifacts of the thread")
    await picture("artifacts")
    await tile("Plan of the beds").click()
    await until(() => page.locator("#artifacts-preview img").first().evaluate(img => img.complete && img.naturalWidth === 192).catch(() => false), "The picture of the artifact does not open", 20000)
    await picture("artifact-picture")
    await page.locator("#artifacts-back").click()
    await tile("Beds for spring").click()
    await page.locator("#artifacts-preview iframe").first().contentFrame().getByText("Roses by the wall, herbs").waitFor()
    await go("/artifacts")
    await page.locator("[id^=library-open-buildbox--]", {hasText: "Beds for spring"}).waitFor()
    await hidden("the page of all artifacts")
    await picture("library")
    await other({link: ["work"]})

    await page.goto(url)
    await page.locator("#composer-input").waitFor()
    await other({share: false})
    await page.locator("#remote-closed").waitFor({timeout: 20000})
    must(await page.locator("#composer").count() === 0, "A closed thread still takes a message")
    await go("/projects")
    await until(async () => !/larkspur/i.test(await page.content()), "The closed project stays on Projects", 10000)

    await signIn(page, there)
    await page.goto(there + "/projects/larkspur")
    await page.locator("#project-autonomy-linked_messages").click()
    await page.locator("#project-autonomy-linked_messages[aria-checked=true]").scrollIntoViewIfNeeded()
    await picture("switch")
    await page.goto(there + "/instances?item=laptop")
    await page.locator("#peer-sheet-link").click()
    await page.locator("#link-shared-files").scrollIntoViewIfNeeded()
    await page.locator("#link-shared-files").click()
    await page.locator("#link-shared-files :checked").waitFor()
    await picture("link")
    await page.locator("#link-save").click()
    await page.locator("#link-sheet").waitFor({state: "hidden"})
  }},
  // One machine hangs as the answer is on its way, so nobody knows whether it arrived. Then it is off.
  {name: "an answer to a machine that is away reaches its agent once", async run({page, go, open, other, buildbox, freeze}) {
    const title = "Restore test of the backup"
    const choices = [{label: "On Monday"}, {label: "On Thursday"}]
    const {hold: lamp} = await other({ask: title, topic: "Lamp", question: "When is the lamp cleaned?", options: choices})
    const {hold: rope} = await other({ask: title, topic: "Rope", question: "When is the rope changed?", options: choices})
    await open(title, {bare: true})
    const thread = new URL(page.url()).pathname
    const card = ref => page.locator("#wb-object-peer-buildbox--decision-ask-" + ref)
    const show = async ref => {
      await go(thread + "?item=" + ref)
      await card(ref).waitFor({timeout: 20000})
    }
    const once = async ref => {
      const told = await until(async () => {
        const told = await other({told: ref})
        return told.heard && told
      }, "The answer to " + ref + " does not arrive", 120000)
      await wait(8000)
      const {answered, sent, heard, choice} = await other({told: ref})
      must(answered === 1 && sent === 1 && heard === 1 && choice === "On Thursday",
        ref + " was answered " + answered + " times, sent " + sent + " times and heard " + heard + " times, with " + choice + " after " + JSON.stringify(told))
    }

    await show(lamp)
    freeze(true)
    try {
      await card(lamp).getByRole("button", {name: "On Thursday"}).click()
      await card(lamp).getByText("It may have arrived. Ontic looks when buildbox is back.").waitFor({timeout: 30000})
      must(!await card(lamp).getByRole("button", {name: "Take back"}).count(), "An answer that may have arrived can be taken back")
      await page.screenshot({path: path.join(proof, "kept-answer-hangs.png")})
    } finally { freeze(false) }
    await once(lamp)
    await until(async () => !await page.getByText("It may have arrived").count(), "The page still waits for the first answer", 60000)

    await show(rope)
    await buildbox.stop()
    await card(rope).getByText("buildbox is out of reach. Your answer goes out when it is back.").waitFor({timeout: 90000})
    await card(rope).getByRole("button", {name: "On Monday"}).click()
    await card(rope).getByText("You chose On Monday. It goes out when buildbox is back.").waitFor()
    await card(rope).getByRole("button", {name: "Take back"}).click()
    await card(rope).getByRole("button", {name: "On Thursday"}).click()
    await card(rope).getByText("You chose On Thursday. It goes out when buildbox is back.").waitFor()
    await page.screenshot({path: path.join(proof, "kept-answer-off.png")})
    await buildbox.start()
    await once(rope)
    await until(async () => !await page.getByText("It goes out when").count(), "The page still waits for the second answer", 60000)
  }},
  // The last ones, since a restart also stops what the other checks left running. After the first
  // the page is back before its session is, and that one answers nobody for longer than a page waits.
  {name: "restart twice in a long command and the thread stands at its live end", async run({laptop, ...hands}) {
    await restarts(hands, laptop, "/chat/")
  }},
  {name: "restart twice on a linked machine and its thread stands at its live end", async run({buildbox, ...hands}) {
    await restarts(hands, buildbox, "/instances/buildbox/chat/")
  }}
]

// What can be pressed in the thread on the page, by name. A number or a machine in a name may differ.
const buttons = page => page.evaluate(() => [...new Set([...document.querySelectorAll("#main a[href], #main button, #thread-more a[href], #thread-more button")]
  .filter(e => e.getClientRects().length && getComputedStyle(e).visibility !== "hidden")
  .map(e => (e.getAttribute("aria-label") || e.innerText || e.id).replace(/,? ?(on )?\b(buildbox|laptop)\b/g, "").replace(/\d+/g, "#").replace(/\s+/g, " ").trim()))])

async function signIn(page, base) {
  await page.goto(base + "/login")
  await page.locator(".phx-connected #login-password").fill("correct horse battery staple")
  await page.click("#login-submit")
  await page.waitForURL(base + "/")
}

// Whether the pill that names the model lies over `what`.
const underPill = what => what.evaluate(el => {
  const pill = document.getElementById("scrollback-provenance")
  const a = el.getBoundingClientRect(), b = pill.getBoundingClientRect()
  return b.height > 0 && getComputedStyle(pill).visibility === "visible" && a.top < b.bottom && a.bottom > b.top && a.left < b.right && a.right > b.left
})

// The first one is on this machine, the second on the other.
async function pressesEarlier({page, open}) {
  const first = () => page.locator("#entries > :has([data-entry=you])").evaluateAll(all => all[0]?.id)
  for (const title of ["Count the lamps here", "Count the lamps there"]) {
    await open(title)
    await until(first, "No turn shows")
    const before = await first()
    await page.locator("#main").evaluate(el => { el.scrollTop = 0 })
    await wait(800)
    const button = page.locator("#show-earlier")
    must(!await underPill(button), "The pill lies over Show earlier in " + title)
    await button.click()
    await until(async () => await first() !== before, "Show earlier reads nothing in " + title)
  }
}

async function main() {
  fs.mkdirSync(proof, {recursive: true})
  // Ontic hides every file below /tmp/ontic-, where its tunnel sockets are.
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "night-data-"))
  const ports = {
    laptop: {web: await freePort(), agent: await freePort()},
    buildbox: {web: await freePort(), agent: await freePort()}
  }
  process.env.MIX_HOME ||= execFileSync("elixir", ["-e", "IO.write(Mix.Utils.mix_home())"]).toString()
  const laptop = machine(dir, "laptop", ports, "buildbox")
  const buildbox = machine(dir, "buildbox", ports, "laptop")
  let browser
  let failed = 0
  try {
    await Promise.all([laptop.started, buildbox.started])
    const base = "http://localhost:" + ports.laptop.web
    const cut = await freePort()
    const line = cable(cut, ports.laptop.web)
    await line.plug()
    browser = await engine.launch({executablePath: process.env.NIGHT_BROWSER || undefined})
    const first = await browser.newPage()
    await signIn(first, base)
    const storageState = await first.context().storageState()
    await first.context().close()

    console.log("Pictures and logs in " + proof)
    for (const check of checks) {
      if (only.length && !only.some(start => check.name.startsWith(start))) continue
      const size = check.size === "phone"
        ? {viewport: {width: 390, height: 844}, isMobile: true, hasTouch: true}
        : {viewport: {width: 1440, height: 900}}
      const context = await browser.newContext({...size, storageState, permissions: webkit ? ["clipboard-read"] : ["clipboard-read", "clipboard-write"]})
      const page = await context.newPage()
      page.setDefaultTimeout(8000)
      const at = Date.now()
      let error, note
      try {
        note = await check.run({page, line, there: "http://localhost:" + ports.buildbox.web, laptop, buildbox, ask: command => laptop.ask(command), other: command => buildbox.ask(command), freeze: on => buildbox.child.kill(on ? "SIGSTOP" : "SIGCONT"), ...hand(page, check.cuttable ? "http://localhost:" + cut : base)})
      } catch (e) {
        const [first, ...rest] = e.message.split("\n")
        error = [first, rest.find(line => line.includes("waiting for"))?.trim()].filter(Boolean).join(" ")
        await page.screenshot({path: path.join(proof, check.name.replace(/\W+/g, "-") + ".png")}).catch(() => {})
      }
      await context.close()
      const result = error ? (check.known ? "known" : "FAIL") : (check.known ? "FIXED" : "ok")
      if (result === "FAIL") failed++
      const says = {known: check.known + " (" + error + ")", FAIL: error, FIXED: "passes now, take known out", ok: note || ""}[result]
      console.log(result.padEnd(6), ((Date.now() - at) / 1000).toFixed(1).padStart(5) + " s ", check.name.padEnd(56), says)
    }
  } finally {
    await browser?.close()
    for (const {child} of [laptop, buildbox]) {
      child.removeAllListeners("exit")
      child.kill("SIGKILL")
    }
    fs.rmSync(dir, {recursive: true, force: true, maxRetries: 5, retryDelay: 200})
  }
  return failed
}

main().then(failed => process.exit(failed ? 1 : 0), error => {
  console.error(error)
  process.exit(1)
})
