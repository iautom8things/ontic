async (page, {act, requests}) => {
  const proof = await page.evaluate(() => window.__onticProofDir)
  const storageState = await page.context().storageState()
  const check = (ok, message) => { if (!ok) throw Error(message) }
  const first = "#object-peer-sparebox--card-c1"
  const second = "#object-peer-sparebox--hold-h-8"
  const refusal = "The request changed. Review it again."

  for (const width of [390, 1440]) for (const colorScheme of ["light", "dark"]) {
    const phone = width === 390
    const tab = await page.context().browser().newPage({
      storageState, viewport: {width, height: phone ? 844 : 900},
      colorScheme, isMobile: phone, hasTouch: phone
    })
    tab.setDefaultTimeout(10000)
    try {
      const card = tab.locator(first)
      const status = card.getByRole("status").filter({hasText: "Sending to sparebox"})
      const shot = async state => {
        await card.evaluate(el => el.scrollIntoView({block: "center", behavior: "instant"}))
        check(await card.evaluate(el => el.scrollWidth <= el.clientWidth &&
          document.documentElement.scrollWidth <= innerWidth), "Horizontal overflow")
        await tab.screenshot({path: proof + "/wave8-" + state + "-" + width + "-" + colorScheme + ".png"})
      }
      await tab.goto(new URL("/", page.url()).href)
      // Home shows a page of what waits, and the checks before this one leave more.
      await tab.locator(".phx-connected #waiting-index").waitFor()
      for (let i = 0; i < 8 && !(await card.count() && await tab.locator(second).count()); i++) {
        const more = tab.locator("#home-more-waiting")
        if (await more.count()) await more.click()
        await tab.waitForTimeout(500)
      }
      await tab.locator(".phx-connected " + first + "-approve:enabled").waitFor()
      const before = requests().length
      const decision = colorScheme === "light" ? "approve" : "deny"
      const elapsed = await card.evaluate((el, decision) => {
        const action = el.querySelector("button[id$='-" + decision + "']")
        const start = performance.now()
        action.click()
        action.click()
        return ["approve", "deny"].every(id => el.querySelector("button[id$='-" + id + "']").disabled)
          ? performance.now() - start : Infinity
      }, decision)
      check(elapsed < 100, "Lock took " + elapsed + " ms")
      await status.waitFor()
      await shot("sending")
      await tab.locator(second + "-deny").evaluate(button => button.click())
      await tab.locator(second).getByText(refusal, {exact: true}).waitFor()
      check(await status.isVisible(), "Second card waited for the first")
      await act("answer-card-c1")
      await card.getByText(refusal, {exact: true}).waitFor()
      check(await tab.isEnabled(first + "-approve") && await tab.isEnabled(first + "-deny"), "Retry disabled")
      const sent = requests().slice(before)
      check(sent.length === 2 && sent[0] === "card-c1 " + decision && sent[1] === "hold-h-8 deny", "Unexpected requests " + sent)
      await shot("refused")

      await tab.goto(new URL("/instances/sparebox/chat/triage-pm", page.url()).href)
      await tab.locator("#remote-holds " + second + "-marker").click()
      const inline = tab.locator(second.replace("#", "#thread-workbench #wb-"))
      await inline.locator("button[id$='-deny']:enabled").click()
      await inline.getByText(refusal, {exact: true}).waitFor()
      check(await inline.locator("button[id$='-deny']").isEnabled(), "Thread retry disabled")
      check(requests().slice(before + 2).join() === "hold-h-8 deny", "Missing thread decision")
      await tab.screenshot({path: proof + "/wave8-thread-" + width + "-" + colorScheme + ".png"})
      const name = await tab.locator("#thread-instance .truncate").evaluate(label => [label.scrollWidth, label.clientWidth])
      check(name[0] <= name[1], "Clipped machine name at " + width + ": " + name)
    } finally {
      await tab.close()
    }
  }
}
