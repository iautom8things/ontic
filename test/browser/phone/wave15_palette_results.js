// What the palette marks and runs (ontic.web.shell.req.palette_streaming,
// palette_ranking): the row marked for a query never changes while results
// land, Enter runs it, an action they name leads, a name shows within 100 ms,
// and the actions act on the page below. Prints how long the first row and
// the server's names took.
async page => {
  const storageState = await page.context().storageState()
  const proof = await page.evaluate(() => window.__onticProofDir)
  const origin = new URL(page.url()).origin
  const check = (ok, why) => { if (!ok) throw Error(why) }
  for (const width of [1440, 390]) {
    const phone = width === 390
    const tab = await page.context().browser().newPage({storageState, reducedMotion: "reduce",
      hasTouch: phone, isMobile: phone, viewport: {width, height: phone ? 844 : 900}})
    tab.setDefaultTimeout(8000)
    const el = selector => tab.locator(selector)
    const shot = name => tab.screenshot({path: proof + "/results-" + name + "-" + width + ".png"})
    const open = async () => {
      await tab.keyboard.press("ControlOrMeta+k")
      await tab.waitForFunction(() => document.activeElement?.id === "palette-query")
    }
    // Types in one go and watches the mark on every frame until all is in.
    const type = query => tab.evaluate(async query => {
      const field = document.getElementById("palette-query"), content = document.getElementById("palette-content")
      const marked = () => content.querySelector("[data-palette-row][aria-selected=true]")
      const start = performance.now()
      field.value = query
      field.dispatchEvent(new Event("input", {bubbles: true}))
      const seen = [], times = {}
      for (let done = 0; done < 5 && performance.now() - start < 8000;) {
        const row = marked()
        if (row) {
          times.first ??= Math.round(performance.now() - start)
          const key = row.dataset.key || row.id
          if (seen.at(-1) !== key) seen.push(key)
        }
        const synced = content.dataset.query === query.trim()
        if (synced && content.dataset.named) times.names ??= Math.round(performance.now() - start)
        done = synced && content.dataset.named && !document.getElementById("palette-searching") ? done + 1 : 0
        await new Promise(requestAnimationFrame)
      }
      return {seen, ...times, label: marked()?.dataset.label, top: content.paletteRows()[0]?.dataset.label}
    }, query)
    try {
      await tab.goto(origin + "/chat/triage-pm")
      await el(".phx-connected #composer-input").waitFor()
      await el("#loading-history").waitFor({state: "detached"})
      await open()
      await shot("empty")
      for (const query of ["Triage PM", "triage", "annotate", "import", "find", "release", "ont-ab12", "batch"]) {
        const got = await type(query)
        console.log(width + " " + query.padEnd(10) + " first " + got.first + " ms, names " + got.names + " ms, " + got.label)
        check(got.seen.length === 1, query + " moved the mark: " + got.seen.join(" then "))
        // What no place, action or rail row names waits for the server.
        check(got.first < (["ont-ab12", "batch"].includes(query) ? 500 : 100), query + " took " + got.first + " ms")
        if (query === "Triage PM") check(got.top === "Triage PM", "The exact name is not first but " + got.top)
        await shot(query.replace(/\W/g, "-"))
      }
      // A sign-off shows for its own words only, and choosing it decides nothing.
      const review = () => el("[data-request]").filter({visible: true}).count()
      for (const query of ["zebra crossing", ""]) {
        await type(query)
        check(!await review(), "A sign-off is listed for '" + query + "'")
      }
      await type("old-batches")
      check(await review() === 1, "A word of its command does not find a request")
      const approve = await type("approve")
      check(await review() > 1, "Not every request is listed")
      check(await review() && approve.label === undefined, "Approve does not find the sign-off, or marks it")
      check(!await el("#palette-no-results").isVisible(), "No matches stands under a match")
      await shot("approve")
      await tab.keyboard.press("ArrowDown")
      await tab.keyboard.press("Enter")
      await tab.waitForURL(url => url.pathname === "/" && (url.search.includes("item=") || url.hash.startsWith("#object-")))
      await tab.waitForTimeout(500)
      await shot("review")
      check(!await el("#toast-info", {hasText: "Approved"}).count(), "The search approved a call")
      await tab.goto(origin + "/chat/triage-pm")
      await el(".phx-connected #composer-input").waitFor()
      await el("#loading-history").waitFor({state: "detached"})
      await open()

      check((await type("annotate")).label === "Annotate page", "Annotate page is not marked")
      await tab.keyboard.press("Enter")
      await el("#annotator[data-state=open]").waitFor()
      await tab.keyboard.press("Escape")
      await el("#annotator").waitFor({state: "hidden"})
      await tab.waitForTimeout(300)

      // Enter in the same moment as the last letter runs what is marked then.
      await open()
      const ran = await tab.evaluate(() => {
        const field = document.getElementById("palette-query")
        field.value = "jump to"
        field.dispatchEvent(new Event("input", {bubbles: true}))
        const label = document.querySelector("#palette-content [aria-selected=true]")?.dataset.label
        field.dispatchEvent(new KeyboardEvent("keydown", {key: "Enter", bubbles: true, cancelable: true}))
        return label
      })
      check(ran === "Jump to a message", "Marked " + ran)
      await el("#turn-index[data-state=open]").waitFor()
      await shot("jump")
      await tab.keyboard.press("Escape")
      await tab.waitForTimeout(300)
      for (const [query, wait] of [["find in", "#thread-find-input"], ["answer", "#shell-quick-act-sheet[data-state=open]"]]) {
        await open()
        await type(query)
        await tab.keyboard.press("Enter")
        await el(wait).waitFor()
        await shot(query.replace(/\W/g, "-"))
        await tab.keyboard.press("Escape")
        await tab.waitForTimeout(400)
      }
      if (!phone) {
        await open()
        await type("show only sparebox")
        await tab.keyboard.press("Enter")
        await el("#rail-machines [phx-value-name=sparebox][aria-pressed=true], #rail-machines [phx-value-name=sparebox][aria-current]").first().waitFor()
        await shot("machine")
      }
      await open()
      await type("new thread here")
      await tab.keyboard.press("Enter")
      await tab.waitForURL(url => url.pathname.startsWith("/chat/") && url.pathname !== "/chat/triage-pm")
    } catch (error) {
      await shot("stuck")
      throw Error(width + " " + error.message)
    } finally { await tab.close() }
  }
}
