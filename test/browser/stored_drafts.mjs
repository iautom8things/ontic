// node --test test/browser/stored_drafts.mjs: assets/js/stored_drafts.js over made-up storage.
import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import {test} from "node:test"

const source = readFileSync(new URL("../../assets/js/stored_drafts.js", import.meta.url), "utf8")
const names = [...source.matchAll(/^export const (\w+)/gm)].map(match => match[1])
const load = Function("localStorage", "sessionStorage", "window", "document", "setTimeout", "clearTimeout",
  source.replaceAll("export const", "const") + "\nreturn {" + names + "}")

// One browser: `lose` drops each localStorage write 1.5 seconds later and throws nothing, as
// WebKit does over a stuck file, and `refuse` throws.
function browser() {
  let now = 0, timers = [], serial = 0
  const world = {lose: false, refuse: false}
  const later = (run, ms) => { timers.push({id: ++serial, at: now + ms, run}); return serial }
  const cancel = id => { timers = timers.filter(timer => timer.id !== id) }
  const pass = ms => {
    const end = now + ms
    for (;;) {
      const next = timers.filter(timer => timer.at <= end).sort((a, b) => a.at - b.at)[0]
      if (!next) break
      now = next.at
      cancel(next.id)
      next.run()
    }
    now = end
  }
  const disk = new Map(), seen = new Map(), pages = [], writes = []
  const change = (key, value) => {
    if (world.refuse) throw Error("QuotaExceededError")
    if (value === null) seen.delete(key)
    else seen.set(key, String(value))
    if (!world.lose) return value === null ? disk.delete(key) : disk.set(key, String(value))
    later(() => disk.has(key) ? seen.set(key, disk.get(key)) : seen.delete(key), 1500)
  }
  const localStorage = {
    getItem: key => seen.get(key) ?? null,
    setItem: (key, value) => { writes.push(key); change(key, value) },
    removeItem: key => change(key, null),
    key: n => [...seen.keys()][n] ?? null,
    get length() { return seen.size },
  }
  const tab = () => {
    const mine = new Map()
    const sessionStorage = {
      getItem: key => mine.get(key) ?? null,
      setItem: (key, value) => mine.set(key, String(value)),
      removeItem: key => mine.delete(key),
      key: n => [...mine.keys()][n] ?? null,
      get length() { return mine.size },
    }
    const page = () => {
      const heard = {}, lines = {count: 0}
      const addEventListener = (name, run) => (heard[name] ||= []).push(run)
      const document = {addEventListener, visibilityState: "visible"}
      const window = {
        addEventListener,
        dispatchEvent: event => { if (event.type === "ontic:drafts-failing") lines.count++ },
      }
      const hear = (name, event) => heard[name].forEach(run => run(event))
      const page = {
        ...load(localStorage, sessionStorage, window, document, later, cancel), lines,
        leave: () => hear("pagehide"),
        show: state => { document.visibilityState = state; hear("visibilitychange") },
        hear,
        // As localStorage.clear() in this page: the others hear of it, this one does not.
        // `tell` can keep their event for later.
        empty: (tell = run => run()) => {
          disk.clear()
          seen.clear()
          tell(() => {
            for (const other of pages) if (other !== page) other.hear("storage", {key: null, newValue: null, storageArea: localStorage})
          })
        },
      }
      pages.push(page)
      return page
    }
    return {page, sessionStorage}
  }
  const written = key => writes.filter(name => name === key).length
  const checks = () => writes.filter(name => name.startsWith("ontic:check:")).length
  return {world, tab, pass, localStorage, written, checks, keys: () => [...seen.keys()]}
}

