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

test("every other page leaves it, as the path that the other machine means", () => {
  assert.deepEqual(placeOf("/peer-ui/annex/chat/shop?item=h-1", frame), {leave: "/chat/shop?item=h-1"})
  assert.deepEqual(placeOf("/agents", frame), {leave: "/agents"})
  // A name that only starts like it is no prefix.
  assert.deepEqual(placeOf("/peer-ui/annex2/settings", frame), {leave: "/peer-ui/annex2/settings"})
})

test("another site is no place of Ontic", () => {
  assert.deepEqual(placeOf("https://example.com/settings", frame), {away: "https://example.com/settings"})
})
