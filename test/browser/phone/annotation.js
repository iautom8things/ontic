async page => {
  const row = page.locator('[data-entry="you"]').filter({hasText: "Check batch 12."})
  const toggle = row.getByRole("button", {name: "Show annotation details"})
  const details = row.locator('[id$="-context"]')
  const proof = await page.evaluate(() => window.__onticProofDir)
  for (const width of [390, 1440]) for (const colorScheme of ["light", "dark"]) {
    await page.setViewportSize({width, height: width === 390 ? 844 : 900})
    await page.emulateMedia({colorScheme})
    await toggle.scrollIntoViewIfNeeded()
    if (await row.locator("[data-bubble]").textContent() !== "Check batch 12." ||
        await details.isVisible()) throw Error("Annotation mixed into owner prose")
    const shot = state => row.screenshot({path: proof + "/annotation-" + width + "-" + colorScheme + "-" + state + ".png"})
    if (width === 390 && (await toggle.boundingBox()).height < 44) throw Error("Small annotation target")
    await shot("closed")
    await toggle.focus()
    await page.keyboard.press("Enter")
    await details.waitFor({state: "visible"})
    if (await details.textContent() !== 'The "Schedules" page at `/schedules` in Ontic (390×844, dark).' ||
        await details.evaluate(el => el.scrollWidth > el.clientWidth || el.getBoundingClientRect().right > innerWidth))
      throw Error("Missing or overflowing annotation details")
    await shot("open")
    await page.keyboard.press("Escape")
    await details.waitFor({state: "hidden"})
    await toggle.click()
    await row.getByRole("button", {name: "Hide annotation details"}).click()
    await details.waitFor({state: "hidden"})
  }

  const pasted = page.locator("[data-bubble]").filter({hasText: "Pasted example."})
  if (!(await pasted.textContent()).includes("/schedules")) throw Error("Pasted prose folded")
  await page.keyboard.press("ControlOrMeta+f")
  await page.locator("#thread-find-input").fill("390×844")
  await page.waitForFunction(() => document.querySelector("#thread-find-count")?.textContent.trim() === "1 of 1")
  await page.keyboard.press("Escape")

  const captionless = page.locator('[data-entry="you"]:has([data-annotation]):not(:has([data-bubble]))')
  await captionless.getByRole("button", {name: "Show annotation details"}).click({button: "right"})
  await page.locator("#msg-ctx-copy").waitFor({state: "visible"})
  if (await page.locator("#msg-ctx-copy").getAttribute("data-copy-menu") !== await captionless.locator("[data-annotation]").textContent())
    throw Error("Captionless screenshot lost its prompt")
  await page.keyboard.press("Escape")
}
