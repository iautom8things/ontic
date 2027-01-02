// The wizard at /projects/new and its folder picker (ontic.web.project.req.new_project,
// ontic.web.project.req.folder_picker): nothing scrolls sideways, the button that goes on stays in
// view, and each target on the phone takes a finger.
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState()
  await act("seed-new-project")
  for (const [width, height, look] of [[1440, 900, "dark"], [1440, 900, "light"], [1966, 1110, "dark"], [390, 844, "dark"], [390, 844, "light"], [320, 700, "dark"]]) {
    const phone = width < 760, at = width + "-" + look
    const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
    const context = await page.context().browser().newContext({storageState, viewport: {width, height}, colorScheme: look,
      hasTouch: phone, isMobile: phone, deviceScaleFactor: 2, reducedMotion: "reduce"})
    const tab = await context.newPage()
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push(at + " page error: " + e.message.slice(0, 200)))
    const el = selector => tab.locator(selector).first()
    const press = selector => phone ? el(selector).tap() : el(selector).click()

    // What every step and the folder picker owe at this size.
    const look_at = async (name, root, go) => {
      await tab.waitForTimeout(500)
      await tab.screenshot({path: proof + "/new-project-" + name + "-" + at + ".png"})
      const wrong = await tab.evaluate(([root, go, phone]) => {
        const out = [], page = document.documentElement, box = document.querySelector(root)
        if (page.scrollWidth > page.clientWidth) out.push("the page scrolls sideways by " + (page.scrollWidth - page.clientWidth))
        const main = document.querySelector("#main")
        if (main.scrollWidth > main.clientWidth) out.push("#main scrolls sideways by " + (main.scrollWidth - main.clientWidth))
        // A step goes from edge to edge on the phone.
        const edge = phone ? {left: 0, right: innerWidth} : box.getBoundingClientRect()
        const seen = e => e.checkVisibility({visibilityProperty: true, opacityProperty: true}) && e.getBoundingClientRect().width > 1
        for (const e of box.querySelectorAll("*")) {
          const r = e.getBoundingClientRect()
          if (!seen(e) || (r.left >= edge.left - 1 && r.right <= edge.right + 1)) continue
          let p = e.parentElement
          while (p && p !== box && !["auto", "scroll", "hidden", "clip"].includes(getComputedStyle(p).overflowX)) p = p.parentElement
          if (p === box) out.push((e.id || e.tagName + " " + e.textContent.trim().slice(0, 20)) + " reaches past " + root)
        }
        const on = document.querySelector(go), r = on.getBoundingClientRect()
        if (r.top < 0 || r.bottom > innerHeight) out.push(go + " is out of view at " + Math.round(r.bottom) + " of " + innerHeight)
        const top = document.elementFromPoint(r.x + r.width / 2, r.y + r.height / 2)
        if (!on.disabled && !on.contains(top)) out.push(go + " lies under " + (top && (top.id || top.className)))
        if (phone) for (const e of box.querySelectorAll("button, a[href], label, select, input:not([type=radio], [type=checkbox], [type=hidden]), textarea")) {
          if (!seen(e) || (e.tagName === "LABEL" && e.htmlFor && !e.querySelector("input"))) continue
          const r = e.getBoundingClientRect(), ring = getComputedStyle(e, "::after")
          const more = ring.content !== "none" && ring.position === "absolute" ? -(parseFloat(ring.top) + parseFloat(ring.bottom)) || 0 : 0
          const wraps = e.closest("label")
          const tall = Math.max(r.height + Math.max(more, 0), wraps ? wraps.getBoundingClientRect().height : 0)
          if (tall < 43.5) out.push((e.id || e.textContent.trim().slice(0, 24)) + " is " + Math.round(tall) + " px tall")
        }
        return [...new Set(out)].slice(0, 12)
      }, [root, go, phone])
      if (wrong.length) misses.push(at + " " + name + ": " + wrong.join(", "))
    }
    const step = (name) => look_at(name, "#wizard", "#wizard-next")
    const on = async n => {
      await el("#wizard-next:not([disabled])").waitFor()
      await press("#wizard-next")
      await el("#wizard-body-" + n).waitFor()
    }

    try {
      await tab.goto(new URL("/projects/new", page.url()).href)
      await el(".phx-connected #wizard-repos label").waitFor()
      want(await el("#wizard-next").isDisabled(), "goes on with nothing picked")
      await step("1-source")

      // A personal repo cannot start a work project.
      await press("#wizard-repos label:has-text('wren-notes')")
      await on(2)
      await press("#wizard-domain-work")
      await el("#wizard-domain-refusal").waitFor()
      want(await el("#wizard-next").isDisabled(), "goes on with a refused domain")
      await step("2-refused")
      await press("#wizard-domain-personal")
      await el("#wizard-domain-refusal").waitFor({state: "detached"})
      await press("#wizard-back")
      await el("#wizard-body-1").waitFor()

      // The folder picker: down, a new folder, and the choice.
      await press("#wizard-mode-new")
      await press("#wizard-browse-parent")
      await el("#folder-list [id^=folder-row-]").waitFor()
      const into = async name => {
        const row = "#folder-list [data-path$='/" + name + "']"
        if (phone) await el(row + " button").tap(); else await el(row).dblclick()
        await el("#folder-crumbs [aria-current=location]:has-text('" + name + "')").waitFor()
      }
      // It starts beside the repo that was worked in last.
      await press("#folder-up")
      await el("#folder-list [data-path$='/dev/own']").waitFor()
      await into("own")
      want(await el("#folder-crumbs [aria-current=location]").evaluate(e => {
        const at = e.getBoundingClientRect(), all = e.parentElement.getBoundingClientRect()
        return at.left >= all.left - 1 && at.right <= all.right + 1
      }), "the crumbs hide the folder one is in")
      await look_at("picker", "#folder-sheet", "#folder-choose")
      await press("#folder-new")
      const made = "clay-" + at
      await el("#folder-name").fill(made)
      await look_at("picker-new", "#folder-sheet", "#folder-choose")
      await press("#folder-make-button")
      await el("#folder-list [data-path$='/" + made + "'][aria-selected=true]").waitFor()
      await look_at("picker-made", "#folder-sheet", "#folder-choose")
      await press("#folder-choose")
      await el("#folder-sheet").waitFor({state: "detached"})
      await el("#wizard-folder").fill("glaze-tests")
      await el("#wizard-creates:has-text('glaze-tests')").waitFor()
      await step("1-new-folder")

      // A work repo that one machine has and another would clone.
      await press("#wizard-mode-existing")
      await press("#wizard-repos label:has-text('loom-cli')")
      await el("#wizard-says").waitFor()
      await step("1-picked")
      await on(2)
      want(await el("#wizard-domain-work input").isChecked(), "a work repo did not pick Work")
      await step("2-identity")
      await press("#wizard-more summary, #wizard-more button")
      await step("2-more")
      await on(3)
      await el("#wizard-tick-sparebox[aria-checked=true]").waitFor()
      await el("#wizard-tick-boathouse[aria-checked=false]").waitFor()
      await step("3-team")

      // Without a folder it is made here and opens.
      await press("#wizard-step-1")
      await press("#wizard-mode-none")
      await on(2)
      await el("#wizard-name").fill("Clay " + at)
      await press("#wizard-domain-personal")
      await on(3)
      await press("#wizard-pm-none")
      await el("#wizard-next:not([disabled])").waitFor()
      await press("#wizard-next")
      await tab.waitForURL("**/projects/clay-" + at)
    } catch (e) {
      misses.push(at + " " + e.message.split("\n").slice(0, 3).join(" "))
      await tab.screenshot({path: proof + "/new-project-miss-" + at + ".png"}).catch(() => {})
    } finally { await context.close() }
  }
  await act("drop-new-project")
  if (misses.length) throw Error(misses.join(" | "))
}
