// The panel beside a thread as one sheet on the phone (ontic.web.threads.req.panel_tabs): one button
// opens it, its tabs stand still while the sheet under them changes, and Close, a tap outside and
// Back close all of it, on this machine and on a linked one.
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState()
  await act("seed-answered-there")
  await act("seed-artifacts-beside")
  const SHEETS = "#thread-workbench, #artifacts-sheet, #thread-inspector, #evidence-drawer, #panel-opening"
  const names = ["Workbench", "Artifacts", "Decisions", "Logs"]

  for (const colorScheme of ["dark", "light"]) for (const [width, height] of [[390, 844], [360, 740], [320, 640]]) {
    const tab = await page.context().browser().newPage({storageState, viewport: {width, height}, colorScheme, hasTouch: true, isMobile: true})
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push("page error: " + e.message.slice(0, 200)))
    let at = width + "-" + colorScheme
    const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
    const el = (selector, opts) => tab.locator(selector, opts)
    const shot = async name => { await tab.waitForTimeout(400); await tab.screenshot({path: proof + "/phone-tabs-" + name + "-" + at + ".png"}) }
    // What shows: the sheets, how many scrims dim the page, and the row with its tabs.
    const now = () => tab.evaluate(SHEETS => {
      const box = el => { const {x, y, width, height} = el.getBoundingClientRect(); return [x, y, width, height].map(Math.round) }
      const seen = el => el.checkVisibility({visibilityProperty: true, opacityProperty: true}) && el.getBoundingClientRect().top < innerHeight - 4
      const sheets = [...document.querySelectorAll(SHEETS)].filter(seen)
      const row = [...document.querySelectorAll(".o-phone-tabs")].find(el => !el.closest("[inert]") && seen(el))
      const covered = [...(sheets[0]?.querySelectorAll(".o-phone-tabs button, [data-panel-head] button") || [])].filter(seen).filter(el => {
        const b = el.getBoundingClientRect()
        return [b.left + 3, b.right - 3].some(x => !el.contains(document.elementFromPoint(x, b.y + b.height / 2)))
      })
      return {
        sheets: sheets.map(el => el.id), place: sheets.map(box).join("|"),
        scrims: [...document.querySelectorAll(".o-scrim")].filter(seen).length,
        row: row && [box(row)[1], box(row.querySelector("button"))[0]].join(), covered: covered.map(el => el.id).join(),
        tabs: row && [...row.querySelectorAll("button")].map(b => b.title).join(),
        lit: row?.querySelector("[aria-checked=true]")?.title,
        named: row && [...row.querySelectorAll(".truncate")].filter(n => n.getBoundingClientRect().width > 4).map(n => n.innerText.trim()).join(),
        cut: row && [...row.querySelectorAll(".truncate")].some(n => n.getBoundingClientRect().width > 4 && n.scrollWidth > n.clientWidth),
        entry: history.state?.onticSheet || null, length: history.length, wide: document.documentElement.scrollWidth <= innerWidth
      }
    }, SHEETS)
    const still = () => tab.waitForFunction(() => !document.getAnimations().some(a => a.effect?.target?.matches?.(".o-sheet, .o-scrim")))
    const settle = async () => { await tab.waitForTimeout(350); await still(); await tab.waitForTimeout(100) }
    const pick = async (name, body) => {
      await el(".o-phone-tabs button[title=" + name + "]:visible").tap()
      await el(body).filter({visible: true}).first().waitFor()
    }
    const lead = el("#workbench-toggle")
    const start = async path => {
      await tab.goto(new URL(path, page.url()).href)
      await el(".phx-connected #thread-top").waitFor()
      await tab.waitForTimeout(900)
      want(await lead.isVisible(), "the header has no way to the panel")
      await lead.tap()
      await el("#thread-workbench .o-phone-tabs").waitFor()
      await settle()
      // With one thing waiting it opens on that.
      if (await el("#workbench-back").count()) await el("#workbench-back").tap()
      await el("#workbench-back").waitFor({state: "detached"})
      await settle()
    }
    try {
      for (const [where, path] of [["here", "/chat/invoice-desk"], ["linked", "/instances/sparebox/chat/invoice-far"]]) {
        at = where + "-" + width + "-" + colorScheme
        await start(path)
        const address = tab.url(), first = await now()
        want(first.sheets.join() === "thread-workbench" && first.scrims === 1, "the button opens " + first.sheets + " and " + first.scrims + " scrims")
        want(first.tabs === names.join(), "the tabs are " + first.tabs)
        want(first.place.split(",")[3] / height > 0.85, "the sheet is " + first.place)
        await shot("1-workbench")
        for (const [name, body] of [["Artifacts", "#artifacts-rows > li"], ["Decisions", "#decision-rows li"], ["Logs", "#thread-inspector, #evidence-drawer"], ["Artifacts", "#artifacts-rows > li"], ["Logs", "#thread-inspector, #evidence-drawer"], ["Workbench", "#workbench-rows, #workbench-lineage"]]) {
          await pick(name, body)
          // At once, not after a slide: the new sheet is where the one before it was.
          const quick = await now()
          // For a moment the one before can still lie there too.
          want(quick.place.split("|").every(place => place === first.place), name + " comes in from " + quick.place + ", not " + first.place)
          await settle()
          const is = await now()
          want(is.sheets.length === 1 && is.scrims === 1, name + " shows " + is.sheets + " under " + is.scrims + " scrims")
          want(is.place === first.place && is.row === first.row, name + " moves the sheet from " + first.place + " " + first.row + " to " + is.place + " " + is.row)
          want(is.lit === name && is.named === name && !is.cut, name + ": lit is " + is.lit + ", named " + is.named + (is.cut ? ", cut" : ""))
          want(is.tabs === names.join() && !is.covered, name + ": the tabs are " + is.tabs + ", covered " + is.covered)
          want(is.wide, name + ": the page scrolls sideways")
          want(is.entry === first.entry && is.length === first.length, name + " adds to the history")
          await shot("2-" + name.toLowerCase())
        }

        // A height they drag it to holds under every tab.
        const grab = await el("#thread-workbench [data-sheet-grab]").boundingBox()
        await tab.mouse.move(width / 2, grab.y + 10)
        await tab.mouse.down()
        await tab.mouse.move(width / 2, grab.y + height * 0.15, {steps: 6})
        await tab.mouse.move(width / 2, grab.y + height * 0.28, {steps: 6})
        await tab.waitForTimeout(150)
        await tab.mouse.up()
        await settle()
        const low = await now()
        want(Math.abs(low.place.split(",")[3] / height - 0.64) < 0.02, "dragged down the sheet is " + low.place)
        for (const [name, body] of [["Artifacts", "#artifacts-rows > li"], ["Logs", "#thread-inspector, #evidence-drawer"], ["Decisions", "#decision-rows li"]]) {
          await pick(name, body)
          await settle()
          want((await now()).place === low.place, name + " does not keep the height they dragged to: " + (await now()).place)
        }
        // What Logs showed is there when they come back to it.
        await pick("Logs", "#thread-inspector, #evidence-drawer")
        want(!await el("#inspector-loading, #remote-activity-state").filter({visible: true, hasText: "Loading"}).count(), "Logs loads again")
        await pick("Workbench", "#workbench-rows, #workbench-lineage")
        await settle()

        // Close under any tab closes all of it.
        for (const [name, body, close] of [["Logs", "#thread-inspector, #evidence-drawer", "#inspector-close, #evidence-close"], ["Artifacts", "#artifacts-rows > li", "#artifacts-close"], ["Decisions", "#decision-rows li", "#workbench-close"]]) {
          await pick(name, body)
          await settle()
          await el(close).filter({visible: true}).first().tap()
          await settle()
          const shut = await now()
          want(!shut.sheets.length && !shut.scrims, "Close under " + name + " leaves " + shut.sheets + " and " + shut.scrims + " scrims")
          want(tab.url() === address, "Close under " + name + " leads to " + tab.url())
          await lead.tap()
          await el("#thread-workbench .o-phone-tabs").waitFor()
          await settle()
        }

        // A tap outside does the same, and so does Back, which stays on the page.
        await pick("Logs", "#thread-inspector, #evidence-drawer")
        await settle()
        await tab.touchscreen.tap(width / 2, 8)
        await settle()
        want(!(await now()).sheets.length, "a tap outside leaves " + (await now()).sheets)
        for (const [name, body] of [["Artifacts", "#artifacts-rows > li"], ["Logs", "#thread-inspector, #evidence-drawer"]]) {
          await lead.tap()
          await el("#thread-workbench .o-phone-tabs").waitFor()
          await settle()
          await pick(name, body)
          await settle()
          await tab.goBack()
          await settle()
          const back = await now()
          want(!back.sheets.length && !back.scrims, "Back under " + name + " leaves " + back.sheets + " and " + back.scrims + " scrims")
          want(tab.url() === address, "Back under " + name + " leads to " + tab.url())
        }

        // Opened on the one thing that waits, it has one height and one step in the history too. One
        // Back closes it, however often the tab changed.
        await lead.tap()
        await el("#workbench-back").waitFor()
        await settle()
        const card = await now()
        for (const [name, body] of [["Artifacts", "#artifacts-rows > li"], ["Workbench", "#workbench-back"], ["Logs", "#thread-inspector, #evidence-drawer"], ["Decisions", "#decision-rows li"], ["Workbench", "#workbench-back"]]) {
          await pick(name, body)
          await settle()
          const is = await now()
          want(is.place === card.place && is.length === card.length && is.entry === card.entry, name + " from a card: " + [is.place, is.length, is.entry] + ", not " + [card.place, card.length, card.entry])
        }
        await tab.goBack()
        await settle()
        want(!(await now()).sheets.length && tab.url() === address, "Back from a card after the tabs leaves " + (await now()).sheets + " at " + tab.url())

        // An item stands under the same tabs, and Back leads to its list.
        await lead.tap()
        await el("#thread-workbench .o-phone-tabs").waitFor()
        await pick("Decisions", "#decision-rows li")
        await settle()
        await el("#decision-rows li button").first().tap()
        await el("#workbench-back").waitFor()
        await settle()
        const item = await now()
        want(item.lit === "Decisions" && !item.covered, "over an item " + item.lit + " is lit, and covered are " + item.covered)
        await shot("3-item")
        await tab.goBack()
        await el("#decision-rows li").first().waitFor()
        await settle()
        want((await now()).lit === "Decisions", "Back from an item leads to " + (await now()).lit)
        // Once the tab changed that step is over.
        await el("#decision-rows li button").first().tap()
        await el("#workbench-back").waitFor()
        await settle()
        await pick("Artifacts", "#artifacts-rows > li")
        await settle()
        await tab.goBack()
        await settle()
        want(!(await now()).sheets.length && tab.url() === address, "Back after an item and a tab leaves " + (await now()).sheets + " at " + tab.url())
      }
    } catch (error) {
      misses.push(at + " " + error.message.split("\n").slice(0, 3).join(" "))
      await shot("miss").catch(() => {})
    } finally {
      await tab.close()
    }
  }
  if (misses.length) throw new Error(misses.join("; "))
}
