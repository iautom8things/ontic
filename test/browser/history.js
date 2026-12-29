// Run with playwright-cli run-code in a fresh, signed-in seeded lane tab at desktop width.
async page => {
  const check = (ok, message) => { if (!ok) throw new Error(message) }
  const controls = page => {
    const back = page.locator("#rail-history-back")
    const forward = page.locator("#rail-history-forward")
    const at = async route => {
      const place = route.split("?")[0].slice(1) || "home"
      await page.waitForFunction(({route, place}) =>
        location.pathname + location.search === route &&
        document.querySelector(".phx-connected #nav-" + place + "[aria-current=page]") !== null,
        {route, place}, {timeout: 15000})
    }
    return {back, forward, at}
  }
  const {back, forward, at} = controls(page)
  // Cmd and a bracket are Ontic's on a Mac only.
  await page.context().addInitScript(() => {
    Object.defineProperty(navigator, "platform", {value: "MacIntel"})
    Object.defineProperty(navigator, "userAgentData", {value: undefined})
  })
  await page.goto(await page.evaluate(() => location.origin + "/"))
  await at("/")
  check(await back.isDisabled() && await forward.isDisabled(), "initial boundaries")
  await page.locator("#nav-projects").click()
  await at("/projects")
  await page.locator("#nav-workers").click()
  await at("/workers")
  await back.click()
  await at("/projects")
  await page.reload()
  await at("/projects")
  await forward.click()
  await at("/workers")
  check(await forward.isDisabled(), "forward boundary after reload")
  await page.keyboard.press("Meta+[")
  await at("/projects")
  await page.keyboard.press("Meta+]")
  await at("/workers")
  await page.goBack()
  await at("/projects")
  await page.keyboard.press("Alt+ArrowLeft")
  await at("/")
  check(await back.isDisabled(), "back boundary")
  await page.keyboard.press("Alt+ArrowRight")
  await at("/projects")
  await page.locator("#nav-home").click()
  await at("/")
  check(await forward.isDisabled(), "branch at a repeat URL")

  // LiveView keeps the same page mounted when the URL is unchanged.
  await page.evaluate(() => history.go(-2))
  await page.waitForSelector("#rail-history-forward:enabled", {timeout: 5000})
  check(await back.isDisabled(), "jump to the first visit to Home")
  await page.evaluate(() => history.go(2))
  await page.waitForSelector("#rail-history-back:enabled", {timeout: 5000})
  check(await forward.isDisabled(), "jump to the last visit to Home")

  const native = detail => page.evaluate(detail =>
    !document.body.dispatchEvent(new CustomEvent("ontic:menu", {detail, bubbles: true, cancelable: true})), detail)
  check(await native("back"), "native Back claimed")
  await at("/projects")
  check(await native("forward"), "native Forward claimed")
  await at("/")
  check(await native("forward"), "ring boundary must suppress WebKit fallback")

  const ignored = await page.evaluate(() => {
    // `moves`: one click on Back for the key and one for the menu, with no real traversal.
    const probe = (node, target = node, moves = 0) => {
      document.body.append(node)
      let clicks = 0
      const count = e => {
        if (!e.target.closest("[data-history]")) return
        clicks++
        e.stopImmediatePropagation()
      }
      window.addEventListener("click", count, true)
      const event = new KeyboardEvent("keydown", {key: "[", metaKey: true, bubbles: true, composed: true, cancelable: true})
      target.dispatchEvent(event)
      const word = new KeyboardEvent("keydown", {key: "ArrowLeft", altKey: true, bubbles: true, composed: true, cancelable: true})
      target.dispatchEvent(word)
      const fallback = target.dispatchEvent(new CustomEvent("ontic:menu", {
        detail: "back", bubbles: true, composed: true, cancelable: true,
      }))
      window.removeEventListener("click", count, true)
      node.remove()
      return event.defaultPrevented === moves > 0 && !word.defaultPrevented && !fallback && clicks === moves
    }
    const editor = document.createElement("div")
    editor.contentEditable = "true"
    const dialog = document.createElement("dialog")
    dialog.open = true
    const host = document.createElement("div")
    const input = document.createElement("input")
    host.attachShadow({mode: "open"}).append(input)
    const sheet = document.createElement("div")
    sheet.className = "o-sheet"
    sheet.dataset.state = "open"
    return probe(editor) && probe(sheet, sheet, 2) && probe(host, input, 2) &&
      [document.createElement("input"), document.createElement("textarea"), dialog].every(node => probe(node, node, 2))
  })
  check(ignored, "field, sheet and dialog move once per press, a rich editor keeps the keys")

  const noMove = await page.evaluate(() => {
    let clicks = 0
    const count = event => { if (event.target.closest("[data-history]")) clicks++ }
    document.addEventListener("click", count, true)
    for (const options of [
      {key: "[", metaKey: true, repeat: true}, {key: "ArrowRight", altKey: true, repeat: true},
      {key: "[", metaKey: true, shiftKey: true}, {key: "]", metaKey: true, ctrlKey: true},
      {key: "ArrowLeft", metaKey: true, altKey: true}, {key: "ArrowLeft", metaKey: true},
      {key: "[", altKey: true}, {key: "]", ctrlKey: true},
    ]) {
      document.body.dispatchEvent(new KeyboardEvent("keydown", {...options, bubbles: true, cancelable: true}))
    }
    const held = new CustomEvent("ontic:menu", {detail: "back", bubbles: true, cancelable: true})
    held.repeat = true
    const fallback = document.body.dispatchEvent(held)
    document.removeEventListener("click", count, true)
    return !fallback && clicks === 0
  })
  check(noMove, "held keys and wrong modifiers")

  const thread = () => page.waitForSelector(".phx-connected #thread-row-triage-pm[aria-current=page]")
  const selected = tab => page.waitForFunction(tab => {
    const link = document.querySelector(".phx-connected #tab-" + tab + "[aria-selected=true]")
    return link && link.href === location.href
  }, tab, {timeout: 15000})
  const openTab = async tab => {
    await page.locator("#tab-" + tab).click()
    await selected(tab)
  }

  await page.locator("#thread-row-triage-pm").click()
  await thread()
  await page.locator("#nav-projects-triage").click()
  await selected("overview")
  await openTab("handover")
  await back.click()
  await selected("overview")
  await page.reload()
  await selected("overview")
  await forward.click()
  await selected("handover")
  check(await forward.isDisabled(), "reopened the last project tab")
  await back.click()
  await selected("overview")
  await back.click()
  await thread()

  await page.locator("#nav-projects-triage").click()
  await selected("overview")
  await page.goto(await page.evaluate(() => location.origin + "/"))
  await at("/")
  await page.locator("#nav-projects").click()
  await at("/projects")
  const sameLength = await page.evaluate(() => {
    const before = history.length
    history.pushState({...history.state}, "", location.pathname + location.search + location.hash)
    return history.length === before
  })
  check(sameLength, "duplicate push reused its entry")
  await back.click()
  await at("/")
  check(await forward.isEnabled(), "forward available before leaving Ontic")

  const outside = "https://outside.invalid/"
  const respond = route => route.fulfill({contentType: "text/html", body: "<title>Outside</title>"})
  const checkDocuments = async page => {
    const {back, forward, at} = controls(page)
    const replaceOutside = async () => {
      await page.evaluate(url => location.replace(url), outside)
      await page.waitForURL(outside, {timeout: 10000})
    }
    await page.goto(outside)
    await page.goBack()
    await at("/")
    check(await forward.isDisabled(), "Forward cannot leave Ontic")
    await page.reload()
    await at("/")
    check(await forward.isDisabled(), "external branch stays discarded on reload")

    await page.locator("#nav-projects").click()
    await at("/projects")
    await page.locator("#nav-workers").click()
    await at("/workers")
    await back.click()
    await at("/projects")
    await page.goto(outside)
    await page.evaluate(() => history.go(-2))
    await at("/")
    check(await forward.isDisabled(), "unverified jumps discard the whole forward branch")

    await page.locator("#nav-projects").click()
    await at("/projects")
    await replaceOutside()
    await page.goBack()
    await at("/")
    check(await forward.isDisabled(), "external replacement cannot be reached through Forward")

    await page.locator("#nav-projects").click()
    await at("/projects")
    await page.locator("#nav-workers").click()
    await at("/workers")
    await back.click()
    await at("/projects")
    await replaceOutside()
    await page.goForward()
    await at("/workers")
    check(await back.isDisabled() && await forward.isDisabled(), "external replacement behind Workers")

    const home = await page.evaluate(() => location.origin + "/")
    await page.goto(outside)
    await page.goto(home)
    await at("/")
    await page.evaluate(() => location.replace("/projects"))
    await at("/projects")
    check(await back.isDisabled(), "replacing Home cannot expose its external predecessor")

    // Simulate a clean Back whose response aborts after beforeunload, before pagehide.
    await page.locator("#nav-home").click()
    await at("/")
    await page.evaluate(() => location.assign("/projects"))
    await at("/projects")
    check(await back.isEnabled(), "clean document has a predecessor")
    const attempted = await page.evaluate(() => {
      const go = history.go
      let delta
      history.go = step => {
        delta = step
        window.dispatchEvent(new Event("beforeunload"))
      }
      document.querySelector("#rail-history-back").click()
      history.go = go
      return delta
    })
    check(attempted === -1, "attempted clean Back")
    await replaceOutside()
    await page.goBack()
    await at("/")
    check(await forward.isDisabled(), "aborted clean Back cannot authorize a later replacement")

    const edit = async () => {
      await page.locator(".phx-connected #instructions-input").fill("Unsaved navigation test")
      await page.waitForSelector("#discard-instructions")
    }
    const answerBack = async (type, leave) => {
      const dialog = page.waitForEvent("dialog", {timeout: 5000})
      const click = back.click()
      const prompt = await dialog
      if (leave) await prompt.accept()
      else await prompt.dismiss()
      await click
      check(prompt.type() === type, "expected " + type + " on Back")
    }
    const discard = async () => {
      await page.waitForURL("**/agents/triage-pm")
      await page.locator("#discard-instructions").click()
      await page.waitForSelector("#discard-instructions", {state: "hidden"})
    }
    const openEditor = async () => {
      await page.evaluate(() => location.assign("/agents/triage-pm"))
      await edit()
    }

    // Start each document push at the end of native history.
    const freshHome = async () => {
      await page.goto(home + "projects")
      await at("/projects")
      await page.locator("#nav-home").click()
      await at("/")
    }
    await freshHome()
    await openEditor()
    await answerBack("beforeunload", false)
    const secondPrompt = page.waitForEvent("dialog", {timeout: 5000})
    const replacing = replaceOutside()
    const prompt = await secondPrompt
    await prompt.accept()
    await replacing
    check(prompt.type() === "beforeunload", "editor remained dirty on the second unload")
    await page.goBack()
    await at("/")
    check(await forward.isDisabled(), "second dirty unload cannot reuse cancelled Back")

    await freshHome()
    await openEditor()
    await answerBack("beforeunload", false)
    await discard()
    await replaceOutside()
    await page.goBack()
    await at("/")
    check(await forward.isDisabled(), "cancelled document Back cannot authorize an external visit")

    await freshHome()
    await openEditor()
    await answerBack("beforeunload", true)
    await at("/")
    check(await forward.isEnabled(), "accepting Back retains the editor")
    await forward.click()
    await page.waitForSelector(".phx-connected #instructions-input")

    await page.goto(await page.evaluate(() => location.origin + "/agents"))
    await page.locator(".phx-connected #agent-row-triage-pm").click()
    await edit()
    await answerBack("confirm", false)
    await discard()
    await replaceOutside()
    await page.goBack()
    await page.waitForSelector(".phx-connected #agent-row-triage-pm")
    check(await forward.isDisabled(), "cancelled LiveView Back cannot authorize an external visit")
    await page.locator("#nav-home").click()
    await at("/")

    // Cross a document boundary, then a LiveView boundary in both directions.
    await page.evaluate(() => location.assign("/projects"))
    await at("/projects")
    await page.locator("#nav-workers").click()
    await at("/workers")
    await back.click()
    await at("/projects")
    await back.click()
    await at("/")
    await forward.click()
    await at("/projects")
    await forward.click()
    await at("/workers")
    check(await forward.isDisabled(), "Workers is the final visit")
  }

  await page.route(outside, respond)
  try {
    await checkDocuments(page)
  } finally {
    await page.unroute(outside, respond)
  }

  const fallback = await page.context().newPage()
  try {
    await fallback.addInitScript(() => {
      Object.defineProperty(window, "navigation", {value: undefined, configurable: true})
      window.webkit = {messageHandlers: {onticMenu: {postMessage: state => window.menuState = state}}}
    })
    await fallback.route(outside, respond)
    await fallback.goto(await page.evaluate(() => location.origin + "/"))
    await controls(fallback).at("/")
    check(await fallback.evaluate(() => window.navigation === undefined), "Navigation API disabled")
    await fallback.waitForFunction(() => window.menuState?.mounted && !menuState.canBack && !menuState.canForward)
    await checkDocuments(fallback)
    await fallback.waitForFunction(() => window.menuState?.canBack && !menuState.canForward)
    await fallback.evaluate(() => {
      const host = document.body.appendChild(document.createElement("div"))
      host.id = "menu-editor"
      const root = host.attachShadow({mode: "open"})
      const rich = document.createElement("div")
      rich.contentEditable = "true"
      root.append(document.createElement("button"), document.createElement("input"), rich)
      root.querySelector("button").focus()
    })
    const editor = fallback.locator("#menu-editor")
    await fallback.waitForFunction(() => window.menuState.canBack)
    await editor.locator("div").focus()
    await fallback.waitForFunction(() => !window.menuState.canBack)
    await editor.locator("input").focus()
    await fallback.waitForFunction(() => window.menuState.canBack)
    await editor.locator("div").focus()
    await fallback.waitForFunction(() => !window.menuState.canBack)
    await editor.evaluate(el => el.remove())
    await fallback.waitForFunction(() => window.menuState.canBack)
  } finally {
    await fallback.close()
  }

  await page.locator("#nav-home").click()
  await at("/")
  await page.evaluate(() => location.assign("/projects/triage"))
  await selected("overview")
  await page.locator("#tab-handover").evaluate(link => link.dataset.phxLinkState = "replace")
  await openTab("handover")
  await back.click()
  await at("/")
  await forward.click()
  await selected("handover")

  for (const broken of ["json", "empty"]) {
    await page.evaluate(kind => {
      const value = kind === "json" ? "{" : JSON.stringify(["", history.state.onticVisit, ""])
      sessionStorage.setItem("ontic:history", value)
    }, broken)
    await page.reload()
    await selected("handover")
    check(await back.isDisabled() && await forward.isDisabled(), "invalid storage: " + broken)
  }

  await page.evaluate(() => {
    const write = Storage.prototype.setItem
    Storage.prototype.setItem = function (...args) {
      if (this === sessionStorage) throw new DOMException("Storage full", "QuotaExceededError")
      return write.apply(this, args)
    }
  })
  try {
    await openTab("overview")
    await back.click()
    await selected("handover")
    await forward.click()
    await selected("overview")
  } finally {
    await page.reload()
  }
  // Fill the native history last. At its limit a new push no longer grows history.length.
  await selected("overview")
  for (let i = 1; i <= 51; i++) {
    // LiveView writes twice per patch. Respect WebKit's 100 writes per 10s.
    if ((i === 15 || i === 45) && page.context().browser()?.browserType().name() === "webkit") {
      await page.waitForTimeout(10000)
    }
    await openTab(i % 2 ? "handover" : "overview")
  }
  await page.reload()
  await selected("handover")
  await page.evaluate(() => history.go(-49))
  await selected("overview")
  check(await back.isDisabled(), "oldest retained entry")
  // The phone has no history row: each page's bar names where Back goes.
  await page.setViewportSize({width: 390, height: 844})
  check(!await page.locator("#phone-history").count(), "phone history row")
  check(await page.locator("#page-bar #page-back[href='/projects']").isVisible(), "phone Back to Projects")
  await page.setViewportSize({width: 1440, height: 900})
  return "history passed"
}