const DRAFT = "ontic:draft:harbor", HELD = DRAFT + ":held", STASH = "ontic:stash:harbor", CHIPS = "ontic:chips:harbor"
const kept = {
  [DRAFT]: {id: "m-1", text: "Move the ferry to pier 4"},
  [HELD]: [{id: "m-2", text: "Close the gate", held: {text: "Close the gate", message_id: "m-2"}}],
  [STASH]: {text: "Ask Atelier", chips: [{label: "Plan"}]},
  [CHIPS]: [{label: "Plan"}],
}

for (const [key, value] of Object.entries(kept)) {
  test(key + " outlives lost writes across pages, and stays gone once cleared", () => {
    const {world, tab, pass} = browser()
    const here = tab()
    world.lose = true
    here.page().keepDraft(key, value)
    pass(5000)
    assert.deepEqual(here.page().readDraft(key), value)
    here.page().dropDraft(key)
    pass(5000)
    assert.equal(here.page().readDraft(key), null)
  })

  test(key + " saved before the loss does not come back after a clear that localStorage lost", () => {
    const {world, tab, pass, localStorage} = browser()
    const here = tab(), page = here.page()
    page.keepDraft(key, value)
    pass(5000)
    world.lose = true
    page.dropDraft(key)
    pass(5000)
    assert.ok(localStorage.getItem(key), "the old copy stayed behind")
    assert.equal(page.readDraft(key), null)
    assert.equal(here.page().readDraft(key), null)
  })

  test(key + " cleared in one tab is gone in the other, whose own copy is older", () => {
    const {tab, pass} = browser()
    const one = tab(), two = tab()
    one.page().keepDraft(key, value)
    assert.deepEqual(two.page().readDraft(key), value)
    two.page().dropDraft(key)
    pass(5000)
    assert.equal(one.page().readDraft(key), null)
    assert.equal(tab().page().readDraft(key), null)
  })
}

test("what an older Ontic saved is read, and a new tab reads what another saved", () => {
  const {tab, localStorage} = browser()
  localStorage.setItem(DRAFT, JSON.stringify(kept[DRAFT]))
  const page = tab().page()
  assert.deepEqual(page.readDraft(DRAFT), kept[DRAFT])
  page.keepDraft(DRAFT, {id: "m-1", text: "Pier 5"})
  assert.equal(tab().page().readDraft(DRAFT).text, "Pier 5")
  assert.equal(JSON.parse(localStorage.getItem(DRAFT)).text, "Pier 5")
})

test("a sent message drops its draft only, in both copies", () => {
  const {world, tab, pass} = browser()
  const page = tab().page()
  page.keepDraft(DRAFT, kept[DRAFT])
  world.lose = true
  page.dropSent({thread: "harbor", message_id: "m-9"})
  assert.equal(page.readDraft(DRAFT).id, "m-1")
  page.dropSent({thread: "harbor", message_id: "m-1"})
  pass(5000)
  assert.equal(page.readDraft(DRAFT), null)
  page.keepChips({thread: "harbor", chips: kept[CHIPS]})
  page.keepChips({thread: "harbor", chips: []})
  pass(5000)
  assert.equal(page.readDraft(CHIPS), null)
})

test("words for a thread on no page wait in its draft, after what is there", () => {
  const {tab} = browser()
  const page = tab().page()
  page.addToDraft({thread: "harbor", text: "Pier 5"})
  const {id, text} = page.readDraft(DRAFT)
  assert.equal(text, "Pier 5")
  assert.ok(id)
  page.addToDraft({thread: "harbor", text: "Pier 6"})
  assert.equal(page.readDraft(DRAFT).text, "Pier 5\n\nPier 6")
})

test("lost writes say so once, about 2 seconds later, until it is dismissed", () => {
  const {world, tab, pass} = browser()
  const here = tab(), page = here.page()
  world.lose = true
  page.keepDraft(DRAFT, kept[DRAFT])
  pass(1900)
  assert.equal(page.draftsFailing(), false)
  pass(400)
  assert.equal(page.draftsFailing(), true)
  for (let n = 0; n < 5; n++) { page.keepDraft(DRAFT, {id: "m-1", text: "Pier " + n}); pass(3000) }
  assert.equal(page.lines.count, 1)
  page.draftsTold()
  const next = here.page()
  next.keepDraft(DRAFT, kept[DRAFT])
  pass(5000)
  assert.equal(page.draftsFailing() || next.draftsFailing(), false)
  assert.equal(next.lines.count, 0)
})

