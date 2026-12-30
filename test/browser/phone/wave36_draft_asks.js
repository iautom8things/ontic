// A draft has one field for a question, a change and a note. A question never goes out with a
// button too, its answer makes a version, and one that came after a change by hand waits for a tap.
async (page, {act}) => {
  const storageState = await page.context().storageState(), origin = new URL(page.url()).origin
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = []
  try {
    for (const [width, colorScheme] of [[390, "light"], [1512, "light"], [390, "dark"], [1512, "dark"]]) {
      await act("drop-drafts")
      await act("seed-draft")
      const phone = width === 390
      const context = await page.context().browser().newContext({storageState, isMobile: phone, hasTouch: phone, colorScheme,
        viewport: {width, height: phone ? 1600 : 1000}, reducedMotion: "reduce"})
      const tab = await context.newPage()
      tab.setDefaultTimeout(10000)
      const sent = []
      tab.on("websocket", socket => socket.on("framesent", ({payload}) => {
        try {
          const [, , , event, body] = JSON.parse(payload)
          if (event === "event") sent.push(body.event)
        } catch { /* a heartbeat or a picture */ }
      }))
      const card = tab.locator("#waiting-index section.o-signoff", {hasText: "Zuri"}).first()
      const part = end => card.locator(`[id$="${end}"]`)
      const field = card.locator(".o-own-words textarea"), text = card.locator('[id$="-body"]:not([id*="-diff-"])')
      const ask = card.locator("[data-ask='']"), approve = part("-approve"), off = part("-approve-off")
      const must = (what, holds) => { if (!holds) throw Error(what) }
      const until = (what, run) => tab.waitForFunction(run, null, {timeout: 8000}).catch(() => { throw Error(what) })
      const keep = name => card.screenshot({path: [proof + "/draft-asks", width, colorScheme, name + ".png"].join("-")})
      const open = async () => {
        await tab.goto(origin + "/")
        await tab.locator("[data-phx-main].phx-connected").waitFor()
        await card.waitFor()
        await field.waitFor()
      }
      const step = async (name, run) => {
        try { await run() } catch (error) {
          misses.push([width, colorScheme, name].join(" ") + ": " + error.message.split("\n")[0])
          await tab.screenshot({path: [proof + "/draft-asks", width, colorScheme, "missed.png"].join("-")}).catch(() => {})
        }
      }
      await step("opens with one field and Approve", async () => {
        await open()
        must("one field", await card.locator("textarea").count() === 1)
        must("Approve is there", await approve.isVisible() && !await ask.isVisible())
        await keep("1-waits")
      })
      await step("words switch Approve off and bring Ask", async () => {
        await field.fill("Say Friday, and make it shorter")
        must("Ask is there", await ask.isVisible())
        must("Approve is off", await off.isVisible() && !await approve.isVisible())
        await keep("2-words")
      })
      await step("a tap on Deny while the question goes sends nothing", async () => {
        sent.length = 0
        await card.evaluate(node => {
          node.querySelector("[data-ask='']").click()
          node.querySelector("[id$='-deny']").click()
          node.querySelector("[id$='-as-is']").click()
        })
        await text.getByText("ships Friday").waitFor()
        must("only the question went: " + sent, sent.includes("ask") && !sent.some(event => /deny|signoff|approve/.test(event)))
      })
      await step("the answer is a version, and the field is free again", async () => {
        await part("-text-version").getByText("Version 2 of 2, changed as you asked").waitFor()
        must("the field let go", await field.inputValue() === "")
        must("Approve is back", await approve.isVisible())
        await part("-text-show").click()
        await keep("3-changed")
      })
      await step("a change by hand meanwhile wins, and one tap takes the other text", async () => {
        await part("-text-undo").click()
        await text.getByText("ships Thursday").waitFor()
        await field.fill("Say Friday, slowly")
        await field.press("Control+Enter")
        await card.getByText("Thinking…").waitFor()
        await field.fill("Another thought")
        must("one question at a time", !await ask.isVisible())
        await field.fill("")
        await part("-text-edit").click()
        await part("-text-field-body").fill("By hand.")
        await part("-text-save").click()
        await text.getByText("By hand.").waitFor()
        const use = card.getByRole("button", {name: "Use this text"})
        await use.waitFor()
        must("the text by hand stays", (await text.innerText()) === "By hand.")
        await keep("4-suggested")
        await use.click()
        await text.getByText("ships Friday").waitFor()
        await use.waitFor({state: "detached"})
      })
      await step("a question that failed comes back into the field, and outlives a reload", async () => {
        await field.fill("Break it")
        await ask.click()
        await card.locator("[id$=-failed]").waitFor()
        await until("the words are back", () => [...document.querySelectorAll(".o-signoff .o-own-words textarea")].some(f => f.value === "Break it"))
        await open()
        must("still there", await field.inputValue() === "Break it")
        must("the answers too", await card.getByText("It says Friday now").count() > 0)
      })
      await step("with a file it asks nothing", async () => {
        await field.evaluate(node => {
          const data = new DataTransfer()
          data.items.add(new File([new Uint8Array([137, 80, 78, 71])], "shot.png", {type: "image/png"}))
          node.dispatchEvent(new ClipboardEvent("paste", {clipboardData: data, bubbles: true, cancelable: true}))
        })
        await card.locator("[data-files-list] li").waitFor()
        sent.length = 0
        await ask.click()
        await card.getByText("A question takes words alone.").waitFor()
        must("no question went: " + sent, !sent.includes("ask"))
        await card.getByRole("button", {name: "Remove shot.png"}).click()
      })
      await step("nothing is wider than the screen", async () =>
        must("no sideways scroll", await tab.evaluate(() => document.documentElement.scrollWidth <= innerWidth)
          && await card.evaluate(node => node.scrollWidth <= node.clientWidth + 1)))
      await context.close()
    }
  } finally {
    await act("drop-drafts")
  }
  if (misses.length) throw Error(misses.join(" | "))
}
