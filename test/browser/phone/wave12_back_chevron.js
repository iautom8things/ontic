// Fixture thread with finished turns, whose Evidence link opens #evidence-drawer by a patch.
// Covers ontic.web.threads.req.phone_nav: on the phone the header's chevron opens /threads,
// the place it names, never a history step. A drawer's patch and its close are visits,
// so a step back would reopen the drawer they just closed.
async page => {
  const check = (ok, why) => { if (!ok) throw Error(why) }
  const thread = page.url()
  await page.setViewportSize({width: 390, height: 844})
  const evidence = page.locator("#evidence-drawer")
  await page.locator(".phx-connected #entries a[id$=-evidence]").last().click()
  await evidence.waitFor()
  check(page.url() !== thread, "The drawer opened without a patch, so this proves nothing")
  await page.keyboard.press("Escape")
  await evidence.waitFor({state: "hidden"})
  await page.waitForURL(thread)
  await page.locator("#thread-back").click()
  await page.waitForURL(url => new URL(url).pathname === "/threads", {timeout: 10000})
  await page.locator(".phx-connected").first().waitFor({state: "attached"})
  check(!(await evidence.isVisible()), "The chevron reopened the drawer")
}