for (const at of [100, 3000]) {
  test("a loss that begins " + at + " ms after a check began is found within a minute, without another keystroke", () => {
    const {world, tab, pass} = browser()
    const page = tab().page()
    page.keepDraft(DRAFT, {id: "m-1", text: "Pier"})
    pass(at)
    world.lose = true
    page.keepDraft(DRAFT, kept[DRAFT])
    pass(65000)
    assert.equal(page.lines.count, 1)
  })
}

test("drafts written for ten minutes are checked once a minute, and quiet ones not at all", () => {
  const {tab, pass, checks} = browser()
  const page = tab().page()
  for (let n = 0; n < 200; n++) { page.keepDraft(DRAFT, {id: "m-1", text: "Pier " + n}); pass(3000) }
  assert.ok(checks() >= 9 && checks() <= 11, checks() + " checks")
  pass(70000)
  const before = checks()
  pass(600000)
  assert.equal(checks(), before)
})

test("a write that throws says so at once, breaks nothing and keeps the text in the tab", () => {
  const {world, tab, pass} = browser()
  const here = tab(), page = here.page()
  world.refuse = true
  assert.equal(page.keepDraft(DRAFT, kept[DRAFT]), true)
  page.keepDraft(DRAFT, {id: "m-1", text: "Pier 6"})
  pass(5000)
  assert.equal(page.lines.count, 1)
  assert.equal(here.page().readDraft(DRAFT).text, "Pier 6")
})

test("with no storage at all it says that nothing was kept", () => {
  const {world, tab} = browser()
  const here = tab(), page = here.page()
  world.refuse = true
  here.sessionStorage.setItem = () => { throw Error("SecurityError") }
  assert.equal(page.keepDraft(STASH, kept[STASH]), false)
  assert.equal(page.lines.count, 1)
})

test("a draft stored again after another tab's clear outlives it, also within one millisecond", () => {
  const real = Date.now
  try {
    for (const late of [0, 1, 50]) {
      Date.now = () => 1000
      const {tab, pass, localStorage} = browser()
      const one = tab(), two = tab(), mine = {id: "m-3", text: "Plan Tuesday"}
      two.page().keepDraft(DRAFT, mine)
      one.page().keepDraft(DRAFT, {id: "m-4", text: "Plan Friday"})
      one.page().dropDraft(DRAFT)
      assert.equal(two.page().readDraft(DRAFT), null)
      const cleared = Number(localStorage.getItem("ontic:at:" + DRAFT))
      two.page().keepDraft(DRAFT, mine)
      assert.ok(Number(localStorage.getItem("ontic:at:" + DRAFT)) > cleared)
      // The other tab's process can deliver the time of its clear last.
      if (late) localStorage.setItem("ontic:at:" + DRAFT, cleared + late)
      pass(5000)
      assert.deepEqual(two.page().readDraft(DRAFT), mine)
      assert.deepEqual(tab().page().readDraft(DRAFT), mine)
    }
  } finally { Date.now = real }
})

test("another tab that empties localStorage raises no alarm, and nothing it emptied comes back", () => {
  for (const at of [100, 1000, 1999, 2100]) {
    const {tab, pass, world} = browser()
    const here = tab(), page = here.page(), other = tab().page()
    for (const [key, value] of Object.entries(kept)) page.keepDraft(key, value)
    here.sessionStorage.setItem(DRAFT + ":restore", "[1]")
    pass(at)
    other.empty()
    for (const key of Object.keys(kept)) assert.equal(page.readDraft(key), null)
    assert.equal(here.sessionStorage.getItem(DRAFT + ":restore"), "[1]")
    pass(6000)
    assert.equal(page.lines.count + other.lines.count, 0, "emptied after " + at + " ms")
    // The check still finds a real loss.
    world.lose = true
    page.keepDraft(DRAFT, kept[DRAFT])
    pass(65000)
    assert.equal(page.lines.count, 1)
  }
})

