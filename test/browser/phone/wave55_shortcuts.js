// The keys of Annotate page and the shortcuts work from anywhere: while they type, over a sheet,
// a menu, the palette, the annotator, a pick on the page and an expanded widget, and from a
// widget's frame. A key changed in Settings works in every open page at once, and the old one
// does nothing (ontic.web.shell.req.shortcuts_page).
async page => {
  const misses = [], proof = await page.evaluate(() => window.__onticProofDir || ".")
  const storageState = await page.context().storageState(), origin = new URL(page.url()).origin
  const context = await page.context().browser().newContext({viewport: {width: 1440, height: 900}, storageState, reducedMotion: "reduce"})
  // Ontic.app from before it followed the setting, and one that does.
  const inApp = async handlers => {
    const tab = await context.newPage()
    await tab.addInitScript(names => {
      window.told = []
      window.webkit = {messageHandlers: Object.fromEntries(names.map(name => [name, {postMessage: m => { window.told.push([name, m]) }}]))}
    }, handlers)
    return tab
  }
  const tab = await context.newPage(), other = await context.newPage()
  const say = what => misses.push(what)
  const review = "/chat/" + process.env.ONTIC_REVIEW_THREAD
  const go = async (path, on = tab) => {
    await on.goto(origin + path)
    await on.locator("[data-phx-main].phx-connected").waitFor()
    await on.waitForTimeout(400)
  }
  tab.setDefaultTimeout(10000)
  other.setDefaultTimeout(10000)
  tab.on("pageerror", error => say("page error: " + error.message.slice(0, 200)))
  const annotator = tab.locator("#annotator"), sheet = tab.locator("#shortcuts")
  const ANNOTATE = "ControlOrMeta+Shift+s", KEYS = "ControlOrMeta+Shift+?"
  const onTop = selector => tab.evaluate(s => {
    const el = document.querySelector(s), r = el.getBoundingClientRect()
    return el.contains(document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2))
  }, selector)
  const annotates = async (what, key = ANNOTATE) => {
    await tab.keyboard.press(key)
    await annotator.waitFor().catch(() => say("Annotate does not open " + what))
    await tab.keyboard.press("Escape")
    await annotator.waitFor({state: "detached"}).catch(() => say("The annotator stays " + what))
  }
  const lists = async (what, key = KEYS) => {
    await tab.keyboard.press(key)
    await sheet.waitFor().catch(() => say("The shortcuts do not open " + what))
    await tab.waitForTimeout(150)
    if (!await onTop("#shortcuts")) say("Something covers the shortcuts " + what)
    await tab.keyboard.press(key)
    await sheet.waitFor({state: "hidden"}).catch(() => say("The shortcuts stay " + what))
  }
  // A click while the thread still scrolls can go astray.
  const openWidget = async () => {
    await go(review)
    const card = tab.locator("#entries section[data-marker^=part-] button").first(), frame = tab.locator("#workbench-frames iframe").first()
    await card.waitFor({state: "attached"})
    for (let n = 0; n < 5 && !await frame.isVisible(); n++) {
      await card.evaluate(e => e.click())
      await tab.waitForTimeout(800)
    }
    await frame.waitFor()
    return frame
  }
  const step = async (name, run) => {
    try { await run() } catch (error) {
      say(name + ": " + error.message.split("\n").slice(0, 4).join(" "))
      for (const [who, on] of [["page", tab], ["settings", other]])
        await on.screenshot({path: proof + "/shortcuts-failed-" + name.replace(/\W+/g, "-") + "-" + who + ".png"})
    }
  }

  await step("composer", async () => {
    await go("/chat/triage-pm")
    const field = tab.locator("#composer-input")
    await field.fill("Half a sentence")
    await lists("while they type")
    if (!await field.evaluate(e => e === document.activeElement)) say("The field lost the focus")
    await annotates("while they type")
    await tab.keyboard.press("?")
    if (await field.inputValue() !== "Half a sentence?") say("? is not typed: " + await field.inputValue())
    await field.fill("")
    await field.blur()
    await tab.keyboard.press("Shift+?")
    await sheet.waitFor()
    if (!(await sheet.innerText()).includes("Annotate page")) say("The sheet does not list Annotate page")
    await tab.keyboard.press("Escape")
    await sheet.waitFor({state: "hidden"})
  })
  await step("sheet", async () => {
    await tab.keyboard.press("ControlOrMeta+b")
    await tab.locator("#bw-quick-drawer").waitFor()
    await lists("over a sheet")
    await annotates("over a sheet")
    if (!await tab.locator("#bw-quick-drawer").isVisible()) say("The sheet closed")
    await lists("over a sheet again")
    await tab.keyboard.press("Escape")
  })
  await step("menu", async () => {
    await go("/chat/triage-pm")
    // A real right click in WebKit also selects a word, and then the browser's own menu stays.
    await tab.locator("#entries [data-entry=you] [data-bubble]").last().evaluate(e => {
      const {left, top} = e.getBoundingClientRect()
      e.dispatchEvent(new MouseEvent("contextmenu", {bubbles: true, cancelable: true, button: 2, clientX: left + 9, clientY: top + 9}))
    })
    await tab.locator("#msg-ctx-menu-menu").waitFor()
    if (!/⌘ ⇧ S|Ctrl\+Shift\+S/.test(await tab.locator("#msg-ctx-menu-menu [id$=-annotate]").innerText())) say("The menu does not name the key")
    await annotates("over a menu")
  })
  await step("palette", async () => {
    await go("/chat/triage-pm")
    await tab.keyboard.press("ControlOrMeta+k")
    await tab.locator("#palette-query").waitFor()
    await annotates("over the palette")
    await tab.keyboard.press("ControlOrMeta+k")
    await tab.locator("#palette-query").waitFor()
    await lists("over the palette")
  })
  await step("part picker", async () => {
    await go("/chat/triage-pm")
    const pick = async () => {
      await tab.evaluate(() => window.dispatchEvent(new CustomEvent("ontic:snap", {detail: {part: true}})))
      await tab.locator("[data-pick-hint]").waitFor()
    }
    await pick()
    await annotates("during a pick")
    if (await tab.locator("[data-pick-hint]").isVisible()) say("The pick goes on after Annotate")
    await pick()
    await lists("during a pick")
    if (await tab.evaluate(() => "picking" in document.documentElement.dataset)) say("The pick goes on after the shortcuts")
  })
  await step("annotator", async () => {
    await tab.keyboard.press(ANNOTATE)
    const canvas = tab.locator("#annotator-canvas")
    await canvas.waitFor()
    const {x, y, width, height} = await canvas.boundingBox()
    await tab.mouse.move(x + width * 0.2, y + height * 0.3)
    await tab.mouse.down()
    await tab.mouse.move(x + width * 0.7, y + height * 0.5, {steps: 6})
    await tab.mouse.up()
    const drawn = await canvas.evaluate(e => e.toDataURL())
    await tab.keyboard.press(ANNOTATE)
    await lists("over the annotator")
    await tab.waitForTimeout(300)
    if (await canvas.evaluate(e => e.toDataURL()) !== drawn) say("The drawing is gone")
    await tab.keyboard.press("Escape")
    await annotator.waitFor({state: "detached"})
  })
  await step("widget frame", async () => {
    const frame = await openWidget()
    const focus = async () => {
      await frame.click({position: {x: 40, y: 40}})
      if (!await frame.evaluate(e => e === document.activeElement)) say("The frame takes no focus")
    }
    await focus()
    await annotates("from a widget's frame")
    await focus()
    await lists("from a widget's frame")
    // A pick in the widget ends too.
    await tab.locator("#workbench-widget-comment").click()
    await tab.locator("#workbench-frames[data-picking]").waitFor({state: "attached"})
    await annotates("during a pick in a widget")
    if (await tab.locator("#workbench-frames[data-picking]").count()) say("The pick in the widget goes on")
  })
  await step("expanded widget", async () => {
    // A session's page draws its widgets in place.
    await go("/sessions")
    const paths = await tab.evaluate(() => [...new Set([...document.querySelectorAll("#main a[href^='/sessions/']")].map(a => a.getAttribute("href")))])
    const expand = tab.locator("[data-widget-act=expand]").first()
    for (const path of paths) {
      await go(path)
      if (await expand.count()) break
    }
    if (!await expand.count()) throw Error("no session of " + paths.length + " has a widget")
    await expand.scrollIntoViewIfNeeded()
    await expand.click()
    await tab.locator("dialog:modal iframe").waitFor()
    await lists("over an expanded widget")
    await annotates("over an expanded widget")
    await tab.locator("dialog:modal iframe").click({position: {x: 40, y: 40}})
    await annotates("from an expanded widget's frame")
    await tab.locator("dialog:modal iframe").click({position: {x: 40, y: 40}})
    await lists("from an expanded widget's frame")
  })

  await step("a changed key", async () => {
    await go("/chat/triage-pm")
    await go("/settings/shortcuts", other)
    const shot = async (on, name) => {
      for (const scheme of ["light", "dark"]) {
        await on.evaluate(choice => window.dispatchEvent(new CustomEvent("ontic:theme", {detail: {choice}})), scheme)
        await on.waitForTimeout(300)
        await on.screenshot({path: proof + "/shortcuts-" + name + "-" + scheme + ".png"})
      }
      await on.evaluate(() => window.dispatchEvent(new CustomEvent("ontic:theme", {detail: {choice: "light"}})))
    }
    const change = async (id, ...keys) => {
      await other.locator("#shortcut-change-" + id).click()
      await other.waitForFunction(id => document.activeElement?.id === "shortcut-recorder-" + id, id)
      for (const key of keys) await other.keyboard.press(key)
    }
    await change("annotate", "Shift+x")
    await other.locator("#shortcut-annotate [role=alert]", {hasText: "types in a text field"}).waitFor()
    await other.keyboard.press("ControlOrMeta+Shift+d")
    await other.locator("#shortcut-annotate [role=alert]", {hasText: "Toggle diff"}).waitFor()
    await shot(other, "conflict")
    await other.locator("#shortcut-cancel").click()
    // The recorder takes keys that would do something else here.
    await change("annotate", "ControlOrMeta+k")
    await other.locator("#shortcut-annotate [role=alert]", {hasText: "Search Ontic"}).waitFor()
    if (await other.locator("#palette").isVisible()) say("The recorder let Search open")
    await other.locator("#shortcut-cancel").click()
    await change("annotate", "Escape")
    await other.locator("#shortcut-recorder-annotate").waitFor({state: "detached"})
    await change("annotate", "ControlOrMeta+j")
    await other.locator("#shortcut-reset-annotate").waitFor()
    await change("go_workers", "g", "x")
    await other.locator("#shortcut-reset-go_workers").waitFor()
    await other.evaluate(() => { document.activeElement?.blur(); document.getElementById("main").scrollTop = 0 })
    await shot(other, "settings")

    await tab.locator("#composer-input").fill("Typing")
    await tab.waitForFunction(() => document.getElementById("shortcut-keys").dataset.keys.includes("mod+j"))
    await tab.keyboard.press(ANNOTATE)
    await tab.waitForTimeout(700)
    if (await annotator.count()) say("The old key still annotates")
    await annotates("with its new key", "ControlOrMeta+j")
    await tab.keyboard.press(KEYS)
    await sheet.waitFor()
    if (!/⌘ J|Ctrl\+J/.test(await sheet.locator("[data-action=annotate]").innerText())) say("The sheet shows the old key")
    await shot(tab, "sheet")
    await tab.keyboard.press("Escape")
    await tab.locator("#composer-input").fill("")
    await tab.locator("#composer-input").blur()

    const frame = await openWidget()
    await frame.click({position: {x: 40, y: 40}})
    await tab.keyboard.press(ANNOTATE)
    await tab.waitForTimeout(700)
    if (await annotator.count()) say("The old key still annotates from a frame")
    await annotates("from a frame with its new key", "ControlOrMeta+j")

    await go("/projects")
    await tab.keyboard.press("g")
    await tab.keyboard.press("w")
    await tab.waitForTimeout(500)
    if (!tab.url().endsWith("/projects")) say("g w still goes to Workers")
    await tab.keyboard.press("g")
    await tab.keyboard.press("x")
    await tab.waitForURL("**/workers")
  })
  await step("Ontic.app", async () => {
    const prevented = (on, key) => on.evaluate(([key, mac]) => {
      const event = new KeyboardEvent("keydown", {key, shiftKey: true, metaKey: mac, ctrlKey: !mac, bubbles: true, cancelable: true})
      document.body.dispatchEvent(event)
      return event.defaultPrevented
    }, [key, process.platform === "darwin"])
    const old = await inApp(["onticMenu"]), now = await inApp(["onticMenu", "onticShortcuts"])
    await go("/projects", old)
    if (!await prevented(old, "s")) say("The menu of an older app keeps the old key")
    if (await old.locator("#annotator").count()) say("The old key annotates in an older app")
    if ((await old.evaluate(() => window.told)).some(([, m]) => "annotate" in m)) say("An older app's menu state changed")
    await go("/projects", now)
    const told = await now.evaluate(() => window.told.filter(([name]) => name === "onticShortcuts").map(([, m]) => m))
    if (JSON.stringify(told) !== '[{"annotate":"mod+j"}]') say("The app hears " + JSON.stringify(told))
  })
  await step("reset", async () => {
    await other.locator("#shortcuts-reset-all").click()
    await other.locator("#shortcuts-reset-all").waitFor({state: "detached"})
    await go("/chat/triage-pm")
    await annotates("after a reset")
  })
  await context.close()
  if (misses.length) throw Error(misses.join(" | "))
}
