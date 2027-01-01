// Projects keeps its place at the sidebar's foot whatever the threads above it do, and the two
// panes scroll, resize, fold and search apart (ontic.web.shell.req.rail_split,
// ontic.web.shell.req.rail_project_search).
async page => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = []
  for (const [width, height] of [[1694, 1022], [1440, 504]]) {
    const tab = await page.context().browser().newPage({
      viewport: {width, height}, storageState: await page.context().storageState(), colorScheme: "dark"
    })
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", error => misses.push(height + " page error: " + error.message.slice(0, 200)))
    // Where Projects stands in each frame from the first one on.
    await tab.addInitScript(() => {
      window.tops = []
      const look = () => {
        const pane = document.getElementById("rail-projects")
        if (pane) window.tops.push(Math.round(pane.getBoundingClientRect().top))
        requestAnimationFrame(look)
      }
      requestAnimationFrame(look)
    })
    const shot = name => tab.screenshot({path: proof + "/wave19-" + name + "-" + width + "x" + height + ".png"})
    const same = (got, want, what) => { if (JSON.stringify(got) !== JSON.stringify(want)) throw Error(what + ": " + JSON.stringify(got) + ", not " + JSON.stringify(want)) }
    const near = (got, want, what, slack = 1.5) => { if (Math.abs(got - want) > slack) throw Error(what + ": " + got + ", not " + want) }
    const step = async (name, run) => {
      try { await run() } catch (error) {
        misses.push(height + " " + name + ": " + error.message.slice(0, 400))
        await shot("failed-" + name.replaceAll(" ", "-"))
      }
    }
    const look = () => tab.evaluate(() => {
      const box = id => document.getElementById(id).getBoundingClientRect()
      const rail = box("rail"), pane = box("rail-projects"), gear = box("rail-settings")
      return {
        top: pane.top, height: pane.height, foot: Math.round(rail.bottom - pane.bottom), rail: rail.height,
        up: document.getElementById("rail-scroll").scrollTop,
        down: document.getElementById("rail-projects-list").scrollTop,
        room: document.getElementById("rail-scroll").clientHeight,
        gear: gear.height > 0 && gear.bottom <= innerHeight
      }
    })
    const shown = () => tab.locator("#rail-projects-list [data-project]:visible [data-name]").allTextContents()
    const settle = () => tab.waitForTimeout(350)
    const open = async path => {
      await tab.goto(new URL(path, page.url()).href)
      await tab.waitForSelector(".phx-connected #rail-projects-list [data-project]")
      await settle()
    }
    const wheel = async (id, dy) => {
      const box = await tab.locator("#" + id).boundingBox()
      await tab.mouse.move(box.x + box.width / 2, box.y + box.height / 2)
      await tab.mouse.wheel(0, dy)
      await settle()
    }
    const drag = async dy => {
      const box = await tab.locator("#rail-split-handle").boundingBox()
      const x = box.x + box.width / 2, y = box.y + box.height / 2
      await tab.mouse.move(x, y)
      await tab.mouse.down()
      await tab.mouse.move(x, y + dy, {steps: 6})
      await tab.mouse.up()
    }
    const saved = () => tab.evaluate(() => localStorage.getItem("ontic:rail-projects"))

    await open("/projects/cypress")
    const rest = await look()
    await step("rest", async () => {
      near(rest.height, Math.max(Math.min(112, rest.rail * 0.3), rest.rail * 0.2), "The first height")
      same(rest.foot, 0, "The gap under Projects")
      same(rest.gear, true, "Settings in sight")
      if (rest.room < 60) throw Error("The threads have " + rest.room + " px")
      await shot("dark")
    })

    await step("filter", async () => {
      const button = tab.locator("#filter-nav-projects-cypress")
      await button.scrollIntoViewIfNeeded()
      const at = (await button.boundingBox()).y
      await tab.evaluate(() => { window.tops = [] })
      await button.click()
      await tab.locator("#rail-project-filter").waitFor()
      await tab.locator("#rail-project-empty").waitFor()
      await settle()
      near((await button.boundingBox()).y, at, "The funnel under the pointer", 0)
      await shot("filtered")
      await button.click()
      await tab.locator("#rail-project-filter").waitFor({state: "detached"})
      await settle()
      same(await tab.evaluate(() => [...new Set(window.tops)]), [Math.round(rest.top)], "Every top of Projects")
    })

    await step("domain", async () => {
      await tab.evaluate(() => { window.tops = [] })
      for (const focus of ["work", "all"]) {
        await tab.locator("#domain-switch-" + focus).click()
        await tab.locator("#domain-switch-" + focus + "[aria-checked=true]").waitFor()
        await settle()
        same((await shown()).includes("Almanac"), focus === "all", "A personal project under " + focus)
      }
      same(await tab.evaluate(() => [...new Set(window.tops)]), [Math.round(rest.top)], "Every top through a focus")
    })

    await step("scroll apart", async () => {
      await wheel("rail-projects-list", 90)
      const down = await look()
      same([down.up, down.down > 0], [0, true], "A wheel over Projects")
      await wheel("rail-scroll", 120)
      const both = await look()
      same([both.up > 0, both.down], [true, down.down], "A wheel over the threads")
      // The filter's short list takes nothing from the place the full one had.
      await tab.locator("#filter-nav-projects-cypress").evaluate(button => button.click())
      await tab.locator("#rail-project-filter").waitFor()
      await tab.locator("#rail-project-filter").click()
      await tab.locator("#rail-project-filter").waitFor({state: "detached"})
      await settle()
      near((await look()).up, both.up, "The threads' place after the filter")
      await tab.locator("#rail-projects-list a:visible").evaluateAll(links => {
        const list = document.getElementById("rail-projects-list").getBoundingClientRect()
        links.find(a => { const r = a.getBoundingClientRect(); return r.bottom > list.top && r.top < list.bottom && !a.hasAttribute("aria-current") }).click()
      })
      await tab.waitForURL(url => url.pathname !== "/projects/cypress")
      await tab.waitForSelector(".phx-connected #rail-projects-list [data-project]")
      await settle()
      const next = await look()
      near(next.up, both.up, "The threads' place on the next page")
      near(next.down, both.down, "Projects' place on the next page")
      near(next.top, rest.top, "Projects on the next page", 0)
    })

    await step("drag", async () => {
      await drag(-60)
      const tall = await look()
      near(tall.height, rest.height + 60, "Sixty px up")
      const kept = await saved()
      await tab.evaluate(() => { window.tops = [] })
      await tab.reload()
      await tab.waitForSelector(".phx-connected #rail-projects-list [data-project]")
      await settle()
      same(await tab.evaluate(() => [...new Set(window.tops)]), [Math.round(tall.top)], "Every top through a reload")
      await shot("dragged")
      await drag(-2000)
      const most = await look()
      near(most.height, Math.max(Math.min(112, most.rail * 0.3), Math.min(most.rail * 0.65, most.rail - 320)), "The most")
      await drag(2000)
      near((await look()).height, Math.min(112, most.rail * 0.3), "The least")
      // Another window height changes what shows and not what is kept.
      const least = await saved()
      await tab.setViewportSize({width, height: height - 60})
      await settle()
      same((await look()).foot, 0, "The foot of a lower window")
      same(await saved(), least, "The share in a lower window")
      await tab.setViewportSize({width, height})
      await settle()
      if (!kept || kept === least) throw Error("Kept " + kept + ", then " + least)
      await tab.locator("#rail-split-handle").dblclick()
      near((await look()).height, rest.height, "A double click")
      same(await saved(), null, "The share after a double click")
    })

    await step("keys", async () => {
      const handle = tab.locator("#rail-split-handle")
      await handle.focus()
      await tab.keyboard.press("ArrowUp")
      near((await look()).height, rest.height + 16, "Arrow Up")
      same(Number(await handle.getAttribute("aria-valuenow")), Math.round((rest.height + 16) / rest.rail * 100), "What the handle says")
      await shot("handle-focus")
      await tab.keyboard.press("ArrowDown")
      near((await look()).height, rest.height, "Arrow Down")
      await tab.keyboard.press("End")
      const end = (await look()).height
      await tab.keyboard.press("Home")
      const home = (await look()).height
      if (end <= home) throw Error("End gives " + end + " and Home " + home)
      await tab.keyboard.press("Enter")
      near((await look()).height, rest.height, "Enter")
    })

    await step("fold", async () => {
      await drag(-40)
      const tall = await look()
      await tab.locator("#rail-projects-toggle").click()
      near((await look()).height, 37, "The folded pane")
      same(await tab.locator("#rail-projects-toggle").getAttribute("aria-expanded"), "false", "The fold's state")
      for (const id of ["rail-split-handle", "rail-projects-list", "rail-projects-search", "nav-new-project"]) {
        same(await tab.locator("#" + id).isVisible(), false, "#" + id + " in the fold")
      }
      await tab.evaluate(() => { window.tops = [] })
      await tab.reload()
      await tab.waitForSelector(".phx-connected #rail-projects-toggle[aria-expanded=false]")
      await settle()
      same((await tab.evaluate(() => [...new Set(window.tops)])).length, 1, "Tops through a folded reload")
      await shot("folded")
      await tab.locator("#rail-projects-toggle").click()
      near((await look()).height, tall.height, "The height after the fold")
      await tab.locator("#rail-split-handle").dblclick()
    })

    await step("search", async () => {
      await open("/chat/triage-pm")
      await tab.waitForSelector("#composer-input")
      // Show the real Stop on an idle thread and catch it before LiveView does.
      await tab.evaluate(() => {
        window.liveSocket.js().setAttribute(document.getElementById("composer"), "data-running", "true")
        window.stops = 0
        window.addEventListener("click", event => {
          if (!event.target.closest("#composer-stop")) return
          event.stopImmediatePropagation()
          event.preventDefault()
          window.stops++
        }, true)
      })
      const before = await look()
      const all = await shown()
      const field = tab.locator("#rail-projects-q")
      await tab.locator("#rail-projects-search").click()
      same(await field.evaluate(el => el === document.activeElement), true, "Focus in the field")
      same(await shown(), all, "An empty search")
      await tab.keyboard.type("REP lan")
      same(await shown(), ["Lantern repairs"], "Two words in any order and case")
      near((await look()).top, before.top, "Projects while they type", 0)
      await shot("search")
      // What an agent does meanwhile brings no hidden row back.
      await tab.locator("#rail-filter-all").evaluate(option => option.click())
      await settle()
      same(await shown(), ["Lantern repairs"], "The search after a patch")
      await field.fill("annex")
      same(await shown(), ["orchard"], "A machine's name")
      await field.fill("zebra")
      same([await shown(), await tab.locator("#rail-projects-none p").innerText()], [[], "No project matches “zebra”."], "No match")
      await shot("no-match")
      await tab.locator("#rail-projects-clear").click()
      same(await shown(), all, "Clear")
      await field.fill("hayloft")
      await tab.keyboard.press("ArrowDown")
      same(await tab.evaluate(() => document.activeElement.id), "nav-projects-hayloft", "Arrow Down")
      await tab.keyboard.press("Escape")
      same([await field.inputValue(), await shown()], ["", all], "The first Escape")
      same(await field.evaluate(el => el === document.activeElement), true, "Focus after the first Escape")
      await tab.keyboard.press("Escape")
      same(await field.isVisible(), false, "The second Escape")
      same(await tab.evaluate(() => [document.activeElement.id, window.stops]), ["rail-projects-search", 0], "Focus, and turns stopped")
      await tab.keyboard.press("Escape")
      same(await tab.evaluate(() => window.stops), 1, "Escape with the search closed stops the turn")
      await tab.locator("#rail-projects-search").click()
      await tab.keyboard.type("hayl")
      await tab.keyboard.press("Enter")
      await tab.waitForURL(url => url.pathname === "/projects/hayloft")
      await tab.waitForSelector(".phx-connected #nav-projects-hayloft[aria-current=page]")
      await settle()
      same([await field.inputValue(), await shown()], ["hayl", ["Hayloft"]], "The search on the next page")
      near((await look()).top, before.top, "Projects after Enter", 0)
      await tab.locator("#rail-projects-close").click()
      same(await shown(), all, "Close")
    })

    await step("select", async () => {
      await tab.locator("#rail-select").click()
      const bar = await tab.locator("#rail-select-bar").boundingBox()
      near(bar.y + bar.height, (await look()).top, "The Select bar above Projects")
      await shot("select")
      await tab.locator("#rail-select").click()
    })

    // Five machines online or more and one away, the tallest Projects, the filter's line and the Select
    // bar at once: the machines give way, and the threads keep room for a row.
    await step("crowded", async () => {
      await open("/projects/cypress")
      await tab.locator("#rail-split-handle").focus()
      await tab.keyboard.press("End")
      const top = (await look()).top
      const crowd = () => tab.evaluate(() => {
        const box = selector => { const r = document.querySelector(selector)?.getBoundingClientRect(); return r && {top: r.top, bottom: r.bottom} }
        const head = box("#rail-head"), bar = box("#rail-select-bar"), only = box("#rail-project-filter")
        // What a tap in the middle of an element lands on.
        const hit = el => { const r = el.getBoundingClientRect(); return el.contains(document.elementFromPoint(r.x + r.width / 2, r.y + r.height / 2)) }
        const rows = [...document.querySelectorAll("#rail-scroll .o-triage-row")].filter(row => row.offsetParent)
        const free = row => { const r = row.getBoundingClientRect(); return r.top >= head.bottom && r.bottom <= bar.top && hit(row) }
        const list = document.getElementById("rail-scroll")
        list.scrollTop = 0
        const first = rows.some(free)
        list.scrollTop += rows.at(-1).getBoundingClientRect().top - head.bottom - 8
        const last = free(rows.at(-1))
        list.scrollTop = 0
        const strip = document.getElementById("rail-machines")
        return {
          machines: strip.querySelectorAll("[data-machine]").length >= 5,
          machine: strip.clientHeight >= 28,
          apart: head.bottom <= bar.top, first, last,
          only: only ? only.bottom <= head.bottom && hit(document.getElementById("rail-project-filter")) : null
        }
      })
      await tab.locator("#rail-select").click()
      await tab.locator("#rail-select-bar").waitFor()
      await settle()
      const clear = {machines: true, machine: true, apart: true, first: true, last: true}
      same(await crowd(), {...clear, only: null}, "Select over the tallest Projects")
      await tab.locator("#filter-nav-projects-cypress").evaluate(button => button.click())
      await tab.locator("#rail-project-filter").waitFor()
      await settle()
      same(await crowd(), {...clear, only: true}, "Select and the filter over the tallest Projects")
      near((await look()).top, top, "Projects while the rest crowds", 0)
      await shot("crowded")
      await tab.locator("#rail-project-filter").click()
      await tab.locator("#rail-select").click()
      await tab.locator("#rail-split-handle").dblclick()
    })

    await step("menu", async () => {
      await tab.locator("#nav-projects-hayloft").click({button: "right"})
      await tab.locator("#rail-ctx-menu").getByText("Unpin from sidebar").waitFor()
      await shot("menu")
      await tab.keyboard.press("Escape")
    })

    await step("light", async () => {
      await tab.evaluate(() => window.dispatchEvent(new CustomEvent("ontic:theme", {detail: {choice: "light"}})))
      await open("/projects/cypress")
      await shot("light")
    })
    await tab.evaluate(() => window.dispatchEvent(new CustomEvent("ontic:theme", {detail: {choice: "system"}})))
    await tab.close()
  }

  // The phone draws no sidebar, and on its side the two panes scroll as one.
  for (const [width, height] of [[390, 844], [844, 390]]) {
    const context = await page.context().browser().newContext({
      viewport: {width, height}, storageState: await page.context().storageState(), hasTouch: true, isMobile: true
    })
    const tab = await context.newPage()
    tab.on("pageerror", error => misses.push(width + " page error: " + error.message.slice(0, 200)))
    try {
      for (const path of ["/threads", "/projects"]) {
        await tab.goto(new URL(path, page.url()).href)
        await tab.waitForSelector(".phx-connected #main")
        await tab.waitForTimeout(350)
        if (width < height && await tab.locator("#rail").isVisible()) misses.push("The phone draws the sidebar on " + path)
        if (await tab.evaluate(() => document.documentElement.scrollWidth > innerWidth)) misses.push(width + " scrolls sideways on " + path)
        await tab.screenshot({path: proof + "/wave19-phone" + path.replace("/", "-") + "-" + width + ".png"})
      }
      if (width > height) {
        await tab.locator("#rail-open").tap()
        await tab.locator("#rail-projects").waitFor()
        await tab.waitForTimeout(350)
        const got = await tab.evaluate(() => {
          const box = document.getElementById("rail-menus")
          const all = box.scrollHeight > box.clientHeight
          box.scrollTop = box.scrollHeight
          const last = [...document.querySelectorAll("#rail-projects-list [data-project]")].at(-1).getBoundingClientRect()
          return {all, reached: last.bottom <= innerHeight + 1, handle: document.getElementById("rail-split-handle").offsetHeight}
        })
        if (!got.all || !got.reached || got.handle) misses.push("On its side: " + JSON.stringify(got))
        await tab.screenshot({path: proof + "/wave19-side.png"})
      }
    } catch (error) {
      misses.push(width + ": " + error.message.slice(0, 400))
    }
    await context.close()
  }
  if (misses.length) throw Error(misses.join(" | "))
}
