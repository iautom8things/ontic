// A thread that agents drive has its strip of turns too: where the owner wrote fewer than two
// prompts the messages of agents have the marks, each with its name, and Ontic's own notes have
// none. Where the owner wrote more the marks are theirs alone. The same holds in a thread of a
// linked machine, also of one with an older Ontic (ontic.web.threads.req.turn_spine).
async (page, {act}) => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = [], storageState = await page.context().storageState()
  await act("seed-agent-turns")
  const views = [[1440, 900, "dark"], [1440, 900, "light"], [390, 844, "dark"]]
  const threads = [["agents", "/chat/ferry-desk"], ["mixed", "/chat/ferry-office"], ["linked-agents", "/instances/sparebox/chat/ferry-desk"],
    ["linked-mixed", "/instances/sparebox/chat/ferry-office"], ["older-agents", "/instances/sparebox/chat/ferry-desk-old"]]
  for (const [width, height, colorScheme] of views) for (const [name, path] of threads) {
    const phone = width === 390, agents = name.endsWith("agents"), older = name.startsWith("older")
    const say = (ok, what) => { if (!ok) misses.push([name, width, colorScheme, what].join(" ")) }
    const tab = await page.context().browser().newPage({
      viewport: {width, height}, storageState, colorScheme, hasTouch: phone, reducedMotion: "reduce"
    })
    tab.setDefaultTimeout(8000)
    tab.on("pageerror", e => e.message.startsWith("ResizeObserver loop") || misses.push(name + " page error: " + e.message.slice(0, 200)))
    const shot = what => tab.screenshot({path: proof + "/wave59-" + [name, what, width, colorScheme].join("-") + ".png"})
    const strip = tab.locator("#thread-rail [data-rail]"), middle = tab.locator("#thread-rail [data-roll] [data-middle]")
    try {
      await tab.goto(new URL(path, page.url()).href)
      await tab.waitForSelector(".phx-connected #entries[data-thread-ready=true] > *", {state: "attached"})
      await tab.waitForTimeout(1500)
      if (phone) {
        await tab.locator("#thread-more-toggle").tap()
        await tab.locator("#turn-index-toggle").tap()
        await tab.locator("#turn-index-rows button").first().waitFor()
        await tab.waitForTimeout(600)
        await shot("index")
        const rows = await tab.locator("#turn-index-rows button:not([data-i=earlier])").allInnerTexts()
        say(rows.length >= 2, "rows: " + rows.length)
        say(rows.every(r => r.includes(agents ? "Harbor lead: Check berth" : "How is berth")), "other rows: " + rows.slice(0, 3).join(" / "))
        say(!rows.some(r => r.includes("Continue after")), "a note of Ontic has a row")
        const row = tab.locator("#turn-index-rows li:not(.sticky) button:not([data-i=earlier])").last()
        const words = (await row.innerText()).match(/berth \d+/)[0]
        await row.tap()
        await tab.waitForTimeout(1200)
        const top = await tab.evaluate(words => [...document.querySelectorAll("#entries [data-entry=you], #entries [data-entry=sent]")]
          .find(el => el.textContent.includes(words + " "))?.getBoundingClientRect().top, words)
        say(top > 0 && top < height / 2, words + " stands at " + top)
        continue
      }
      await shot("rest")
      say(await strip.isVisible(), "no strip")
      const track = await tab.locator("#thread-rail [data-track]").boundingBox()
      await tab.mouse.move(track.x + track.width / 2, track.y + track.height / 2)
      await tab.locator("#thread-rail [data-roll]").waitFor()
      await tab.waitForTimeout(800)
      await shot("open")
      const card = (await middle.innerText()).replace(/\s+/g, " ")
      say(card.startsWith(agents ? "Harbor lead: Check berth" : "How is berth"), "card: " + card)
      say(card.split("Dec 9").length === 2, "the card says the day twice: " + card)
      const count = async () => (await tab.locator("button[data-earlier-turns]").innerText().catch(() => "")).trim()
      if (older) {
        say((await count()).includes("+"), "it counts what it cannot know: " + await count())
        continue
      }
      // Far back, to a turn that the page does not hold.
      for (let n = 0; n < 40; n++) await tab.mouse.wheel(0, -120)
      await tab.waitForTimeout(1200)
      const first = (await middle.innerText()).replace(/\s+/g, " ")
      say(first.includes(agents ? "Harbor lead: Check berth 1 " : "How is berth 2 "), "first card: " + first)
      await shot("first")
      await tab.locator("#thread-rail [data-track]").click()
      const words = agents ? "Check berth 1 " : "How is berth 2 "
      await tab.waitForFunction(words => {
        const el = [...document.querySelectorAll("#entries [data-entry=you], #entries [data-entry=sent]")].find(el => el.textContent.includes(words))
        const top = el?.getBoundingClientRect().top
        return top > 0 && top < innerHeight / 2
      }, words)
      await tab.mouse.move(700, 400)
      await tab.waitForTimeout(800)
      await shot("landed")
    } catch (error) {
      misses.push([name, width, colorScheme].join(" ") + ": " + error.message.slice(0, 300))
      await shot("missed")
    } finally {
      await tab.close()
    }
  }
  if (misses.length) throw Error(misses.join(" | "))
}
