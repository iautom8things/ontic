// The frames of opened widgets (assets/js/kept_frames.js), on a page of their own: each loads
// once, a parked one draws nothing, takes no focus and keeps what was typed, and the oldest goes
// when there are too many.
async page => {
  const misses = [], fs = process.getBuiltinModule("node:fs"), tree = process.env.ONTIC_TREE
  const source = fs.readFileSync(tree + "/assets/js/kept_frames.js", "utf8")
  const css = /\.o-frames \{[\s\S]*?\n\}/.exec(fs.readFileSync(tree + "/assets/css/app.css", "utf8"))[0]
  const widget = `<!doctype html><label>Note <input id="note"></label><p id="p"></p><script>
    window.born = Math.random(); window.drawn = 0;
    (function draw() { drawn++; p.textContent = drawn; requestAnimationFrame(draw) })()
  </script>`
  const host = `<!doctype html><meta name="viewport" content="width=device-width"><style>body{margin:0}iframe{border:0;width:100%;height:100%}
    #panel{position:fixed;inset:0 0 0 auto;width:min(100vw,600px);background:#fff}
    #panel[data-fullscreen]{inset:12px;width:auto}#panel[data-state=closed]{transform:translateX(-200vw);visibility:hidden}${css}#frames{inset:0}</style>
    <button id="before">Before</button><div id="panel"><div id="frames" class="o-frames"></div></div><button id="after">After</button>`
  for (const [width, limit] of [[1440, 4], [390, 2]]) {
    const phone = width === 390, loads = {}
    const context = await page.context().browser().newContext({viewport: {width, height: 844}, isMobile: phone, hasTouch: phone})
    const tab = await context.newPage()
    const say = (ok, what) => { if (!ok) misses.push(width + " " + what) }
    tab.on("pageerror", error => say(false, "page error: " + error.message))
    await context.route("**/*", route => {
      const path = new URL(route.request().url()).pathname
      if (path === "/kept_frames.js") return route.fulfill({contentType: "text/javascript", body: source})
      if (!path.startsWith("/w/")) return route.fulfill({contentType: "text/html", body: host})
      loads[path.slice(3)] = (loads[path.slice(3)] || 0) + 1
      return route.fulfill({contentType: "text/html", body: widget, headers: {"content-security-policy": "sandbox allow-scripts"}})
    })
    try {
      await tab.goto("http://frames.test/")
      await tab.evaluate(async () => {
        const {KeptFrames} = await import("/kept_frames.js")
        window.gone = []
        window.kept = new KeptFrames(document.getElementById("frames"), {gone: id => gone.push(id)})
        window.show = id => new Promise(done => {
          const known = kept.has(id)
          const holder = kept.show(id, holder => {
            const frame = document.createElement("iframe")
            frame.sandbox = "allow-scripts"
            frame.src = "/w/" + id
            frame.onload = done
            holder.append(frame)
          })
          if (known) done()
          holder.querySelector("iframe").title = id
        })
      })
      const show = id => tab.evaluate(id => show(id), id)
      const frame = async id => (await tab.locator(`[data-frame=${id}] iframe`).elementHandle()).contentFrame()
      const read = async id => (await frame(id)).evaluate(() => ({born, drawn, size: innerWidth + " " + innerHeight, note: note.value}))
      const type = async (id, text) => {
        await (await frame(id)).locator("#note").fill(text)
        // As widget_frame.js marks it when the widget's bridge says so.
        await tab.evaluate(id => { kept.holder(id).querySelector("iframe").dataset.typed = "" }, id)
      }
      await show("a")
      await type("a", "north wall")
      const a = await read("a")
      await show("b")
      await tab.waitForTimeout(500)
      const parked = await read("a"); await tab.waitForTimeout(1500); const later = await read("a")
      say(later.drawn - parked.drawn <= 2, "a parked frame drew " + (later.drawn - parked.drawn) + " times in 1.5 s")
      say(later.size === a.size, "a parked frame went from " + a.size + " to " + later.size)

      // Tab goes through the shown frame alone.
      await tab.locator("#before").focus()
      const seen = []
      for (let n = 0; n < 6; n++) {
        await tab.keyboard.press("Tab")
        seen.push(await tab.evaluate(() => document.activeElement.id || document.activeElement.title || document.activeElement.tagName))
      }
      say(!seen.includes("a"), "Tab reaches a parked frame: " + seen.join(" "))
      say(await tab.evaluate(() => { const f = kept.holder("a").querySelector("iframe"); f.focus(); return document.activeElement !== f }), "a parked frame takes the focus")
      const heard = await tab.locator("body").ariaSnapshot()
      say((heard.match(/iframe/g) || []).length === 1, "a screen reader finds " + (heard.match(/iframe/g) || []).length + " frames")
      const wide = await tab.evaluate(() => { const e = document.documentElement; window.scrollTo(-5000, 0); const left = scrollX; window.scrollTo(5000, 0); return [e.scrollWidth - e.clientWidth, left, scrollX] })
      say(wide.every(n => n === 0), "the page scrolls sideways: " + wide.join(" "))

      await show("a")
      const again = await read("a")
      say(again.born === a.born && again.note === "north wall", "shown again it reads " + JSON.stringify(again))
      await tab.waitForTimeout(500)
      say((await read("a")).drawn > again.drawn, "shown again it does not draw")

      // The panel around them fills the screen and goes back, and closes and opens again
      // (OnticWeb.ThreadPanel). The parked one stays away.
      const off = () => tab.evaluate(() => kept.holder("b").getBoundingClientRect().right <= 0)
      const panel = (name, value) => tab.evaluate(([name, value]) => {
        const panel = document.getElementById("panel")
        value === null ? panel.removeAttribute(name) : panel.setAttribute(name, value)
        panel.inert = panel.dataset.state === "closed"
      }, [name, value])
      await panel("data-fullscreen", "true")
      await tab.waitForTimeout(200)
      say(parseInt((await read("a")).size) === width - 24, "in full screen it is " + (await read("a")).size)
      say(await off(), "in full screen a parked frame shows")
      await show("b"); await show("a")
      await panel("data-fullscreen", null)
      say(await off(), "back from full screen a parked frame shows")
      await panel("data-state", "closed")
      await tab.waitForTimeout(500)
      const closed = await read("a"); await tab.waitForTimeout(1000)
      say((await read("a")).drawn - closed.drawn <= 2, "in a closed panel it draws")
      await panel("data-state", null)
      say((await read("a")).born === a.born && (await read("a")).note === "north wall", "after full screen and closing it began again")

      // One more than there is room for: b was shown longest ago of those with nothing typed.
      for (const id of ["c", "d", "e"].slice(0, limit - 1)) await show(id)
      say(await tab.locator("[data-frame]").count() === limit, "not " + limit + " frames alive")
      say((await tab.evaluate(() => gone.join())) === "b", "gone: " + await tab.evaluate(() => gone.join()))
      const typed = await read("a")
      say(typed.born === a.born && typed.note === "north wall", "the typed one was lost")
      say(Object.values(loads).every(n => n === 1), "loads " + JSON.stringify(loads))
      // It starts again from its beginning.
      await show("b")
      say(loads.b === 2, "one that went did not load again")
      // All typed in: the oldest goes all the same.
      for (const id of await tab.evaluate(() => [...kept.holders.keys()])) await tab.evaluate(id => { kept.holder(id).querySelector("iframe").dataset.typed = "" }, id)
      await show("z")
      say(await tab.locator("[data-frame]").count() === limit, "typed in, there are more than " + limit)
      say(!await tab.evaluate(() => kept.has("a")), "typed in, the oldest stayed")
    } catch (error) { say(false, error.message.slice(0, 300)) }
    await context.close()
  }
  if (misses.length) throw Error(misses.join(" | "))
}
