// Signed-in triage fixture with quota readings, a three-ticket chain and two turns with two scrollable routine calls each.
// deleteWave7Dependency removes the middle ticket from the isolated fixture.
// A lane may expose finishWave7Turn in the page to publish another completed turn during the test.
async page => {
  const check = (ok, why) => { if (!ok) throw Error(why) }
  const frame = () => page.evaluate(() => new Promise(resolve =>
    requestAnimationFrame(() => requestAnimationFrame(() => resolve()))))
  const el = selector => page.locator(selector)
  const escape = () => page.keyboard.press("Escape")
  const off = selector => el(selector).waitFor({state: "hidden"})
  const click = selector => el(selector).click()
  const thread = page.url()
  // A thread opens at the place they read. Scrolled down to its end, it follows.
  const toEnd = async () => {
    await page.mouse.move(page.viewportSize().width / 2, 400)
    await page.mouse.wheel(0, 9000)
    await page.waitForFunction(() => {
      const s = document.querySelector("#main")
      return s.scrollHeight - s.scrollTop - s.clientHeight <= 1
    })
  }
  const results = []
  for (const width of [390, 1440]) {
    const phone = width === 390
    await page.setViewportSize({width, height: 844})
    const shots = async name => {
      for (const colorScheme of ["light", "dark"]) {
        await page.emulateMedia({colorScheme})
        await frame()
        check(await page.evaluate(() => [...document.querySelectorAll(".o-sheet[data-state=open]")].every(d =>
          d.scrollWidth <= d.clientWidth && d.getBoundingClientRect().right <= innerWidth + 1)), name + " overflow")
        await page.screenshot({path: "wave7-" + name + "-" + width + "-" + colorScheme + ".png"})
      }
    }
    await page.goto(thread)
    await el(".phx-connected #entries [data-ticket]").last().waitFor()
    await toEnd()
    // The phone's ring is thread More's Usage row.
    if (phone) {
      await click("#thread-more-toggle")
      await el("#thread-more[data-state=open]").waitFor()
    }
    const ring = el(phone ? "#thread-more #usage-rings button" : "#toolbar-rings button").first()
    await ring.waitFor()
    const active = await el("#usage-rings button").getAttribute("phx-value-profile")
    if (!phone) {
      check(await ring.getAttribute("phx-value-profile") === active, "Wrong leading profile")
      check(await ring.evaluate(b => b.ariaCurrent === "true" && parseFloat(getComputedStyle(b, "::before").width) >= 2), "Missing ink bar")
    }
    const sizes = await el("#toolbar-rings text:visible, #usage-rings text:visible").evaluateAll(labels =>
      labels.map(label => {
        const box = label.getBoundingClientRect()
        const svg = label.ownerSVGElement
        for (const path of svg.querySelectorAll("path")) {
          const transform = path.getScreenCTM().inverse()
          for (let x = box.left; x <= box.right; x++)
            for (let y = box.top; y <= box.bottom; y++) {
              const p = new DOMPoint(x, y).matrixTransform(transform)
              if (path.isPointInStroke(p) || (path.hasAttribute("fill") && path.isPointInFill(p)))
                throw Error(label.textContent + " touches a track")
            }
        }
        return box.height
      }))
    check(sizes.length && Math.min(...sizes) >= 9, "Small labels " + sizes)
    // The outer label, the inner label and the mark stack at noon, clear of each other and of
    // the inner track. A label's own box has the font's room in it, so this reads its ink.
    const crowded = await el("#toolbar-rings span:has(> svg text):visible, #usage-rings span:has(> svg text):visible").evaluateAll(rings =>
      rings.flatMap(ring => {
        const logo = ring.querySelector("svg[data-harness]").getBoundingClientRect()
        const pen = document.createElement("canvas").getContext("2d")
        const boxes = [...ring.querySelectorAll("text")].map(label => {
          const css = getComputedStyle(label)
          pen.font = css.fontWeight + " " + css.fontSize + " " + css.fontFamily
          pen.textAlign = "center"
          const name = label.textContent.trim()
          const ink = pen.measureText(name)
          const matrix = label.getScreenCTM()
          const at = new DOMPoint(label.x.baseVal[0].value, label.y.baseVal[0].value).matrixTransform(matrix)
          return {name,
            left: at.x - ink.actualBoundingBoxLeft * matrix.a, right: at.x + ink.actualBoundingBoxRight * matrix.a,
            top: at.y - ink.actualBoundingBoxAscent * matrix.d, bottom: at.y + ink.actualBoundingBoxDescent * matrix.d}
        }).sort((a, b) => a.top - b.top)
        const stack = [...boxes, {name: "mark", left: logo.left, right: logo.right, top: logo.top, bottom: logo.bottom}]
        const faults = stack.slice(1).filter((box, i) => box.top - stack[i].bottom < 1)
          .map(box => box.name + " sits on what is above it")
        if (logo.width < 10) faults.push("mark under 10 px")
        for (const path of ring.querySelectorAll("[data-window='5h'] path")) {
          const inverse = path.getScreenCTM().inverse()
          for (let x = logo.left; x <= logo.right; x += 0.5)
            for (let y = logo.top; y <= logo.bottom; y += 0.5)
              if (path.isPointInStroke(new DOMPoint(x, y).matrixTransform(inverse))) {
                faults.push("mark touches the inner track")
                x = y = Infinity
              }
        }
        return faults
      }))
    check(!crowded.length, "Crowded ring: " + crowded.join(", "))
    await ring.focus()
    check(/\d+[hd] \d+% used/.test(await ring.getAttribute("title")) &&
      await ring.getAttribute("title") === await ring.getAttribute("aria-label"), "Missing percentage")
    await ring.click()
    const picked = el("#profile-" + active + "[aria-current=true]")
    await picked.locator("svg[data-harness]").waitFor()
    await picked.locator("[role=meter] [data-mark]").first().waitFor()
    check(!await el("#thread-more[data-state=open]").count(), "More stayed open over Usage")
    check(!await el("#thread-inspector [data-window]").count(), "Repeated rings")
    check(await picked.evaluate(e => parseFloat(getComputedStyle(e, "::before").width) >= 2), "Missing profile ink bar")
    const title = await el("#inspector-title").evaluate(e => getComputedStyle(e).fontSize)
    check(await el("#inspector-tabs button").evaluateAll(bs => bs.every(b =>
      getComputedStyle(b).paddingInlineStart === "10px" && getComputedStyle(b).paddingInlineEnd === "10px")), "Segment padding")
    await click("#usage-domain-all")
    await el("#thread-inspector svg[data-harness=grok]").waitFor()
    for (const brand of ["claude", "codex", "antigravity", "grok"]) {
      const mark = el("#thread-inspector h3 svg[data-harness=" + brand + "]").first()
      check(await mark.evaluate(svg => getComputedStyle(svg).color !== getComputedStyle(svg.parentElement).color), "Missing " + brand + " color")
    }
    check(await el("#thread-inspector section").evaluateAll(rows => rows.every(r => r.scrollWidth <= r.clientWidth)), "Profile overflow")
    await shots("inspector")
    if (!phone) {
      await page.setViewportSize({width, height: 440})
      const grok = "#toolbar-rings button[id^=toolbar-ring-grok-]"
      const profile = el("#profile-" + await el(grok).getAttribute("phx-value-profile"))
      for (const tap of [1, 2]) {
        check(await profile.evaluate(row => {
          const pane = row.parentElement
          pane.scrollTop = 0
          return row.getBoundingClientRect().top >= pane.getBoundingClientRect().bottom
        }), "Grok must start offscreen on tap " + tap)
        await click(grok)
        await page.waitForFunction(() => {
          const row = document.querySelector("#thread-inspector section[aria-current=true]")
          if (!row?.querySelector("[data-harness=grok]")) return false
          const box = row.getBoundingClientRect()
          const pane = row.parentElement.getBoundingClientRect()
          return box.top >= pane.top - 1 && box.bottom <= pane.bottom + 1
        })
      }
      // Grow the live thread while Usage is open. Following should still take us to the end.
      const before = await el("#main").evaluate(main => main.scrollHeight)
      await el("#entries").evaluate(entries => {
        entries.append(Object.assign(document.createElement("div"), {id: "follow-probe", className: "h-40"}))
      })
      await page.waitForFunction(before => {
        const main = document.querySelector("#main")
        return main.scrollHeight > before && main.scrollHeight - main.scrollTop - main.clientHeight <= 1
      }, before)
      await el("#follow-probe").evaluate(node => node.remove())
      await page.setViewportSize({width, height: 844})
    }
    await click("#usage-domain-auto")
    await escape()
    await off("#thread-inspector")
    await page.keyboard.press("ControlOrMeta+b")
    check(await el("#bw-quick-title").evaluate(e => getComputedStyle(e).fontSize) === title, "Tickets title")
    await shots("tickets")
    await click("#bwq-close")
    await off("#bw-quick-drawer")

    await el("#entries button[data-ticket]").last().click()
    const body = el("#ticket-drawer-body")
    const open = el("#ticket-drawer-open")
    await open.waitFor()
    const original = await open.getAttribute("href")
    const pinned = async () => {
      check(await open.evaluate(b => {
        const r = b.getBoundingClientRect()
        return r.bottom <= innerHeight && b.contains(document.elementFromPoint(r.x + r.width/2, r.y + r.height/2))
      }), "Hidden footer")
    }
    check(await body.evaluate(b => b.scrollHeight > b.clientHeight), "Need a long ticket")
    check(await el("#ticket-metadata").evaluate(e => {
      const styles = [e, ...e.querySelectorAll("span,b")].map(n => getComputedStyle(n))
      return ["fontSize", "fontWeight"].every(k => new Set(styles.map(s => s[k])).size <= 2)
    }), "Ticket type scale")
    await pinned()
    await shots("ticket")
    for (const back of ["button", "escape"]) {
      const dependency = body.locator("button[data-ticket]").first()
      await dependency.scrollIntoViewIfNeeded()
      const y = await body.evaluate(b => b.scrollTop)
      await dependency.click()
      await el("#ticket-drawer-back").waitFor()
      await open.waitFor()
      check(await open.getAttribute("href") !== original, "Dependency did not open")
      if (back === "button") await click("#ticket-drawer-back")
      else await escape()
      await el('#ticket-drawer-open[href="' + original + '"]').waitFor()
      await frame()
      check(Math.abs(await body.evaluate(b => b.scrollTop) - y) <= 2, "Back lost scroll")
      await pinned()
      if (phone && back === "button") {
        const grab = await el("#ticket-drawer [data-sheet-grab]").boundingBox()
        await page.mouse.move(180, grab.y + 20)
        await page.mouse.down()
        await page.mouse.move(180, 35, {steps: 8})
        await page.mouse.up()
        await frame()
        check((await el("#ticket-drawer").boundingBox()).height > 700, "Large detent")
        await pinned()
        await shots("ticket-large")
      }
    }
    if (!phone) {
      await body.locator("button[data-ticket]").first().click()
      await el("#ticket-drawer-body[data-depth='1'][data-ready]").waitFor()
      await body.locator("button[data-ticket]").first().click()
      await el("#ticket-drawer-body[data-depth='2'][data-ready]").waitFor()
      await page.evaluate(() => window.deleteWave7Dependency())
      await click("#ticket-drawer-back")
      await el('#ticket-drawer-open[href="' + original + '"]').waitFor()
      await off("#ticket-drawer-back")
    }
    if (phone) {
      // The back gesture steps back from a linked ticket, the next closes
      // the drawer, and the page stays (docs/design/STYLE.md, Phone sheets).
      const at = page.url()
      await body.locator("button[data-ticket]").first().click()
      await el("#ticket-drawer-back").waitFor()
      await page.evaluate(() => history.back())
      await el('#ticket-drawer-open[href="' + original + '"]').waitFor()
      await off("#ticket-drawer-back")
      check(await el("#ticket-drawer").isVisible(), "Back from a linked ticket closed the drawer")
      await page.evaluate(() => history.back())
      await off("#ticket-drawer")
      await frame()
      check(page.url() === at && await el("#thread-header").count() === 1, "Back after a linked ticket left the page")
    } else {
      await escape()
      await off("#ticket-drawer")
    }

    const turns = el("#entries a[id$=-evidence]")
    await turns.nth(-2).click()
    const evidence = el("#evidence-drawer")
    await evidence.waitFor()
    const run = await evidence.getAttribute("data-key")
    if (phone) check(await evidence.evaluate(d =>
      d.getBoundingClientRect().top > document.querySelector("#thread-header").getBoundingClientRect().bottom), "Evidence crosses header")
    await el("#latest-evidence").waitFor()
    await el("#cited-facts a[data-chip]").waitFor()
    await shots("sources")
    await click("#citation-context summary")
    await shots("context")
    await click("#citation-context summary")
    await click("#evidence-refs a[href*='file=1']")
    await el("#file-excerpt[data-file]").waitFor()
    await shots("excerpt")
    await escape()
    await el("#copy-details:not([open])").waitFor()
    await escape()
    // The drawer hides at once, but its row links to the close URL until the
    // server answers the close patch. Reopen after that round trip.
    await evidence.waitFor({state: "detached"})
    await turns.nth(-2).click()
    await evidence.waitFor()
    await click("#copy-details summary")
    await shots("copies")
    const group = el("#evidence-work [data-fold]")
    await group.locator("[data-fold-toggle]").evaluate(b => b.click())
    const list = el("#evidence-drawer-body")
    const y = await list.evaluate(b => {
      b.scrollTop = b.scrollHeight
      return b.scrollTop
    })
    check(y > 0, "Need scrollable evidence")
    check(await el("#evidence-drawer-title").evaluate(e => getComputedStyle(e).fontSize) === title, "Evidence title")
    await shots("evidence")
    const roundTrip = async () => {
      await click("#inspector-tabs-usage")
      await el("#thread-inspector").waitFor()
      await click("#inspector-tabs-evidence")
      await evidence.waitFor()
      await frame()
      check(await evidence.getAttribute("data-key") === run, "Selection changed")
    }
    await roundTrip()
    check(await group.getAttribute("data-fold") === "open" && Math.abs(await list.evaluate(b => b.scrollTop) - y) <= 2, "Evidence list lost state")
    await group.locator("a[data-activity-row]").first().click()
    await el("#call-detail-body").waitFor()
    await off("#call-detail-loading")
    await click("#call-detail-show-output")
    await el("#call-detail-raw:visible").waitFor()
    await click("#call-detail-raw-name summary")
    const detailTop = await el("#call-detail-body").evaluate(b => {
      b.scrollTop = 80
      return b.scrollTop
    })
    check(detailTop > 0, "Need scrollable call output")
    const detail = page.url()
    await roundTrip()
    await el("#call-detail-body").waitFor()
    await off("#call-detail-loading")
    await frame()
    check(page.url() === detail, "Detail changed")
    check(await el("#call-detail-raw").isVisible(), "Output collapsed")
    check(await el("#call-detail-raw-name").evaluate(d => d.open), "Raw name collapsed")
    check(Math.abs(await el("#call-detail-body").evaluate(b => b.scrollTop) - detailTop) <= 2, "Detail scroll")
    await escape()
    await list.waitFor()
    await group.locator("a[data-activity-row]").nth(1).click()
    await el("#call-detail-show-output").waitFor()
    await frame()
    check(page.url() !== detail, "Same call selected twice")
    check(await el("#call-detail-body").evaluate(b => b.scrollTop === 0 && b.scrollHeight > b.clientHeight),
      "Second call must be scrollable and start at the top")
    await click("#call-back")
    await list.waitFor()
    await group.locator("a[data-activity-row]").first().click()
    await el("#call-detail-raw:visible").waitFor()
    await frame()
    check(Math.abs(await el("#call-detail-body").evaluate(b => b.scrollTop) - detailTop) <= 2, "First call lost scroll")
    await click("#call-back")
    await list.waitFor()
    await click("#latest-evidence")
    await page.waitForFunction(id => document.querySelector("#evidence-drawer")?.dataset.key !== id, run)
    if (phone && await page.evaluate(() => !!window.finishWave7Turn)) {
      const selected = await evidence.getAttribute("data-key")
      const count = await turns.count()
      await click("#inspector-tabs-usage")
      await page.evaluate(() => window.finishWave7Turn())
      await turns.nth(count).waitFor()
      await click("#inspector-tabs-evidence")
      await el("#latest-evidence").waitFor()
      check(await evidence.getAttribute("data-key") === selected, "New turn replaced selection")
    }
    await escape()
    await off("#evidence-drawer")
    await page.goto(thread)
    await turns.last().waitFor()
    await frame()
    await toEnd()
    await page.evaluate(() => {
      const main = document.querySelector("#main")
      for (const [event, y] of [["touchstart", 100], ["touchmove", 165]]) {
        const touches = [100, 200].map((clientX, identifier) =>
          new Touch({target: main, identifier, clientX, clientY: y}))
        main.dispatchEvent(new TouchEvent(event, {touches, bubbles: true}))
      }
      document.querySelector("#entries").append(Object.assign(document.createElement("div"), {className: "h-40"}))
    })
    await page.waitForFunction(() => {
      const s = document.querySelector("#main")
      return s.scrollHeight - s.scrollTop - s.clientHeight <= 1
    })
    const gap = async n => {
      await el("#main").evaluate((s, n) => {
        s.dispatchEvent(new WheelEvent("wheel", {deltaY:-50}))
        s.scrollTop = s.scrollHeight - 2 * s.clientHeight - n
      }, n)
      await frame()
      // The pill shows 150 ms (PILL_SHOW_DELAY_MS) after the scroll that calls for it and hides at once.
      await page.waitForTimeout(200)
      return el("#thread-return").evaluate(e => !e.inert)
    }
    check(await gap(14) && await gap(-10) && !(await gap(-14)) && !(await gap(10)) && await gap(20), "Pill hysteresis")
    if (phone) check(await el("#thread-return").evaluate(p => {
      // Nothing stands beside the card, so the pill keeps the card's right edge.
      const card = document.getElementById("composer-card").getBoundingClientRect()
      return Math.abs(card.right - p.getBoundingClientRect().right) <= 1
    }), "Pill edge")
    await page.evaluate(() => {
      const row = document.createElement("section")
      row.dataset.status = "pending"
      row.dataset.pill = "Review changes"
      row.innerHTML = "<button>Review changes</button>"
      document.querySelector("#entries").append(row)
    })
    await el("#ask-pill-button").waitFor()
    check(await el("#ask-pill-button .hero-arrow-down-micro:visible, #return-live .hero-arrow-down:visible").count() === 1, "Arrow count")
    await shots("pill")
    await el("#thread-return").evaluate(p => {
      const bar = document.createElement("div")
      bar.id = "pending-approvals"
      bar.style.cssText = "position:fixed;right:0;top:" + p.getBoundingClientRect().top + "px"
      bar.innerHTML = '<button style="height:44px;width:130px">Allow once</button>'
      document.querySelector("#thread").prepend(bar)
    })
    await frame()
    check(await el("#thread-return").evaluate(p => document.querySelector("#pending-approvals button").getBoundingClientRect().top -
      p.getBoundingClientRect().bottom >= 8), "Waiting clearance")

    if (!phone) {
      await el("#toolbar-rings button[aria-current=true]").waitFor()
      await page.evaluate(() => {
        const link = document.createElement("a")
        link.href = "/instances/wave7-peer/chat/triage-pm"
        link.dataset.phxLink = "patch"
        link.dataset.phxLinkState = "push"
        document.querySelector("#thread").append(link)
        link.click()
      })
      await el("#thread[data-instance=wave7-peer]").waitFor()
      // Its strip shows that machine's logins, and this one has none to show.
      await el("#toolbar-rings button").first().waitFor({state: "detached"})
    }
    await page.goto(new URL(phone ? "/threads" : "/projects", thread).href)
    if (phone) {
      await click("#tab-more")
      await el("#more-rings a").first().waitFor()
      check(await el("#more-focus p").first().evaluate(e => getComputedStyle(e).fontSize) === title, "More heading")
      await shots("more")
    }
    const link = el(phone ? "#more-rings a" : "#toolbar-rings a[id^=toolbar-ring-]").last()
    await link.waitFor()
    check(await el("#toolbar-rings [aria-current=true]").count() === 0, "Active profile outside a thread")
    const key = (await link.getAttribute("id")).split("-ring-")[1]
    await link.click()
    const row = el('#usage-limits [aria-current=true][data-profile-row]')
    await row.waitFor()
    check(new URL(page.url()).searchParams.get("profile") === key, "Lost profile")
    await page.waitForFunction(() => document.activeElement.matches("#usage-limits [aria-current=true]"))
    const expected = await page.evaluate(key => {
      const [harness, ...profile] = key.split("-")
      const bytes = atob(profile.join("-").replaceAll("-", "+").replaceAll("_", "/"))
      return "usage-" + harness + "-" + [...bytes].map(b => b.charCodeAt(0).toString(16).padStart(2, "0")).join("")
    }, key)
    check(await row.getAttribute("id") === expected, "Wrong profile highlighted")
    await shots("usage")
    results.push({width, sizes, key})
  }
  return results
}