test("a tab keeps its name over reloads, and another one has its own", () => {
  const {tab} = browser()
  const here = tab(), name = here.page().thisTab()
  assert.ok(name)
  assert.equal(here.page().thisTab(), name)
  assert.notEqual(tab().page().thisTab(), name)
})

test("no false alarm: another tab, a send within 2 seconds, or a page left meanwhile", () => {
  const {tab, pass, localStorage, keys} = browser()
  const one = tab(), two = tab(), page = one.page(), other = two.page()
  page.keepDraft(DRAFT, kept[DRAFT])
  pass(500)
  other.keepDraft(DRAFT, {id: "m-1", text: "Pier 7"})
  localStorage.removeItem(DRAFT)
  pass(5000)
  page.keepDraft(DRAFT, kept[DRAFT])
  pass(300)
  page.dropDraft(DRAFT)
  pass(5000)
  page.keepDraft(DRAFT, kept[DRAFT])
  page.leave()
  assert.equal(keys().filter(key => key.startsWith("ontic:check:")).length, 0)
  pass(5000)
  for (let n = 0; n < 50; n++) { page.keepDraft(DRAFT, {id: "m-1", text: "Pier " + n}); pass(150) }
  pass(5000)
  assert.equal(page.lines.count + other.lines.count, 0)
  assert.equal(keys().filter(key => key.startsWith("ontic:check:")).length, 0)
})

const type = (page, text) => page.typeDraft(DRAFT, {id: "m-" + text.length, text})

test("typing keeps each letter in the tab at once, and shares them with one write at the pause", () => {
  const {tab, pass, written} = browser()
  const here = tab(), page = here.page(), other = tab().page()
  for (let n = 1; n <= 10; n++) {
    type(page, "Move ferry".slice(0, n))
    assert.equal(JSON.parse(here.sessionStorage.getItem(DRAFT)).value.text, "Move ferry".slice(0, n))
    assert.equal(page.readDraft(DRAFT).text, "Move ferry".slice(0, n))
    pass(100)
  }
  assert.equal(written(DRAFT) + written("ontic:at:" + DRAFT), 0)
  assert.equal(other.readDraft(DRAFT), null)
  pass(5000)
  assert.equal(written(DRAFT), 1)
  assert.equal(written("ontic:at:" + DRAFT), 1)
  assert.equal(other.readDraft(DRAFT).text, "Move ferry")
  assert.equal(page.lines.count, 0)
})

for (const [why, leave] of Object.entries({
  "a blur or another thread": page => page.flushDrafts(),
  "a hidden page": page => page.show("hidden"),
  "a page they leave": page => page.leave(),
  "a page about to unload": page => page.hear("beforeunload"),
})) {
  test(why + " shares what was typed at once, and only once", () => {
    const {tab, pass, written, localStorage, keys} = browser()
    const page = tab().page()
    type(page, "Pier")
    page.show("visible")
    assert.equal(written(DRAFT), 0)
    leave(page)
    assert.equal(JSON.parse(localStorage.getItem(DRAFT)).text, "Pier")
    assert.equal(written(DRAFT), 1)
    // A page that is gone runs no timer, so it leaves no check behind.
    if (why === "a page they leave") assert.equal(keys().filter(key => key.startsWith("ontic:check:")).length, 0)
    page.leave()
    pass(5000)
    assert.equal(written(DRAFT), 1)
    assert.equal(page.lines.count, 0)
  })
}

