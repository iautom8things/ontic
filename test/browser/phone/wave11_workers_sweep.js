async page => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const storageState = await page.context().storageState()
  const check = (ok, why) => { if (!ok) throw Error(why) }
  for (const width of [390, 1440]) for (const colorScheme of ["light", "dark"]) {
    const phone = width === 390
    const tab = await page.context().browser().newPage({
      storageState, viewport: {width, height: 844}, colorScheme,
      isMobile: phone, hasTouch: phone, reducedMotion: "reduce"
    })
    tab.setDefaultTimeout(9000)
    const find = sel => tab.locator(sel)
    const setup = name => find("#worker-setup-" + name)
    // The repo picker opens a sheet on the phone and a menu on the desk.
    const repos = () => setup(phone ? "repo-sheet" : "repo-menu")
    const goto = async path => {
      await tab.goto(new URL(path, page.url()).href)
      await find(".phx-connected").waitFor()
    }
    const shot = async name => {
      check(await tab.evaluate(() => [document.documentElement, document.querySelector("#main"),
        document.querySelector("#worker-setup-sheet"), document.querySelector("#worker-setup-form")]
        .every(el => !el || el.scrollWidth <= el.clientWidth)), name + " overflow")
      await tab.screenshot({path: proof + "/wave11-" + name + "-" + width + "-" + colorScheme + ".png"})
    }
    // On the phone Start a worker is the bar's add action; the desk keeps
    // its button (docs/design/STYLE.md, Phone rows).
    const open = async () => {
      await find(".phx-connected " + (phone ? "#start-worker-bar" : "#start-worker")).click()
      await setup("form").waitFor()
    }
    // The sheet steps back in history as it closes, and that step would stop the next page.
    const closed = async () => {
      await setup("sheet").waitFor({state: "detached"})
      await tab.waitForFunction(() => !history.state?.onticSheet)
    }
    const title = "Check the import"
    const brief = "Check the dates against the original file. ".repeat(110) + "Report."
    const restored = async () => {
      await open()
      await setup("brief").waitFor()
      check(await setup("brief").inputValue() === brief && await setup("title").inputValue() === title &&
        await find("input[name=repo]:checked").inputValue() === "octocat/ontic", "Incomplete draft")
    }
    try {
      await goto("/workers?project=triage")
      await find("#workers-stats-stuck").waitFor()
      check(await find("#workers-stats").evaluate(row => {
        const boxes = Array.from(row.children, el => el.getBoundingClientRect())
        return boxes.length >= 3 && boxes.every(box => box.top === boxes[0].top && box.right <= row.getBoundingClientRect().right)
      }), "Status filters do not fit")
      check(await find("#page-head h1").evaluate(h => h.offsetHeight <= parseFloat(getComputedStyle(h).lineHeight) + 1), "Title wraps")
      await shot("workers-chips")
      await open()
      await shot("setup-empty")
      await setup("mode-prompt").click()
      await setup("repo-button").click()
      // On the phone the repo picker's sheet, inside the setup sheet, still
      // sits on the screen's bottom edge.
      if (phone) {
        await tab.waitForFunction(() => document.querySelector("#worker-setup-repo-sheet")?.dataset.state === "open")
        check(await repos().evaluate(s => {
          const box = s.getBoundingClientRect()
          return box.top >= 0 && Math.abs(box.bottom - innerHeight) <= 1
        }), "The repo sheet left the screen's bottom edge")
        await shot("setup-repo-sheet")
      }
      await repos().locator('[data-value="octocat/ontic"]').click()
      await setup("title").fill(title)
      await setup("brief").fill(brief)
      if (phone) await tab.evaluate(() => {
        Object.defineProperty(visualViewport, "height", {configurable: true, value: 460})
        visualViewport.dispatchEvent(new Event("resize"))
      })
      await tab.waitForFunction(() => document.querySelector("#worker-setup-start").getBoundingClientRect().bottom <=
        visualViewport.height + visualViewport.offsetTop)
      check(await setup("form").evaluate(form => {
        const header = form.previousElementSibling
        const start = document.querySelector("#worker-setup-start")
        const top = node => node.getBoundingClientRect().top
        const before = [top(header), top(start)]
        form.scrollTop = form.scrollHeight
        const ok = form.scrollTop > 0 && before[0] === top(header) && before[1] === top(start) &&
          top(header) >= visualViewport.offsetTop && start.offsetHeight >= 44 &&
          document.elementFromPoint(start.getBoundingClientRect().left + 10, top(start) + 10)?.closest("button") === start
        form.scrollTop = document.querySelector("#worker-setup-brief").getBoundingClientRect().top - top(form) + form.scrollTop - 40
        return ok
      }), "Unpinned controls or small Start")
      await shot("setup-keyboard")
      if (phone) {
        await tab.evaluate(() => {
          delete visualViewport.height
          visualViewport.dispatchEvent(new Event("resize"))
        })
        const grab = await find("#worker-setup-sheet > [data-sheet-grab]").boundingBox()
        await tab.mouse.move(180, grab.y + 20)
        await tab.mouse.down()
        await tab.mouse.move(180, 780, {steps: 8})
        await tab.mouse.up()
        await closed()
        await restored()
      }
      await tab.keyboard.press("Escape")
      await closed()
      await restored()
      await setup("cancel").click()
      await closed()
      await goto("/workers?project=garden")
      await open()
      await setup("mode-prompt").click()
      check(await setup("brief").inputValue() === "" && await setup("title").inputValue() === "", "Project leak")
      await goto("/workers?project=triage")
      if (!phone) {
        const focus = async domain => {
          const selector = "#domain-switch-" + domain
          await find(selector).click()
          await find(selector + "[aria-checked=true]").waitFor()
        }
        await restored()
        const other = await page.context().browser().newPage({storageState, viewport: {width, height: 844}})
        try {
          await other.goto(tab.url())
          await other.locator(".phx-connected #domain-switch-personal").click()
          await closed()
          await find("#domain-switch-personal[aria-checked=true]").waitFor()
        } finally {
          await other.close()
        }
        await open()
        await setup("mode-prompt").click()
        check(await setup("brief").inputValue() === "", "Domain leak")
        await setup("brief").fill("Personal only")
        await setup("cancel").click()
        await closed()
        await focus("all")
      }
      await restored()
      await tab.reload()
      await restored()
      await shot("setup-restored")
      await setup("clear").click()
      await setup("ticket").waitFor()
      const key = await find("#worker-setup").getAttribute("data-draft-key")
      const cleared = () => tab.evaluate(key => sessionStorage.getItem(key) === null, key)
      check(await cleared(), "Clear retained storage")
      await setup("mode-prompt").click()
      check(await setup("brief").inputValue() === "", "Clear retained brief")
      await setup("title").fill(title)
      await setup("start").click()
      await tab.getByText("Write the brief first.").first().waitFor()
      check(!await cleared(), "Rejected submission erased draft")
      await setup("repo-button").click()
      await repos().locator('[data-value="octocat/ontic"]').click()
      await setup("brief").fill("Review the import.")
      await setup("start").click()
      await closed()
      check(await cleared(), "Successful start retained the draft")
      await goto("/usage")
      await find("#usage-closest-title").waitFor()
      check(await find("#usage-closest").evaluate(el => el.getBoundingClientRect().top -
        document.querySelector("#usage-menus").previousElementSibling.getBoundingClientRect().bottom >= 16), "Usage spacing")
      await find("#usage-closest").evaluate(el => el.scrollIntoView({block: "center"}))
      await shot("usage")
      if (phone) {
        await find("#tab-more").click()
        await find("#more-rings a [data-account]").first().waitFor()
        check(await find("#more-rings a [data-account]").evaluateAll(labels =>
          new Set(labels.map(el => el.innerText)).size >= 2 && labels.every(el => el.offsetWidth > 0)), "Missing profile")
        await shot("more")
      }
      await goto("/")
      const card = find("#object-peer-sparebox--card-c1")
      await card.waitFor()
      check(await find('[id$="ask-h-31-tray"]').first().innerText().then(text => text.includes("git status")),
        "Approval is missing the command")
      await card.evaluate(el => el.scrollIntoView({block: "center"}))
      await shot("hold-code")
      check(await card.locator("code").evaluate(code => {
        if (getComputedStyle(code).whiteSpace !== "pre") return false
        const text = code.textContent
        code.textContent = text.repeat(8)
        code.scrollLeft = 60
        const ok = code.scrollLeft > 0 && document.documentElement.scrollWidth <= innerWidth
        code.textContent = text
        return ok
      }), "SQL broke or overflowed")
      if (phone) await goto("/threads")
      const peer = 'a[id^="peer-thread-"][id$="--triage-pm"]'
      await find(peer).evaluate(row => localStorage.setItem("ontic:draft:peer:" + row.id.slice("peer-thread-".length), JSON.stringify({text: "Notes"})))
      await tab.evaluate(() => localStorage.setItem("ontic:running", "open"))
      await tab.reload()
      await find(peer + " [data-draft]").waitFor()
      check(await find(peer + " [data-instance] > span:last-child").evaluate(el => el.scrollWidth <= el.clientWidth), "Machine clipped")
      check(await find("[data-meta] [data-word]").evaluateAll(fields =>
        fields.every(el => {
          return el.clientWidth <= 1 || el.scrollWidth <= el.clientWidth || getComputedStyle(el).textOverflow === "ellipsis"
        })), "Rail clips a status")
      await shot("rail")
    } catch (error) {
      await tab.screenshot({path: proof + "/wave11-failure.png"})
      throw error
    } finally {
      await tab.close()
    }
  }
}
