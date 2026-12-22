// Run with playwright-cli run-code on a thread with a labeled Beadwork chip.
async page => {
  const chip = page.locator("#entries button.o-chip[data-ticket][title]").first()
  const drawer = page.locator("#ticket-drawer")
  const original = page.viewportSize()
  const results = []

  try {
    for (const width of [390, 1440]) {
      await page.setViewportSize({width, height: 844})
      for (const colorScheme of ["light", "dark"]) {
        await page.emulateMedia({colorScheme})
        await chip.scrollIntoViewIfNeeded()
        if (width === 1440) await chip.hover()
        await chip.focus()
        const ref = await chip.getAttribute("data-ticket")
        if (!(await chip.getAttribute("aria-label")).includes(ref)) throw Error("Missing ticket id")
        if (!(await chip.locator("svg[data-kind=ticket]").count())) throw Error("Missing glyph")
        const fits = await chip.evaluate(el => {
          const prose = el.closest(".md-prose")
          return prose.scrollWidth <= prose.clientWidth &&
            el.getBoundingClientRect().right <= innerWidth &&
            (innerWidth > 390 || parseFloat(getComputedStyle(el, "::after").height) >= 44)
        })
        if (!fits) throw Error("Chip exceeds the line or misses the phone tap size")
        await chip.click()
        await drawer.locator("#ticket-drawer-title").waitFor()
        await drawer.evaluate(el => Promise.all(el.getAnimations().map(a => a.finished)))
        if (await drawer.evaluate(el => el.scrollWidth > el.clientWidth)) throw Error("Drawer overflow")
        await page.keyboard.press("Escape")
        await drawer.waitFor({state: "hidden"})
        results.push({width, colorScheme})
      }
    }
    return results
  } finally {
    await page.emulateMedia({colorScheme: null})
    await page.setViewportSize(original)
  }
}
