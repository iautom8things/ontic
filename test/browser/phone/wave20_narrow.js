// A phone whose page is set larger is about 300 px wide: Back shows a few letters of its word or
// none, a machine's name stays whole, and Schedules is no wider than the screen.
async page => {
  const proof = await page.evaluate(() => window.__onticProofDir || ".")
  const misses = []
  const tab = await page.context().browser().newPage({
    viewport: {width: 300, height: 780}, storageState: await page.context().storageState()
  })
  try {
    for (const [name, path] of [["instances", "/instances"], ["schedules", "/schedules"], ["edit", "/projects/triage/edit"]]) {
      await tab.goto(new URL(path, page.url()).href)
      await tab.waitForSelector(".phx-connected #page-back")
      await tab.waitForTimeout(800)
      const now = await tab.evaluate(() => {
        const back = document.querySelector("#page-back").getBoundingClientRect()
        const word = document.querySelector("#page-back span:last-child").getBoundingClientRect()
        const main = document.querySelector("#main"), title = document.querySelector("#local-instance h2")
        return {
          // Below the one line that shows, the word is cut off.
          word: word.top >= back.bottom - 1 ? null : Math.round(word.width),
          wide: main.scrollWidth > main.clientWidth,
          lines: title && Math.round(title.offsetHeight / parseFloat(getComputedStyle(title).lineHeight))
        }
      })
      if (now.wide || (now.word !== null && now.word < 36) || (name === "schedules" && now.word === null) || (name === "instances" && now.lines !== 1))
        misses.push(name + " " + JSON.stringify(now))
      await tab.screenshot({path: proof + "/wave20-" + name + "-300.png"})
    }
    await tab.goto(new URL("/threads", page.url()).href)
    await tab.waitForSelector(".phx-connected #page-bar")
    await tab.waitForTimeout(800)
    const title = await tab.evaluate(() => {
      const p = document.querySelector("#page-bar > p")
      return [p.innerText, p.scrollWidth, p.clientWidth]
    })
    if (title[1] > title[2]) misses.push("threads title " + JSON.stringify(title))
    await tab.screenshot({path: proof + "/wave20-threads-300.png"})
  } finally { await tab.close() }
  if (misses.length) throw Error(misses.join(" | "))
}
