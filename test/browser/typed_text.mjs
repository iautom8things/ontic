// node --test test/browser/typed_text.mjs: assets/js/typed_text.js over a made-up page.
import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import {test} from "node:test"

const source = readFileSync(new URL("../../assets/js/typed_text.js", import.meta.url), "utf8")
const names = [...source.matchAll(/^export const (\w+)/gm)].map(match => match[1])
const load = Function("window", "document", "location", "Event", "setTimeout", "clearTimeout",
  source.replaceAll("export const", "const") + "\nreturn {" + names + "}")

function browser() {
  const heard = {}, fields = new Map(), sent = [], timer = {}
  const location = {pathname: "/agents/shop"}
  const window = {addEventListener: (name, run) => { heard[name] = run }}
  const document = {getElementById: id => fields.get(id) ?? null}
  const page = load(window, document, location, class { constructor(type) { this.type = type } },
    (run, ms) => { Object.assign(timer, {run, ms}); return 1 }, () => { timer.run = null })
  const draw = (id, value, more = {}) => {
    const field = {id, value, form: {id: "a-form"}, dataset: {}, matches: () => !more.secret, dispatchEvent: () => sent.push(field.value), ...more}
    fields.set(id, field)
    return field
  }
  const type = (field, value) => {
    heard.beforeinput({target: field})
    field.value = value
    heard.input({target: field})
  }
  const tap = opens => heard.click({target: {closest: () => opens}})
  const key = more => heard.keydown({target: {matches: () => false}, ...more})
  return {...page, draw, type, tap, key, timer, sent, location, close: id => fields.delete(id)}
}

test("text goes back into a form that comes late, once, and holds off a reload meanwhile", () => {
  const page = browser()
  const field = page.draw("text", "Saved.", {dataset: {saved: "Saved."}})
  assert.equal(page.typedTextOpen(), false)
  page.type(field, "Saved. And more")
  page.connectionLost()
  page.type(field, "Saved. And more, typed while down")
  page.close("text")
  page.putBack()
  assert.equal(page.typedTextOpen(), true)

  // A second drop before the form is back, and a form that cannot be typed in yet.
  page.connectionLost()
  page.draw("text", "", {readOnly: true})
  page.putBack()
  assert.deepEqual(page.sent, [])

  const late = page.draw("text", "Saved.", {dataset: {saved: "Saved."}})
  page.putBack()
  page.putBack()
  assert.equal(late.value, "Saved. And more, typed while down")
  assert.deepEqual(page.sent, ["Saved. And more, typed while down"])
  assert.equal(page.typedTextOpen(), true)
})

test("what LiveView put back itself is not sent again", () => {
  const page = browser()
  page.type(page.draw("text", ""), "Typed")
  page.connectionLost()
  page.draw("text", "Typed")
  page.putBack()
  assert.deepEqual(page.sent, [])
})

test("text that was saved, taken back, sent or closed does not come back", () => {
  const ends = {
    saved: (page, field) => { field.dataset.saved = "Typed" },
    "taken back": (page, field) => page.type(field, "Before"),
    sent: (page, field) => { field.value = "" },
    closed: page => page.close("text"),
  }
  for (const [how, end] of Object.entries(ends)) {
    const page = browser()
    const field = page.draw("text", "Before")
    page.type(field, "Typed")
    end(page, field)
    assert.equal(page.typedTextOpen(), false, how)
    page.connectionLost()
    const next = page.draw("text", "")
    page.putBack()
    assert.equal(next.value, "", how)
  }
})

test("text of a sheet that closed does not land in the next one with the same ids", () => {
  const ends = {
    tap: page => page.tap(true),
    key: page => page.key({}),
    time: page => { assert.equal(page.timer.ms, 60000); page.timer.run() },
  }
  for (const [how, end] of Object.entries(ends)) {
    const page = browser()
    page.type(page.draw("text", "", {dataset: {saved: "A"}}), "Typed for A")
    page.connectionLost()
    page.tap(true)
    page.close("text")
    page.connectionBack()
    page.putBack()
    page.tap(false)
    assert.equal(page.typedTextOpen(), true, how)

    end(page)
    assert.equal(page.typedTextOpen(), false, how)
    const next = page.draw("text", "B", {dataset: {saved: "B"}})
    page.putBack()
    assert.equal(next.value, "B", how)
    assert.deepEqual(page.sent, [], how)
  }
})

test("another page and a secret get nothing", () => {
  const page = browser()
  page.type(page.draw("text", ""), "Typed")
  page.connectionLost()
  page.location.pathname = "/agents/other"
  assert.equal(page.typedTextOpen(), false)
  const other = page.draw("text", "")
  page.putBack()
  assert.equal(other.value, "")

  page.type(page.draw("code", "", {secret: true}), "123456")
  assert.equal(page.typedTextOpen(), false)
  page.connectionLost()
  const code = page.draw("code", "", {secret: true})
  page.putBack()
  assert.equal(code.value, "")
})
