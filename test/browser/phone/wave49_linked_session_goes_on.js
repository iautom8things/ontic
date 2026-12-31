// A session of a linked machine goes on from its page: a message and Resume lead to its thread
// there, a refusal keeps the draft, and a session that takes none says where to go
// (ontic.web.shell.req.linked_session).
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState()
  await act("seed-linked-menu")
  for (const colorScheme of ["light", "dark"]) for (const [width, height] of [[1440, 900], [390, 844]]) {
    const at = width + "-" + colorScheme
    const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
    const tab = await page.context().browser().newPage({storageState, viewport: {width, height}, colorScheme, hasTouch: width === 390, reducedMotion: "reduce"})
    tab.setDefaultTimeout(10000)
    tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push("page error: " + e.message.slice(0, 200)))
    const shot = async name => {
      await tab.waitForTimeout(400)
      await tab.screenshot({path: proof + "/linked-goes-on-" + name + "-" + at + ".png"})
    }
    const open = async which => {
      await tab.goto(new URL("/instances/sparebox/sessions/rota-" + which, page.url()).href)
      await tab.locator(".phx-connected #remote-session").waitFor()
    }
    const thread = /instances\/sparebox\/chat\/triage-pm/
    try {
      await open("ended")
      await shot("1-open")
      const field = tab.locator("#composer-input")
      await field.waitFor()
      want((await field.getAttribute("placeholder"))?.startsWith("Ask Harbor desk"), "the field names nobody")
      const box = await field.boundingBox()
      want(box.y + box.height <= height, "the field is off the screen")
      await tab.locator("#resume").click()
      await tab.waitForURL(thread)
      await open("ended")
      const words = "Add a night shift " + at
      await field.fill(words)
      await field.press(width === 390 ? "ControlOrMeta+Enter" : "Enter")
      await tab.waitForURL(thread)
      await tab.getByText(words).first().waitFor()
      await shot("2-sent")
      await open("busy")
      await field.fill("And who has Friday?")
      await field.press("ControlOrMeta+Enter")
      await tab.getByText("This agent has a live session now.").first().waitFor()
      want(await field.inputValue() === "And who has Friday?", "the draft is gone")
      await shot("3-refused")
      await field.fill("")
      await open("worker")
      await tab.getByText("This worker takes messages in its thread.").waitFor()
      want(!await tab.locator("#composer-input").count(), "a field that leads nowhere")
      await shot("4-elsewhere")
    } catch (error) {
      misses.push(at + " " + error.message.split("\n").slice(0, 3).join(" "))
      await shot("miss").catch(() => {})
    }
    await tab.close()
  }
  if (misses.length) throw new Error(misses.join("; "))
}
