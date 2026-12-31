// Questions about a card stand apart from its answer: an unsent question, a pasted picture and
// Cmd+Enter in the question never go out with a decision, on Home and in the dialog of a count.
async (page, {act}) => {
  const storageState = await page.context().storageState(), origin = new URL(page.url()).origin
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = []
  await act("seed-card-chat")
  for (const [width, place] of [[390, "home"], [390, "dialog"], [1440, "home"], [1440, "dialog"]]) {
    const phone = width === 390
    const context = await page.context().browser().newContext({storageState, isMobile: phone, hasTouch: phone,
      viewport: {width, height: 844}, reducedMotion: "reduce"})
    const tab = await context.newPage()
    tab.setDefaultTimeout(10000)
    const sent = []
    tab.on("websocket", socket => socket.on("framesent", ({payload}) => {
      try {
        const [, , , event, body] = JSON.parse(payload)
        if (event === "event") sent.push({event: body.event, value: JSON.stringify(body.value)})
      } catch { /* a heartbeat or a picture */ }
    }))
    const card = place === "home"
      ? tab.locator("#waiting-index [id^=object-ask-]", {hasText: "git status"}).first()
      : tab.locator("#shell-quick-act [id^=act-decision-ask-]", {hasText: "Batch size"}).first()
    const open = async () => {
      await tab.goto(origin + "/")
      await tab.locator("[data-phx-main].phx-connected").waitFor()
      if (place === "dialog") {
        // On the phone the count stands in the closed sidebar, so the page taps it.
        const count = tab.locator("[aria-haspopup=dialog][aria-label*='Batch desk']").first()
        await count.waitFor({state: "attached"})
        await count.evaluate(node => node.click())
        await tab.locator("#shell-quick-act-sheet").waitFor()
        for (let n = 0; n < 4 && !(await card.isVisible()); n++) {
          await tab.getByRole("button", {name: "Next item"}).click()
          await tab.waitForTimeout(400)
        }
      }
      await card.waitFor()
      const ask = card.getByRole("button", {name: "Ask about this"})
      if (await ask.count()) await ask.click()
      await field.waitFor()
    }
    const field = card.locator("[data-card-chat] textarea[name=question]")
    const note = tab.locator(place === "home" ? "#waiting-index [id^=object-ask-] .o-own-words textarea" : "#shell-quick-act .o-own-words textarea").first()
    const must = (what, holds) => { if (!holds) throw Error(what) }
    const picture = async target => target.evaluate(node => {
      const data = new DataTransfer()
      data.items.add(new File([new Uint8Array([137, 80, 78, 71])], "shot.png", {type: "image/png"}))
      node.dispatchEvent(new ClipboardEvent("paste", {clipboardData: data, bubbles: true, cancelable: true}))
    })
    const keep = name => tab.screenshot({path: proof + "/card-chat-" + place + "-" + width + "-" + name + ".png"})
    const step = async (name, run) => {
      try { await run() } catch (error) {
        misses.push([width, place, name].join(" ") + ": " + error.message.split("\n")[0])
        await keep("missed").catch(() => {})
      }
    }
    await step("opens", open)
    await step("Cmd+Enter asks, and decides nothing", async () => {
      sent.length = 0
      await field.fill("What does a batch of 50 change?")
      await field.press("Control+Enter")
      await tab.waitForFunction(() => document.querySelector("[data-card-chat] textarea").value === "")
      await card.locator("[data-card-chat] ol > li").last().getByText("halves the runs").waitFor()
      must("only the question went: " + JSON.stringify(sent), sent.filter(({event}) => event === "ask").length === 1
        && !sent.some(({event}) => /decide|answer_|approve|deny/.test(event)))
      await keep("answered")
    })
    await step("an answer can go into the note", async () => {
      await card.getByRole("button", {name: "Put this in my note"}).first().click()
      must("the note has it", (await note.inputValue()).includes("halves the runs"))
      await note.fill("")
    })
    await step("a question that failed comes back, with the plain words first", async () => {
      await field.fill("Break it")
      await card.getByRole("button", {name: "Ask", exact: true}).click()
      // Its answer stands last, with the plain sentence over the program's own words.
      const failed = card.locator("[id$=-failed]").last()
      await card.locator("[data-card-chat] ol > li").last().locator("[id$=-failed]").waitFor()
      must("the plain words", (await failed.locator("p").first().innerText()) === "This question could not be asked.")
      await tab.waitForFunction(() => [...document.querySelectorAll("[data-card-chat] textarea")].some(f => f.value === "Break it"))
      await keep("failed")
    })
    await step("Stop ends one that runs", async () => {
      await field.fill("Tell me slowly")
      await card.getByRole("button", {name: "Ask", exact: true}).click()
      await card.getByRole("button", {name: "Stop", exact: true}).click()
      await card.locator("[data-card-chat] ol > li").last().getByText("Stopped.").waitFor()
    })
    await step("the words outlive a reload", async () => {
      await field.fill("Not sent yet")
      await open()
      must("they are back", await field.inputValue() === "Not sent yet")
      must("the answers too", await card.getByText("halves the runs").count() > 0)
    })
    await step("nothing is wider than the screen", async () =>
      must("no sideways scroll", await tab.evaluate(() => document.documentElement.scrollWidth <= innerWidth)
        && await card.evaluate(node => node.scrollWidth <= node.clientWidth + 1)))
    await step("a picture and an unsent question stay off the decision", async () => {
      await picture(field)
      must("the question says so", (await card.locator("[data-card-chat] [data-problem]").innerText()).includes("words alone"))
      must("no file on the note", await tab.locator(".o-own-words li").count() === 0)
      must("no upload", (await note.inputValue()) === "")
      // What the button would send, read as the page is about to hear of the tap.
      const button = place === "home" ? card.getByRole("button", {name: "Allow once"})
        : tab.locator("#shell-quick-act").getByRole("button", {name: "Keep 25"})
      const carried = await button.evaluate(node => {
        node.addEventListener("click", e => e.stopImmediatePropagation(), {once: true})
        node.click()
        return node.getAttribute("phx-value-note")
      })
      must("the button carries nothing: " + carried, carried === null)
      // The last width and place decide for real, so the card is there for the others.
      if (!(width === 1440 && place === "dialog")) return
      sent.length = 0
      await tab.locator("#shell-quick-act").getByRole("button", {name: "Keep 25"}).click()
      await tab.waitForTimeout(600)
      const taps = sent.filter(({event}) => /decide|answer_/.test(event))
      must("one decision went: " + JSON.stringify(sent), taps.length === 1)
      must("with none of the question: " + taps[0]?.value, !/Not sent yet|shot\.png|note/.test(taps[0]?.value))
    })
    await context.close()
  }
  if (misses.length) throw Error(misses.join(" | "))
}
