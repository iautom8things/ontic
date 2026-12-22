// Run with playwright-cli run-code in a desktop Council Room with seat two streaming.
async page => {
  const strip = page.locator("#council-room [data-panes]")
  const seat = strip.locator("article").nth(1)
  await seat.locator("[data-expand]").click()
  const body = seat.locator("[id^=pane-body-]")
  const before = await body.innerText()
  await page.waitForFunction(before => {
    const body = document.querySelector("#council-room article:nth-child(2) [id^=pane-body-]")
    return body && body.innerText !== before
  }, before, {timeout: 10000})
  await page.evaluate(() => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))))
  const aligned = await strip.evaluate(el =>
    el.hasAttribute("data-focused") && Math.abs(el.scrollLeft - el.clientWidth) <= 1)
  const selected = await page.locator("#room-seats button").nth(1).getAttribute("aria-checked")
  if (!aligned || selected !== "true") throw new Error("Streaming moved Focus off seat two")
}
