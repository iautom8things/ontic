// A command that is refused after more than 8 seconds, as a slow linked machine does, gives its
// words back (ontic.web.threads.req.linked_commands).
async page => {
  const words = "/remember trap: The test inbox drops large files."
  const tab = await page.context().browser().newPage({
    viewport: {width: 390, height: 844}, storageState: await page.context().storageState()
  })
  tab.setDefaultTimeout(8000)
  let id
  // Ontic never hears the command, so no answer comes by itself.
  await tab.routeWebSocket(/\/live\/websocket/, ws => {
    const server = ws.connectToServer()
    ws.onMessage(message => {
      const sent = typeof message === "string" && message.includes("/remember trap") && message.match(/"message_id":"([^"]+)"/)
      if (sent) id = sent[1]
      else server.send(message)
    })
  })
  await tab.clock.install()
  await tab.goto(page.url())
  await tab.waitForSelector("[data-phx-main].phx-connected", {state: "attached"})
  const field = tab.locator("#composer textarea")
  await field.fill(words)
  await tab.evaluate(() => document.getElementById("composer").dispatchEvent(new CustomEvent("composer:send")))
  await tab.waitForTimeout(500)
  if (!id) throw Error("The command did not go out, so this proves nothing")
  if (await field.inputValue()) throw Error("The field did not clear")
  await tab.clock.runFor(9000)
  await tab.evaluate(message_id => {
    dispatchEvent(new CustomEvent("phx:composer:refused", {detail: {message_id}}))
  }, id)
  await tab.waitForTimeout(200)
  const back = await field.inputValue()
  if (back !== words) throw Error("The words of a refused command are gone: " + JSON.stringify(back))
  await tab.close()
}
