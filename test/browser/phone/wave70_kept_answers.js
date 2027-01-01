// An answer to a card of a machine that is out of reach waits here, on Home and in the thread, can
// be taken back, and says so when it came too late (ontic.attention.kept_answers).
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState()
  for (const colorScheme of ["light", "dark"]) for (const [width, height] of [[1440, 900], [390, 844]]) {
    const at = width + "-" + colorScheme
    const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
    const tab = await page.context().browser().newPage({storageState, viewport: {width, height}, colorScheme, hasTouch: width === 390, reducedMotion: "reduce"})
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push("page error: " + e.message.slice(0, 200)))
    const shot = async name => {
      await tab.waitForTimeout(400)
      await tab.screenshot({path: proof + "/kept-answers-" + name + "-" + at + ".png"})
      const wide = await tab.evaluate(() => document.documentElement.scrollWidth - innerWidth)
      want(wide <= 0, name + " scrolls sideways")
    }
    try {
      await act("seed-kept-answers")
      await act("sparebox-away")
      await tab.goto(new URL("/", page.url()).href)
      await tab.locator(".phx-connected #home-list, .phx-connected [id^=waiting-row-]").first().waitFor()
      const row = tab.locator("#waiting-row-peer-sparebox--decision-h-7001")
      const card = tab.locator("#object-peer-sparebox--decision-ask-h-7001")
      const said = () => row.getByText("It goes out when sparebox is back.").locator("visible=true").first().waitFor()
      // Home shows 25 rows at first.
      const reveal = async target => {
        for (let n = 0; n < 6 && !await target.count(); n++) {
          await tab.getByRole("button", {name: /^Show 25 of|^Show \d+ more/}).first().click()
          await tab.waitForTimeout(500)
        }
        await target.first().waitFor()
      }
      const open = async () => {
        await reveal(row)
        await card.locator("[id$=-opt-0]").waitFor()
      }
      await open()
      want((await card.innerText()).includes("sparebox is out of reach. Your answer goes out when it is back."), "the card does not say that an answer waits")
      await card.scrollIntoViewIfNeeded()
      await shot("1-home-open")
      await card.locator("[id$=-opt-0]").click()
      await said()
      await shot("2-home-kept")
      await tab.reload()
      await tab.locator(".phx-connected [id^=waiting-row-]").first().waitFor()
      await reveal(row)
      await said()
      await row.getByRole("button", {name: "Take back"}).click()
      await open()
      await card.locator("[id$=-opt-0]").click()
      await said()

      await tab.goto(new URL("/instances/sparebox/chat/invoice-far?item=h-7002", page.url()).href)
      const asked = tab.locator("#wb-object-peer-sparebox--decision-ask-h-7002")
      await asked.locator("[id$=-opt-1]").waitFor()
      await shot("3-thread-open")
      await asked.locator("[id$=-opt-1]").click()
      await tab.getByText("It goes out when sparebox is back.").locator("visible=true").first().waitFor()
      await shot("4-thread-kept")

      // Decisions lists both under what was answered.
      await tab.goto(new URL("/instances/sparebox/chat/invoice-far", page.url()).href)
      await tab.locator(".phx-connected #entry-msg-a-6").waitFor()
      if (width === 390) {
        await tab.locator("#workbench-toggle").first().click()
        await tab.locator("#thread-workbench .o-phone-tabs button[title=Decisions]:visible").tap()
      } else await tab.locator("#panel-tabs-decisions").click()
      const list = tab.locator("#decisions-answered")
      await list.getByText("Reminder day").waitFor()
      want(await list.getByText("It goes out when sparebox").count() === 2, "Decisions does not say that both wait")
      await shot("6-decisions")

      // The dialog, whose machine goes away while it is open.
      await act("seed-kept-answers")
      await act("sparebox-back")
      await tab.goto(new URL("/", page.url()).href)
      await tab.locator(".phx-connected [id^=waiting-row-]").first().waitFor()
      await tab.evaluate(() => window.liveSocket.execJS(document.querySelector("#shell-quick-act"), JSON.stringify([["push", {event: "open", target: "#shell-quick-act", value: {rows: ["item:peer-sparebox--decision-h-7001"], from: "home"}}]])))
      const dialog = tab.locator("#shell-quick-act-sheet")
      await dialog.getByText("Keep the invoices").waitFor()
      await act("sparebox-away")
      await dialog.getByText("sparebox is out of reach.").waitFor()
      await shot("7-dialog-open")
      await dialog.locator("[id$=-opt-0]").click()
      await tab.getByText("It goes out when sparebox is back.").locator("visible=true").first().waitFor()
      await shot("8-dialog-kept")

      await act("kept-answer-too-late")
      await tab.goto(new URL("/", page.url()).href)
      await tab.locator(".phx-connected [id^=waiting-row-]").first().waitFor()
      await reveal(row)
      await row.getByText("Your answer was not sent.").locator("visible=true").first().waitFor()
      await row.scrollIntoViewIfNeeded()
      await shot("5-home-too-late")
      await tab.locator("#object-peer-sparebox--decision-h-7001-seen").click()
      await tab.getByText("Your answer was not sent.").first().waitFor({state: "detached"})
    } catch (error) {
      misses.push(at + " " + error.message.split("\n").slice(0, 3).join(" "))
      await shot("miss").catch(() => {})
    }
    await act("sparebox-back")
    await tab.close()
  }
  if (misses.length) throw new Error(misses.join("; "))
}
