// node --test test/browser/frame_links.mjs: where assets/js/frame.js sends a link of a framed page.
import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import {test} from "node:test"

const source = readFileSync(new URL("../../assets/js/frame.js", import.meta.url), "utf8")
  .replaceAll(/^import .*$/gm, "").replaceAll("export const", "const")
const placeOf = Function(source + "\nreturn placeOf")()
const frame = {prefix: "/peer-ui/annex", pages: ["/settings"], base: "http://localhost:4848/peer-ui/annex/settings"}

test("a page of the frame stays in it, with and without the prefix", () => {
  assert.deepEqual(placeOf("/peer-ui/annex/settings?a=1#b", frame), {here: "/peer-ui/annex/settings?a=1#b"})
  assert.deepEqual(placeOf("/settings", frame), {here: "/peer-ui/annex/settings"})
})

test("a route with parts holds each page of it and no longer path", () => {
  const evals = {...frame, pages: ["/evals", "/evals/:id", "/evals/:id/:task/:n"]}
  for (const path of ["/evals?of=clean", "/evals/e-1?start=1", "/evals/e-1/build/2?view=judges"])
    assert.deepEqual(placeOf(path, evals), {here: "/peer-ui/annex" + path})
  for (const path of ["/evals/", "/evals/e-1/build", "/evals/e-1/build/2/more", "/evalsx"])
    assert.deepEqual(placeOf(path, evals), {leave: path})
})

test("every other page leaves it, as the path that the other machine means", () => {
  assert.deepEqual(placeOf("/peer-ui/annex/chat/shop?item=h-1", frame), {leave: "/chat/shop?item=h-1"})
  assert.deepEqual(placeOf("/agents", frame), {leave: "/agents"})
  // A name that only starts like it is no prefix.
  assert.deepEqual(placeOf("/peer-ui/annex2/settings", frame), {leave: "/peer-ui/annex2/settings"})
})

test("a tab of a page stays in the frame", () => {
  const more = {...frame, pages: ["/settings", "/instances"]}
  assert.deepEqual(placeOf("/instances?tab=mcp&item=jira", more), {here: "/peer-ui/annex/instances?tab=mcp&item=jira"})
})

test("another site is no place of Ontic", () => {
  assert.deepEqual(placeOf("https://example.com/settings", frame), {away: "https://example.com/settings"})
})
