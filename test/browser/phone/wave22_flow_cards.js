// A flow's card says what it is for, what runs now and what it found, and its height stays
// while a running step ticks (ontic.workers.req.flow_lines).
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const flows = what => act(what + "-flows")
  const misses = []
  await flows("seed")
  await flows("tick")
  try {
    for (const colorScheme of ["dark", "light"]) for (const [width, height] of [[1440, 1000], [390, 844]]) {
      const tab = await page.context().browser().newPage({
        viewport: {width, height}, storageState: await page.context().storageState(), colorScheme
      })
      tab.setDefaultTimeout(10000)
      const at = colorScheme + " " + width
      tab.on("pageerror", error => misses.push(at + " page error: " + error.message.slice(0, 200)))
      const want = (ok, what) => { if (!ok) misses.push(at + " " + what) }
      const card = title => tab.locator("[data-flow-card]").filter({hasText: title})
      const line = async (scope, mark) => (await scope.locator("[data-flow-" + mark + "]:visible").first().innerText()).trim()
      const says = async (scope, mark, text) => {
        const got = await line(scope, mark).catch(error => error.message.split("\n")[0])
        want(got.includes(text), mark + " reads " + JSON.stringify(got) + ", not " + JSON.stringify(text))
      }
      const shot = async name => {
        for (const part of ["flows", "finished-flows"]) await tab.locator("#workers-" + part).screenshot({
          path: proof + "/wave22-" + part + "-" + name + "-" + colorScheme + "-" + width + ".png"
        })
      }
      const wide = () => tab.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth)
      // Every box in the card, before and after a tick.
      const heights = scope => scope.evaluate(el =>
        [el, ...el.querySelectorAll("[data-flow-step]")].map(box => box.getBoundingClientRect().height).join(" "))
      const tick = async scope => {
        for (let n = 0; n < 3; n++) {
          const [was, height] = [await scope.innerText(), await heights(scope)]
          await flows("tick")
          await tab.waitForFunction(([id, was]) => document.getElementById(id).innerText !== was,
            [await scope.getAttribute("id"), was])
          want(await heights(scope) === height, "the card moved on a tick")
        }
      }

      await tab.goto(new URL("/workers", page.url()).href)
      await tab.waitForSelector(".phx-connected #workers-flows")
      await tab.waitForSelector(".phx-connected #workers-finished-flows")
      const [runs, done, failed] = [card("Plan the import"), card("Review the login"), card("Check the search")]
      await says(runs, "goal", "Find what the nightly import can drop")
      await says(runs, "now", "Trace the nightly report")
      await says(done, "outcome", "Hold the release until a used link stops working.")
      await says(failed, "outcome", "Rebuild the index: The copy ran out of disk space")
      await tick(runs)
      want(await wide() <= 0, "folded cards reach past the page")
      const pictures = await tab.locator("[data-flow-mini-svg]:visible").evaluateAll(all => all.flatMap(svg => {
        const scale = svg.getBoundingClientRect().width / svg.viewBox.baseVal.width
        const out = scale < 0.95 ? ["a flow picture shrinks to " + scale.toFixed(2)] : []
        const dots = [...svg.querySelectorAll("circle")].map(dot => dot.getBoundingClientRect())
        for (const lane of svg.querySelectorAll("[data-flow-lane]")) {
          const pill = lane.querySelector("rect").getBoundingClientRect(), label = lane.querySelector("span").getBoundingClientRect()
          const name = lane.querySelector("title").textContent
          if (label.right > pill.right || label.top < pill.top - 1 || label.bottom > pill.bottom + 1) out.push(name + " leaves its pill")
          if (dots.some(dot => dot.left > pill.left + 20 * scale && dot.left < pill.right)) out.push(name + " touches the next dot")
        }
        return out
      }))
      want(!pictures.length, pictures.join(", "))
      await shot("folded")

      for (const one of [runs, done, failed]) {
        await one.locator("[aria-controls$=-pipeline]").click()
        await one.locator("[data-flow-pipeline]").waitFor({state: "visible"})
      }
      const step = (scope, name) => scope.locator("[data-flow-step='" + name + "']")
      await says(step(runs, "Trace the nightly report"), "activity", "tools")
      await says(step(runs, "Write the cleanup plan"), "activity", "Waits for stage 1")
      await says(step(done, "Audit login tests"), "takeaway", "Two of 14 login tests never run")
      await says(step(failed, "Rebuild the index"), "reason", "The copy ran out of disk space")
      await tick(runs)
      want(await wide() <= 0, "open cards reach past the page")
      for (const mark of ["takeaway", "goal", "outcome"])
        for (const box of await tab.locator("#workers-held [data-flow-" + mark + "]:visible").all())
          want((await box.boundingBox()).height <= 50, mark + " takes more than two lines")
      for (const [name, one] of [["running", runs], ["done", done], ["failed", failed]])
        await one.screenshot({path: proof + "/wave22-" + name + "-" + colorScheme + "-" + width + ".png"})

      await tab.close()
    }
  } finally {
    await flows("drop")
  }
  if (misses.length) throw Error(misses.join("; "))
}
