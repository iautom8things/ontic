// Run with playwright-cli run-code in a signed-in preview with an idle Operator.
async page => {
  const visit = async path => {
    await page.goto(new URL(path, page.url()).href)
    await page.waitForSelector(".phx-connected")
  }
  const expect = (ok, message) => { if (!ok) throw new Error(message) }
  await visit("/chat/operator")
  await page.locator("#thread-more-toggle").click()
  const permission = page.locator("#more-permission-switch")
  await permission.waitFor()
  await page.evaluate(() => window.liveSocket.enableLatencySim(250))
  try {
    await permission.click()
    expect(await permission.evaluate(el => el.classList.contains("phx-click-loading") &&
      el.ariaChecked === "false" && !el.hasAttribute("data-optimistic-checked")), "pending permission")
    await page.getByText("The Operator is not running.", {exact: false}).first().waitFor()
    expect(await permission.getAttribute("aria-checked") === "false", "refused permission")
  } finally {
    await page.evaluate(() => window.liveSocket.disableLatencySim())
  }

  // Clearing an absent flash replies without changing either control.
  await visit("/artifacts?kind=page")
  await page.waitForSelector("#library-kinds")
  await page.evaluate(() => {
    const group = document.createElement("div")
    group.id = "noop-controls"
    group.setAttribute("role", "group")
    group.innerHTML = `
      <button data-control role="switch" aria-checked="false" phx-click="lv:clear-flash"></button>
      <button data-control aria-pressed="true" phx-click="lv:clear-flash"></button>
      <button data-control aria-pressed="false" phx-click="lv:clear-flash"></button>`
    document.querySelector("[data-phx-main]").append(group)
    const [sw, first, second] = group.children
    sw.click()
    second.click()
    if (sw.ariaChecked !== "true" || first.ariaPressed !== "true" || second.ariaPressed !== "true") {
      throw new Error("independent toggles must respond separately")
    }
  })
  const group = page.locator("#noop-controls")
  await group.locator(".phx-click-loading, [data-optimistic-checked], [data-optimistic-pressed]")
    .first().waitFor({state: "detached", timeout: 3000})
  expect(await group.evaluate(el => {
    const [sw, first, second] = el.children
    return sw.ariaChecked === "false" && first.ariaPressed === "true" && second.ariaPressed === "false"
  }), "undo no-op")
  await group.evaluate(el => el.remove())

  await page.evaluate(() => window.liveSocket.enableLatencySim(250))
  try {
    const picked = page.locator("#library-kinds [aria-pressed=true]")
    await page.locator("#library-kind-chart").click()
    expect(await picked.getAttribute("id") === "library-kind-chart", "only Charts should light")
    await page.waitForURL(/kind=chart/)
    await page.waitForSelector("#library-kinds [data-optimistic-pressed]", {state: "detached"})
    expect(await picked.getAttribute("id") === "library-kind-chart", "keep the patched choice")
  } finally {
    await page.evaluate(() => window.liveSocket.disableLatencySim())
  }

  // Let the empty reply through, but hold the broadcast for two paints.
  const tab = await page.context().newPage()
  const held = []
  let pause = false
  await tab.routeWebSocket(/\/live\/websocket/, ws => {
    const server = ws.connectToServer()
    server.onMessage(message => {
      if (pause && typeof message === "string" && JSON.parse(message)[3] === "diff") {
        held.push(() => ws.send(message))
      } else ws.send(message)
    })
  })
  try {
    await tab.setViewportSize({width: 1440, height: 900})
    await tab.goto(new URL("/threads", page.url()).href)
    const focus = tab.locator(".phx-connected #domain-switch")
    const original = await focus.locator("[data-state=lit]").getAttribute("id")
    const next = focus.locator("[data-state=unlit]:enabled").first()
    const id = await next.getAttribute("id")
    pause = true
    await next.click()
    await tab.locator(`#${id}:not(.phx-click-loading)`).waitFor()
    const steady = await tab.locator("#" + id).evaluate(async tile => {
      await new Promise(requestAnimationFrame)
      await new Promise(requestAnimationFrame)
      return tile.dataset.state === "unlit" && tile.ariaChecked === "true"
    })
    pause = false
    held.forEach(send => send())
    await tab.locator(`#${id}[data-state=lit]:not([data-optimistic-checked])`).waitFor()
    await tab.locator("#" + original).click()
    await tab.locator(`#${original}[data-state=lit]`).waitFor()
    expect(steady, "focus must stay selected between the reply and the broadcast")
  } finally {
    await tab.close()
  }
}
