// The first visit to a long linked thread stands at its end, also when the page kept from an
// earlier read is shorter than what that machine sends (ontic.web.threads.req.remote_first_page).
async page => {
  const misses = []
  const {cookies} = await page.context().storageState()
  for (const [width, height] of [[1440, 900], [390, 844]]) {
    const path = new URL("/instances/sparebox/chat/import-leap-" + width, page.url()).href
    const visit = async name => {
      // A browser that never read the thread: it is signed in and remembers no place.
      const tab = await page.context().browser().newPage({viewport: {width, height}, storageState: {cookies, origins: []}})
      await tab.goto(path)
      await tab.waitForSelector(".phx-connected #entries[data-thread-ready=true] > *", {state: "attached"})
      await tab.waitForTimeout(1500)
      const now = await tab.evaluate(() => {
        const s = document.querySelector("#main")
        return {
          gap: Math.round(s.scrollHeight - s.clientHeight - s.scrollTop),
          mark: !!document.querySelector("#entry-new:not([hidden]), #entries > [data-new]"),
          last: document.querySelector("#entries").lastElementChild.id
        }
      })
      if (now.gap > 1 || now.mark) misses.push(width + " " + name + " " + JSON.stringify(now))
      await tab.close()
      return now.last
    }
    const first = await visit("first")
    // This machine keeps the page of that visit, and the thread has gone on since.
    if (await visit("kept page") === first) misses.push(width + " the thread did not go on, so this proves nothing")
  }
  if (misses.length) throw Error(misses.join("; "))
}
