// node --test test/browser/connect_params.mjs: what assets/js/connect_params.js tells a server, with
// a question that assets/js/ask_kept.js keeps in this browser.
import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import {test} from "node:test"

const source = name => readFileSync(new URL("../../assets/js/" + name, import.meta.url), "utf8")
  .replaceAll(/^import .*$/gm, "").replaceAll("export const", "const")

const kept = {"ontic:kept": JSON.stringify([{id: "q-1", said: "Is the garden shed insured?", about: "Garden"}]), "ontic-zone": "Europe/Paris"}
const store = {getItem: key => kept[key] ?? null, setItem() {}}
const quiet = {addEventListener() {}, dispatchEvent() {}}
const keptQuestions = Function("localStorage", "window", "document", "location", "performance",
  source("ask_kept.js") + "\nreturn keptQuestions")(store, quiet, quiet, {}, {timeOrigin: 1})
const connectParams = Function("localStorage", "openTrees", "keptQuestions", "workbenchRoom",
  source("connect_params.js") + "\nreturn connectParams")(store, () => ["garden-thread"], keptQuestions, () => "both")

const tab = {usage_domain: "personal", rail_project: "garden"}

test("a page of another machine tells it nothing that this browser keeps", () => {
  for (const page of [undefined, {}]) {
    const told = connectParams({prefix: "/peer-ui/annex", csrf: "c", tab, page})
    assert.deepEqual(Object.keys(told).sort(),
      ["_csrf_token", "browser_zone", "clock", "zone", ...(page ? ["workbench_room"] : [])].sort())
    assert.equal(told.zone, "Europe/Paris")
    assert.doesNotMatch(JSON.stringify(told), /garden|shed|personal/i)
  }
})

test("this Ontic's own page tells its server all of it", () => {
  const told = connectParams({prefix: "", csrf: "c", tab, page: {}})
  assert.equal(told.kept[0].said, "Is the garden shed insured?")
  assert.deepEqual([told.open_trees, told.rail_project, told.usage_domain], [["garden-thread"], "garden", "personal"])
})
