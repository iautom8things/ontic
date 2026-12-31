// A decision and a proposed routine show all of what they ask a yes for, in the thread, on
// Home, in the dialog behind the orange count and from a linked machine: lists are lists,
// nothing is cut without a button, and that button opens it (ontic.attention.whole_words).
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = []
  await act("seed-words")
  for (const colorScheme of ["dark", "light"]) for (const [width, height] of [[1440, 1000], [390, 844]]) {
    const tab = await page.context().browser().newPage({
      // Tall, so the message field covers no card in the pictures.
      viewport: {width, height: 2200}, storageState: await page.context().storageState(), colorScheme
    })
    tab.setDefaultTimeout(10000)
    const refs = []
    const at = colorScheme + " " + width
    const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
    const shot = (card, name) => card.screenshot({path: proof + "/words-" + name + "-" + colorScheme + "-" + width + ".png"})
    const wide = () => tab.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth)
    // Words a box cuts off, with no button beside them that opens it.
    const cut = card => card.evaluate(el => [...el.querySelectorAll("p, div, b")].filter(box =>
      getComputedStyle(box).overflowY === "hidden" && box.scrollHeight > box.clientHeight + 2 &&
      !el.querySelector("[aria-controls='" + box.id + "']")).map(box => box.id || box.className))

    const checked = async (place, decision, routine, open = async () => {}) => {
      await open("decision-" + refs[0])
      await decision.waitFor()
      await shot(decision, place + "-decision")
      want(await decision.locator("[id$='-question'] ol > li").count() === 3, place + " question has no list")
      want(await decision.locator("[id$='-impact'] ul > li").count() === 3, place + " impact has no list")
      // A file's name opens its whole path, over the card and never clipped by it.
      await decision.locator("[id$='-impact'] .md-ref").click({timeout: 2000}).catch(() => {})
      const path = tab.locator("[id*='-impact-ref-'][id$='-full']:visible").getByText("priv/")
      await path.waitFor({timeout: 2000}).catch(() => want(false, place + " path did not open"))
      await tab.waitForTimeout(400)
      await tab.screenshot({path: proof + "/words-" + place + "-path-" + colorScheme + "-" + width + ".png"})
      want(await path.evaluate(el => {
        const box = el.getBoundingClientRect()
        return el.contains(document.elementFromPoint(box.x + box.width / 2, box.y + box.height / 2))
      }).catch(() => false), place + " path is clipped")
      await tab.keyboard.press("Escape")
      await path.waitFor({state: "hidden"}).catch(() => {})
      want(!(await cut(decision)).length, place + " decision is cut: " + await cut(decision))
      await open("routine-prop-" + refs[1])
      await routine.waitFor()
      await shot(routine, place + "-routine")
      want(!(await cut(routine)).length, place + " routine is cut: " + await cut(routine))
      const all = routine.locator("[id$='-prompt-all']")
      if (!await all.count()) return want(false, place + " routine has no Show all")
      await all.click()
      await routine.locator("[id$='-prompt-rest']").waitFor({state: "visible", timeout: 2000})
        .catch(() => want(false, place + " Show all opened nothing"))
      await shot(routine, place + "-routine-open")
      want(await wide() <= 0, place + " scrolls sideways")
    }

    await tab.goto(new URL("/chat/backup-desk", page.url()).href)
    await tab.waitForSelector(".phx-connected #composer-input")
    const markers = [tab.locator("section[data-marker][id^=decision-ask-]"), tab.locator("section[data-marker][id^=routine-proposal-]")]
    for (const marker of markers) refs.push((await marker.getAttribute("id")).match(/h-\d+$/)[0])
    // In a thread the cards open in the workbench.
    const cards = ["decision-ask-", "routine-proposal-"].map(kind => tab.locator("#thread-workbench section[data-status][id^=wb-" + kind + "]"))
    await checked("thread", ...cards, async id => {
      if (await tab.locator("#workbench-back:visible").count()) await tab.locator("#workbench-back").click()
      else if (!await tab.locator("#workbench-list:visible").count()) await tab.locator("#workbench-toggle").click()
      await tab.locator("#workbench-rows [data-item]").nth(id.startsWith("decision-") ? 0 : 1).click()
      await tab.waitForTimeout(500)
    })

    await tab.goto(new URL("/", page.url()).href)
    await tab.waitForSelector(".phx-connected #main")
    for (const place of ["home", "linked"]) {
      const of = place === "home" ? ":not([id*='-peer-'])" : "[id*='-peer-annex--']"
      const card = text => tab.locator("section[id^=object-]:not([role=dialog])" + of).filter({hasText: text})
      // Home opens one card and folds the rest into rows.
      const open = async id => {
        const row = tab.locator("[id='waiting-row-" + (place === "home" ? "" : "peer-annex--") + id + "']")
        // Home shows its list a page at a time.
        for (let n = 0; n < 10 && !await row.count(); n++) {
          await tab.getByRole("button", {name: /^Show \d.* more item/}).click()
          await tab.waitForTimeout(300)
        }
        if (await row.getAttribute("data-open") !== "true") await row.locator("[id$=-open]").click()
      }
      await checked(place, card("Which way?"), card("Restore table 1"), open)
    }
    await tab.setViewportSize({width, height})

    await tab.goto(new URL(width > 760 ? "/chat/ontic-pm" : "/threads", page.url()).href)
    await tab.locator(".phx-connected #act-thread-row-backup-desk").click()
    const sheet = tab.locator("#shell-quick-act-sheet")
    await sheet.locator("section[data-status][id^=act-decision-ask-]").waitFor()
    await tab.waitForTimeout(400)
    await shot(sheet, "dialog-decision")
    const more = sheet.locator("[id$='-impact-more']:visible")
    if (await more.count()) await more.click()
    want(!(await cut(sheet.locator("section[data-status][id^=act-decision-ask-]"))).length, "dialog decision is cut")
    await tab.locator("#shell-quick-act-after").click()
    const routine = sheet.locator("section[data-status][id^=act-routine-proposal-]")
    await routine.waitFor()
    await shot(sheet, "dialog-routine")
    want(!(await cut(routine)).length, "dialog routine is cut")
    await tab.close()
  }
  if (misses.length) throw Error(misses.join("; "))
}
