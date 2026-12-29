// node --test test/browser/framed_ink.mjs: what a page in a frame says is a stranger's text.
import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import {test} from "node:test"

const source = readFileSync(new URL("../../assets/js/framed_ink.js", import.meta.url), "utf8")
const {boxIn, heard, joined, partsIn, placed, readBoxes, readParts} = await import("data:text/javascript," + encodeURIComponent(source))

const edges = {left: 100, top: 200, right: 500, bottom: 400}

test("a false answer, one too many and one much too long", async () => {
  for (const junk of [undefined, null, "a1 text", 7, {length: 3}, [null, 7, "x", {}, [], ["1", "x"], [1], [1, {}], [-1, "x"], [1.5, "x"], [1, " \n "]]])
    assert.deepEqual(readParts(junk), [])
  const many = Array.from({length: 41}, (_, i) => [i + 1, "part " + i])
  assert.equal(readParts(many).length, 40)
  const [[n, text]] = readParts([[3, "x".repeat(1e6)], [3, "the same number again"]])
  assert.deepEqual([n, text.length], [3, 160])
  assert.deepEqual(readParts([[1, "two\nlines\u0000 a9 forged"]]), [[1, "two lines a9 forged"]])
})

test("a box is one that was asked for, and ends at the edges of the frame", () => {
  const asked = new Set([1, 2, 3])
  const boxes = readBoxes([[1, [0, 0, 10, 10]], [2, ["0", 0, 1, NaN]], [9, [0, 0, 10, 10]], null], asked)
  assert.deepEqual([...boxes], [[1, [0, 0, 10, 10]], [2, null]])
  assert.deepEqual(readBoxes("no", asked).size, 0)
  assert.deepEqual(placed([-9999, -9999, 9999, 9999], edges), {...edges, width: 400, height: 200})
  assert.equal(placed([0, 5000, 10, 5010], edges), null)
})

test("the frame hears numbers alone, and one that is silent has no parts", async () => {
  const sent = [], frame = {isConnected: true, getBoundingClientRect: () => edges}
  joined(frame, message => sent.push(message))
  const silent = await partsIn(frame, 0, 90.4)
  assert.deepEqual(silent, [])
  assert.equal(boxIn(frame, 4), null)
  heard(frame, {type: "boxes", boxes: [[4, [10, 20, 30, 40]]]})
  assert.deepEqual(boxIn(frame, 4), {left: 110, top: 220, right: 130, bottom: 240, width: 20, height: 20})
  assert.deepEqual(sent, [{type: "parts", top: 0, bottom: 90}, {type: "watch", parts: [4]}])
})
