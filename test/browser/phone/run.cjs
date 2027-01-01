// ONTIC_BROWSER=webkit runs them in the engine of Safari and the Mac app.
const engine = require("playwright")[process.env.ONTIC_BROWSER || "chromium"]
const fs = require("node:fs")
const path = require("node:path")
const {Script} = require("node:vm")
const [, , base, requests, instance] = process.argv
const proof = process.env.ONTIC_PROOF_DIR
process.env.ONTIC_TREE = path.join(__dirname, "../../..")
const legacy = ["keyboard_viewport", "composer_craft", "reading_flow", "overlays_search"]
// ONTIC_PROBES=wave11_workers_sweep,wave7 runs the probes whose names start with one of these.
const only = (process.env.ONTIC_PROBES || "").split(",").filter(Boolean)
// All of them share one install, in this order. So a probe names what it makes after itself, and
// finds its rows by opening them or with Show more, since others stand there too.
const probes = [
  ...legacy.map(name => path.join(__dirname, "..", name + ".js")),
  ...fs.readdirSync(__dirname).filter(name => name.endsWith(".js")).sort().map(name => path.join(__dirname, name))
].filter(file => !only.length || only.some(prefix => path.basename(file).startsWith(prefix)))
// It fills the lists that other probes read.
const last = "wave19_rail_split.js"
probes.sort((a, b) => a.endsWith(last) - b.endsWith(last))
// ONTIC_PROBE_HALF=1 runs the first half of them and 2 the rest, each in an install of its own.
const half = process.env.ONTIC_PROBE_HALF, middle = Math.ceil(probes.length / 2)
if (half) probes.splice(half === "1" ? middle : 0, half === "1" ? probes.length : middle)

// Asks the fixture to change its data, and waits until it has.
const act = name => new Promise((resolve, reject) => {
  process.stdin.once("data", said => {
    process.stdin.pause()
    if (String(said).startsWith("done")) resolve()
    else reject(Error("The fixture could not " + name))
  })
  process.stdin.resume()
  console.log(name)
})

async function run(browser) {
  const login = await browser.newPage()
  await login.goto(base + "/login")
  await login.locator(".phx-connected #login-password").fill("correct horse battery staple")
  await login.click("#login-submit")
  await login.waitForURL(base + "/")
  const storageState = await login.context().storageState()
  await login.close()

  console.log("Proofs in " + proof)
  console.log("Probe".padEnd(40), "Result")
  for (const file of probes) {
    const name = path.basename(file)
    const sheets = name === "wave7_inspector_sheets.js"
    const page = await browser.newPage(sheets ? {storageState, hasTouch: true, reducedMotion: "reduce"} : {storageState})
    try {
      await page.addInitScript(dir => { window.__onticProofDir = window.composerProof = dir }, proof)
      if (sheets) await page.exposeFunction("deleteWave7Dependency", () => act("delete-dependency"))
      if (name === "wave18_item_link.js") await act("seed-item-links")
      if (name === "wave21_live_replies.js") await act("seed-live-replies")
      if (name === "wave30_live_reply.js") await act("seed-live-code")
      if (name === "wave31_room_at_the_end.js") await act("seed-room")
      if (name === "wave34_charts_hold_still.js") await act("seed-charts")
      if (name === "wave36_widget_frames.js") await act("seed-widgets")
      if (name === "wave23_artifact_versions.js") await act("seed-artifact-versions")
      if (name === last) await act("seed-projects")
      if (name === "wave26_turn_index.js") await act("seed-turns")
      if (name === "wave6_lists_drafts.js") {
        await page.goto(base + "/workers?instance=" + encodeURIComponent(instance))
      } else {
        await page.goto(base + "/chat/triage-pm")
        await page.waitForSelector(".phx-connected #composer-input")
        await page.waitForSelector("#loading-history", {state: "detached"})
      }
      // The first viewport probe predates configurable proof directories.
      let source = fs.readFileSync(file, "utf8")
      if (name === "keyboard_viewport.js") {
        source = source.replace(/const proof = "[^"]+\/proofs\/wave1"/, "const proof = process.env.ONTIC_PROOF_DIR")
      }
      const probe = new Script(source, {filename: file}).runInThisContext()
      await probe(page, {act, requests: () => fs.readFileSync(requests, "utf8").trim().split("\n").filter(Boolean)})
      console.log(path.basename(file).padEnd(40), "PASS")
    } catch (error) {
      process.exitCode = 1
      console.log(path.basename(file).padEnd(40), "FAIL", error.message.split("\n")[0])
      fs.writeFileSync(path.join(proof, path.basename(file) + ".log"), error.stack)
    } finally {
      await page.close()
    }
  }
}

process.chdir(proof) // reading_flow.js uses relative screenshot paths
engine.launch().then(async browser => {
  try { await run(browser) } finally {
    await browser.close()
    process.stdin.destroy() // or a probe that read from the fixture keeps node alive
  }
}).catch(error => { console.error(error); process.exitCode = 1 })
