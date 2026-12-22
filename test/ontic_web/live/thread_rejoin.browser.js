// Run with playwright-cli run-code on a thread whose history takes long
// enough to observe a rejoin. The fixture needs several screens of replies.
async (page) => {
  const body = page.locator("#thread-body")
  const replies = body.locator('#entries > [id^="entry-msg-"]')
  await replies.first().waitFor()
  // Release follow mode, then land at a fixed reading position so a
  // queued scroll gesture cannot race with the rejoin.
  await page.evaluate(() => {
    window.dispatchEvent(new KeyboardEvent("keydown", {key: "PageUp"}))
    const main = document.getElementById("main")
    main.scrollTop = Math.floor((main.scrollHeight - main.clientHeight) / 2)
  })
  await page.waitForFunction(() => {
    const main = document.getElementById("main")
    return main.scrollTop > 0 && main.scrollHeight - main.clientHeight - main.scrollTop > 100
  })

  const read = () => page.evaluate(() => {
    const main = document.getElementById("main")
    const edge = document.getElementById("thread-top").getBoundingClientRect().bottom
    const entries = [...document.querySelectorAll('#entries > [id^="entry-msg-"]')]
    const anchor = entries.find(row => row.getBoundingClientRect().bottom > edge)
    return {
      ids: entries.map(row => row.id),
      anchor: anchor?.id,
      top: anchor?.getBoundingClientRect().top,
      scroll: main.scrollTop,
    }
  })

  const before = await read()
  await page.evaluate(() => {
    window.liveSocket.disconnect()
    window.liveSocket.connect()
  })

  await page.waitForFunction(() => document.getElementById("thread-body").dataset.rejoining === "true")
  const loading = await read()
  if (loading.ids.join() !== before.ids.join() || Math.abs(loading.scroll - before.scroll) > 1) {
    throw new Error("The visible thread changed while history was loading")
  }

  await page.waitForFunction(() => document.getElementById("thread-body").dataset.rejoining === "false")
  const after = await read()
  if (after.ids.join() !== before.ids.join() ||
      after.anchor !== before.anchor ||
      Math.abs(after.top - before.top) > 1) {
    throw new Error("The rejoined thread moved or changed its replies")
  }

  return {replies: after.ids.length, anchor: after.anchor, scroll: after.scroll}
}