for (const [what, end] of Object.entries({
  "sent": page => { page.keepDraft(DRAFT, {id: "m-4", text: "Pier", submitted: true}); page.dropDraft(DRAFT) },
  "accepted on another page": page => page.dropSent({thread: "harbor", message_id: "m-4"}),
  "cleared": page => page.dropDraft(DRAFT),
})) {
  test("a draft " + what + " while its shared copy waits never comes back", () => {
    const {tab, pass, localStorage} = browser()
    const here = tab(), page = here.page()
    type(page, "Pier")
    pass(399)
    end(page)
    for (const ms of [0, 1, 500, 5000]) {
      pass(ms)
      page.flushDrafts()
      assert.equal(localStorage.getItem(DRAFT), null)
      assert.equal(page.readDraft(DRAFT), null)
    }
    assert.equal(here.page().readDraft(DRAFT), null)
    assert.equal(tab().page().readDraft(DRAFT), null)
  })
}

test("a clear in another tab takes nothing that was typed here and still waits", () => {
  // Whether this tab hears of the clear before or after the pause.
  for (const heard of [true, false]) {
    const {tab, pass, written} = browser()
    const one = tab().page(), two = tab(), page = two.page(), mine = {id: "m-3", text: "Plan Tuesday", from: ["m-1"]}
    one.keepDraft(DRAFT, {id: "m-1", text: "Plan"})
    pass(1000)
    page.typeDraft(DRAFT, mine)
    pass(100)
    one.keepDraft(DRAFT, {id: "m-4", text: "Plan Friday", from: ["m-1"], submitted: true})
    one.dropDraft(DRAFT)
    assert.equal(page.readDraft(DRAFT), null)
    // As the composer's storage listener does with what was changed here.
    if (heard) page.keepDraft(DRAFT, mine)
    pass(5000)
    assert.equal(written(DRAFT), 3)
    for (const reader of [page, two.page(), one, tab().page()]) assert.deepEqual(reader.readDraft(DRAFT), mine)
  }
})

test("a write of the stash, the chips or a held message leaves a waiting draft alone", () => {
  const {tab, pass, written} = browser()
  const page = tab().page()
  type(page, "Pier")
  for (const key of [HELD, STASH, CHIPS]) {
    page.keepDraft(key, kept[key])
    assert.equal(written(key), 1)
  }
  assert.equal(written(DRAFT), 0)
  pass(400)
  assert.equal(written(DRAFT), 1)
})

test("a waiting draft does not come back after another tab empties localStorage", () => {
  const {tab, pass, localStorage} = browser()
  const page = tab().page(), other = tab().page()
  type(page, "Pier")
  other.empty()
  pass(5000)
  page.leave()
  assert.equal(localStorage.getItem(DRAFT), null)
  assert.equal(page.readDraft(DRAFT), null)
})

test("a tab that can keep no copy of its own shares each letter at once", () => {
  const {tab, written} = browser()
  const here = tab(), page = here.page()
  here.sessionStorage.setItem = () => { throw Error("QuotaExceededError") }
  assert.equal(type(page, "Pi"), true)
  type(page, "Pier")
  assert.equal(written(DRAFT), 2)
  assert.equal(page.readDraft(DRAFT).text, "Pier")
})

test("typing in a browser that loses writes says so after the pause and its check", () => {
  const {world, tab, pass} = browser()
  const here = tab(), page = here.page()
  world.lose = true
  type(page, "Pier")
  pass(2300)
  assert.equal(page.lines.count, 0)
  pass(400)
  assert.equal(page.lines.count, 1)
  assert.equal(here.page().readDraft(DRAFT).text, "Pier")
})

