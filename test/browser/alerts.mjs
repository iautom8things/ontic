// node --test test/browser/alerts.mjs: the .Alerts hook over a made-up page.
import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import {test} from "node:test"

const file = readFileSync(new URL("../../lib/ontic_web/components/alerts_components.ex", import.meta.url), "utf8")
const source = file.split('ColocatedHook} name=".Alerts">')[1].split("</script>")[0]
const load = Function("window", "document", "keepDraft", "readDraft", "location", "Notification", "setTimeout",
  source.replace(/^\s*import .*$/m, "").replace("export const", "const").replace("export default", "return"))
const copies = readFileSync(new URL("../../assets/js/stored_drafts.js", import.meta.url), "utf8")
const store = Function("localStorage", "sessionStorage", "window", "document", "setTimeout", "clearTimeout",
  copies.replaceAll("export const", "const") + "\nreturn {keepDraft, readDraft}")
const storage = map => ({
  getItem: key => map.get(key) ?? null,
  setItem: (key, value) => map.set(key, String(value)),
  removeItem: key => map.delete(key),
})

const ON = {on: true, waiting: true, stuck: true, quiet: false, from: "22:00", to: "07:00"}

// One page. `answer` is what the browser does with a notification, and `app` is Ontic.app's bridge,
// or what it answers. `stored` is what every tab shares, and `tab` this tab's own.
function page({answer = "show", app = false, permission = "granted", tab = new Map(), full = false,
  stored = new Map([["ontic.alerts", JSON.stringify(ON)]])} = {}) {
  const sent = [], pushed = [], server = {}
  let click
  class Notification {
    static permission = permission
    constructor(title, {tag}) {
      if (answer === "throw") throw new TypeError("Illegal constructor")
      sent.push({id: tag, title})
      queueMicrotask(() => this["on" + answer]?.())
    }
  }
  const window = {Notification, addEventListener() {}, dispatchEvent() {}}
  if (app) window.webkit = {messageHandlers: {onticNotify: {postMessage: alert => { sent.push(alert); if (app !== true) return app() }}}}
  const document = {hidden: false, hasFocus: () => page.focused, addEventListener: (_name, run) => { click = run }}
  const localStorage = storage(stored)
  if (full) localStorage.setItem = () => { throw Error("QuotaExceededError") }
  const {keepDraft, readDraft} = store(localStorage, storage(tab), window, document, () => 0, () => {})
  const hook = Object.create(load(window, document, keepDraft, readDraft, {pathname: "/settings"}, Notification, run => queueMicrotask(run)))
  hook.pushEventTo = (_el, name, params) => pushed.push([name, params])
  hook.handleEvent = (name, run) => { server[name] = run }
  const page = {sent, pushed, server, hook, focused: true}
  page.results = () => pushed.filter(([name]) => name === "alerts_tested").map(([, {result}]) => result)
  page.test = async () => {
    click({target: {closest: selector => selector === "#alerts-test"}})
    await new Promise(setImmediate)
  }
  hook.mounted()
  return page
}

test("a test alert shows while Ontic is in front, and a second one is not a silent copy", async t => {
  t.mock.timers.enable({apis: ["Date"], now: 1_000_000})
  for (const app of [true, false]) {
    const it = page({app})
    await it.test()
    t.mock.timers.tick(700)
    await it.test()
    assert.equal(it.sent.length, 2)
    assert.notEqual(it.sent[0].id, it.sent[1].id)
    assert.deepEqual(it.results(), app ? ["app", "app"] : ["shown", "shown"])
  }
})

test("the page hears why a test alert did not show", async () => {
  for (const [world, result] of [
    [{answer: "error"}, "held"],
    [{answer: "nothing"}, "held"],
    [{answer: "throw"}, "unsupported"],
    [{permission: "denied"}, "denied"],
  ]) {
    const it = page(world)
    await it.test()
    assert.deepEqual(it.results(), [result])
  }
})

test("the page hears what macOS did with an alert, and that something went wrong", async () => {
  for (const [app, became] of [
    [async () => ({result: "taken"}), {result: "app_taken", reason: undefined}],
    [async () => ({result: "failed", reason: "No room"}), {result: "app_failed", reason: "No room"}],
    [async () => { throw Error("The window closed.") }, {result: "app_failed", reason: "The window closed."}],
  ]) {
    const it = page({app})
    await it.test()
    assert.deepEqual(it.pushed.at(-1), ["alerts_tested", became])
  }
})

test("after a reconnect the server gets the settings again, and what came meanwhile alerts", () => {
  const it = page()
  const old = {id: "row:1", kind: "waiting", title: "Old", body: "", path: "/"}
  it.server.alerts_attention({items: [old]})
  it.focused = false
  it.pushed.length = 0
  it.hook.reconnected()
  assert.deepEqual(it.pushed, [["alerts_load", {settings: ON, permission: "granted"}]])
  it.server.alerts_attention({items: [old, {...old, id: "row:2", title: "New"}]})
  assert.deepEqual(it.sent, [{id: "row:2", title: "New"}])
})

test("alerts stay on, and none comes twice, when the browser loses what it stored", () => {
  const stored = new Map(), tab = new Map()
  const it = page({stored, tab})
  it.server.alerts_save(ON)
  const row = {id: "row:1", kind: "waiting", title: "One", body: "", path: "/"}
  it.server.alerts_attention({items: []})
  it.focused = false
  it.server.alerts_attention({items: [row]})
  // As WebKit does over a stuck file, which throws nothing.
  stored.clear()
  it.server.alerts_attention({items: [row]})
  assert.deepEqual(it.sent, [{id: "row:1", title: "One"}])
  assert.deepEqual(page({stored, tab}).pushed, [["alerts_load", {settings: ON, permission: "granted"}]])
})

test("a full store stops no alert", () => {
  const it = page({full: true})
  it.server.alerts_attention({items: []})
  it.focused = false
  it.server.alerts_attention({items: [{id: "row:1", kind: "waiting", title: "One", body: "", path: "/"}]})
  assert.deepEqual(it.sent, [{id: "row:1", title: "One"}])
})

test("what holds up an agent is never folded into notes", () => {
  const it = page()
  const item = (id, holds_up) => ({id, kind: "waiting", title: id, body: "", path: "/", holds_up})
  it.server.alerts_attention({items: []})
  it.focused = false
  it.server.alerts_attention({items: [item("a", false), item("b", false), item("c", false), item("ask", true)]})
  assert.deepEqual(it.sent.map(({title}) => title), ["ask", "3 things wait on you"])
  it.server.alerts_attention({items: [item("d", true), item("e", true)]})
  assert.equal(it.sent.at(-1).title, "3 things hold up your agents")
})
