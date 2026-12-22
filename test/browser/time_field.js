// Run with playwright-cli run-code on a signed-in dev lane with the 12-hour clock.
// Covers ontic.web.shell.req.time_field.
async page => {
  await page.goto(await page.evaluate(() => location.origin + "/schedules"))
  await page.locator(".phx-connected").first().waitFor()
  await page.locator("#schedule-new").click()
  const input = page.locator("#schedule-time")
  const hidden = page.locator("#schedule-time-field input[type=hidden]")
  for (const [text, key, display, value] of [
    ["815", "Tab", "8:15 AM", "08:15"],
    ["8", "Enter", "8:00 AM", "08:00"],
    ["0815", "Enter", "8:15 AM", "08:15"],
    ["9:15 pm", "Tab", "9:15 PM", "21:15"],
    ["2560", "Tab", "9:15 PM", "21:15"]
  ]) {
    await input.fill(text)
    await input.press(key)
    if (await input.inputValue() !== display || await hidden.inputValue() !== value)
      throw new Error("Wrong time after typing " + text + " and pressing " + key)
  }
}