const leaves = {
  "the pause": (page, pass) => pass(5000),
  "a blur": page => page.flushDrafts(),
  "a page they leave": page => { page.hear("beforeunload"); page.leave() },
}
for (const [why, leave] of Object.entries(leaves)) {
  test("what another tab restores stays when an older draft waits here until " + why, () => {
    const {tab, pass, localStorage} = browser()
    const page = tab().page(), two = tab(), restored = {id: "m-9", text: "Fuel the tug"}
    pass(100)
    type(page, "Pier")
    pass(100)
    // As the composer's Restore does.
    const other = two.page()
    other.typeDraft(DRAFT, restored)
    other.flushDrafts()
    leave(page, pass)
    pass(5000)
    assert.deepEqual(JSON.parse(localStorage.getItem(DRAFT)), restored)
    for (const reader of [two.page(), page, tab().page()]) assert.deepEqual(reader.readDraft(DRAFT), restored)
    type(page, "Pier 4")
    pass(400)
    assert.equal(other.readDraft(DRAFT).text, "Pier 4")
  })

  test("an emptied localStorage stays empty when this tab hears of it only after " + why, () => {
    for (const before of [true, false]) {
      const {tab, pass, localStorage, keys} = browser()
      const here = tab(), page = here.page(), other = tab().page()
      if (before) { page.keepDraft(DRAFT, {id: "m-1", text: "Pi"}); pass(3000) }
      type(page, "Pier")
      pass(100)
      let hear
      other.empty(run => { hear = run })
      leave(page, pass)
      // A page that is gone hears nothing, so it shares nothing after a store that had the draft.
      if (before && why === "a page they leave") assert.deepEqual(keys(), [])
      hear()
      pass(5000)
      assert.equal(localStorage.getItem(DRAFT), null)
      assert.equal(localStorage.getItem("ontic:at:" + DRAFT), null)
      assert.equal(here.page().readDraft(DRAFT), null)
      assert.equal(tab().page().readDraft(DRAFT), null)
      assert.equal(page.lines.count, 0)
    }
  })
}

test("late word of an emptied localStorage leaves what another tab wrote after it", () => {
  const {tab, pass} = browser()
  const page = tab().page(), other = tab().page(), later = {id: "m-9", text: "Fuel the tug"}
  type(page, "Pier")
  let hear
  other.empty(run => { hear = run })
  page.flushDrafts()
  other.keepDraft(DRAFT, later)
  hear()
  pass(5000)
  assert.deepEqual(tab().page().readDraft(DRAFT), later)
})

test("a waiting draft whose shared copy the browser lost is kept, and shared one pause later", () => {
  const {tab, pass, localStorage} = browser()
  const here = tab(), page = here.page()
  page.keepDraft(DRAFT, {id: "m-1", text: "Pi"})
  type(page, "Pier")
  // As a loss: no tab hears of it.
  localStorage.removeItem(DRAFT)
  localStorage.removeItem("ontic:at:" + DRAFT)
  page.flushDrafts()
  assert.equal(here.page().readDraft(DRAFT).text, "Pier")
  pass(800)
  assert.equal(tab().page().readDraft(DRAFT).text, "Pier")
})

test("what they typed to Diagnose is there for the Operator, once", () => {
  const {tab, localStorage} = browser()
  const at = name => "ontic:at:ontic:draft:" + name
  for (const name of ["diagnose", "peer:harbor/diagnose"]) {
    localStorage.setItem("ontic:draft:" + name, JSON.stringify({id: "m-1", text: "Why did the build stop?"}))
    localStorage.setItem(at(name), 5)
  }
  localStorage.setItem("ontic:history:diagnose", JSON.stringify(["Is it fixed?"]))
  const page = tab().page()
  for (const name of ["operator", "peer:harbor/operator"]) {
    assert.equal(page.readDraft("ontic:draft:" + name).text, "Why did the build stop?")
  }
  assert.equal(localStorage.getItem("ontic:history:operator"), JSON.stringify(["Is it fixed?"]))
  // Sent, so the old copy never comes back.
  page.dropDraft("ontic:draft:operator")
  assert.equal(tab().page().readDraft("ontic:draft:operator"), null)
})
