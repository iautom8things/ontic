// What they typed and Ontic does not have yet: a thread's draft, its chips, the stash and
// the messages that wait for the connection. The settings of the alerts on this device and the
// alerts it has seen are kept the same way. Each is kept twice. localStorage shares it
// between tabs and outlives the window. sessionStorage is this tab's own copy, because
// WebKit can lose every localStorage write a second later and throw nothing.
//
// Each write leaves its time beside the shared copy, a clear too. So a read knows which
// copy is right: when the shared one has a write at least as late as this tab's, it is,
// and what another tab sent or cleared is gone here as well. When it has not, it lost what
// this tab wrote, and the tab's copy counts, an empty one included.
const TIME = "ontic:at:"
const TOLD = "ontic:drafts-told"
const TAB = "ontic:tab"
const OURS = /^ontic(:(draft|stash|chips):(?!.*:restore$)|\.alerts)/
const CHECK_AFTER = 2000
const CHECK_EVERY = 60000
const PAUSE = 400

// The Operator was called Diagnose, so what they typed to it before lies under that name,
// here and for a linked machine. It is copied once: a write or a clear since then wins.
const RENAMED = /^(ontic:(?:at:ontic:)?(?:draft|stash|chips|history):(?:peer:[^/]+\/)?)diagnose(?=$|:)/
try {
  const copies = [localStorage, sessionStorage].flatMap(store =>
    Array.from({length: store.length}, (_, n) => store.key(n)).flatMap(key => {
      const next = key.replace(RENAMED, "$1operator")
      const known = next === key || store.getItem(next) !== null || localStorage.getItem(TIME + next) !== null
      return known ? [] : [[store, next, store.getItem(key)]]
    }))
  for (const [store, key, value] of copies) store.setItem(key, value)
} catch { /* storage blocked */ }

const own = key => {
  try { return JSON.parse(sessionStorage.getItem(key) || "null") } catch { return null }
}
const sharedAt = key => {
  try { return Number(localStorage.getItem(TIME + key)) || 0 } catch { return 0 }
}
const shared = key => {
  try { return JSON.parse(localStorage.getItem(key) || "null") } catch { return null }
}

export const readDraft = key => {
  const copy = own(key)
  return copy?.at > sharedAt(key) ? copy.value : shared(key)
}

const nextTime = key => Math.max(Date.now(), sharedAt(key) + 1, (own(key)?.at || 0) + 1)

const keepOwn = (key, value, at) => {
  try {
    sessionStorage.setItem(key, JSON.stringify({at, value}))
    return true
  } catch {
    try { sessionStorage.removeItem(key) } catch { /* storage blocked */ }
    return false
  }
}

// The drafts whose shared copy waits for a pause in the typing, and the time of each one
// that was shared after such a wait.
const waiting = new Map(), waited = new Map()

const stopWaiting = key => {
  clearTimeout(waiting.get(key)?.timer)
  waiting.delete(key)
}

// Whether the browser took it anywhere. It never throws, so a full store breaks no typing.
export const keepDraft = (key, value) => {
  stopWaiting(key)
  const at = nextTime(key)
  let kept = keepOwn(key, value, at)
  try {
    if (value === null) localStorage.removeItem(key)
    else localStorage.setItem(key, JSON.stringify(value))
    localStorage.setItem(TIME + key, at)
    kept = true
    checkWrites()
  } catch { fail() }
  return kept
}

// For typing: this tab's copy at once, the shared one after a pause, because the browser
// commits each change of localStorage to disk. A tab that keeps no copy shares it at once.
export const typeDraft = (key, value) => {
  stopWaiting(key)
  const at = nextTime(key)
  if (!keepOwn(key, value, at)) return keepDraft(key, value)
  wait(key, {value, at, had: sharedAt(key) > 0})
  return true
}

const wait = (key, draft) => {
  const timer = setTimeout(() => {
    // With no word of an emptied store by the next pause, the browser lost it.
    if (emptied(key)) wait(key, {...draft, had: false})
    else share(key)
  }, PAUSE)
  waiting.set(key, {...draft, timer})
}

// The time of the shared copy went while this draft waited. Another tab emptied the store and
// says so in a moment, or the browser lost the write.
const emptied = key => waiting.get(key).had && !sharedAt(key)

// A later draft of another tab stays. A clear there does not end what was typed here, so this
// one gets a new time.
const share = key => {
  const {value, at} = waiting.get(key)
  stopWaiting(key)
  if (shared(key) !== null && sharedAt(key) >= at) return
  keepDraft(key, value)
  waited.set(key, own(key)?.at)
}

// Shares at once what still waits.
export const flushDrafts = () => {
  for (const key of [...waiting.keys()]) if (!emptied(key)) share(key)
}

export const dropDraft = key => {
  stopWaiting(key)
  if (own(key)?.value || shared(key)) keepDraft(key, null)
}

// This tab's name, which its reloads keep and an app that starts again does not.
export const thisTab = () => {
  try {
    if (!sessionStorage.getItem(TAB)) sessionStorage.setItem(TAB, Math.random().toString(36).slice(2))
    return sessionStorage.getItem(TAB)
  } catch { return null }
}

// Whether localStorage still has a write 2 seconds later. The key is this page's alone, so
// nothing another tab writes and no draft that was sent can look like a loss. A check writes
// to disk itself, so after a good one the next waits a minute, and then runs if any draft was
// written since.
let state = "fine", checking = null, resting = false, again = false
try { if (sessionStorage.getItem(TOLD)) state = "told" } catch { /* storage blocked */ }

const fail = () => {
  if (state !== "fine") return
  state = "failing"
  window.dispatchEvent(new CustomEvent("ontic:drafts-failing"))
}

const endCheck = () => {
  if (!checking) return
  clearTimeout(checking.timer)
  try { localStorage.removeItem(checking.key) } catch { /* storage blocked */ }
  checking = null
}

const checkWrites = () => {
  if (state !== "fine") return
  if (checking || resting) { again = true; return }
  again = false
  const mark = Date.now() + "-" + Math.random().toString(36).slice(2)
  const key = "ontic:check:" + mark
  localStorage.setItem(key, mark)
  const timer = setTimeout(() => {
    let back = null
    try { back = localStorage.getItem(key) } catch { /* storage blocked */ }
    // Another tab may just have emptied the store, and says so in a moment.
    if (back !== mark) {
      checking.timer = setTimeout(() => { endCheck(); fail() }, 200)
      return
    }
    endCheck()
    resting = true
    setTimeout(() => {
      resting = false
      try { if (again) checkWrites() } catch { fail() }
    }, CHECK_EVERY)
  }, CHECK_AFTER)
  checking = {key, timer}
}
// The flush starts a check, so the check ends after it.
window.addEventListener("pagehide", () => { flushDrafts(); endCheck() })
window.addEventListener("beforeunload", flushDrafts)
document.addEventListener("visibilitychange", () => {
  if (document.visibilityState === "hidden") flushDrafts()
})

// Another tab emptied localStorage, which is no loss: WebKit tells of none. This tab's copies
// go too, or they would bring back what was emptied, and a check under way starts over.
window.addEventListener("storage", event => {
  if (event.key !== null || event.storageArea !== localStorage) return
  for (const key of [...waiting.keys()]) stopWaiting(key)
  try {
    // Shared after the store was emptied and before this tab heard of it.
    for (const [key, at] of waited) if (sharedAt(key) === at) {
      localStorage.removeItem(key)
      localStorage.removeItem(TIME + key)
    }
  } catch { /* storage blocked */ }
  waited.clear()
  try {
    const keys = Array.from({length: sessionStorage.length}, (_, n) => sessionStorage.key(n))
    for (const key of keys) if (OURS.test(key)) sessionStorage.removeItem(key)
  } catch { /* storage blocked */ }
  if (!checking) return
  endCheck()
  try { checkWrites() } catch { fail() }
})

export const draftsFailing = () => state === "failing"

// They read it, so this tab does not say it again.
export const draftsTold = () => {
  state = "told"
  try { sessionStorage.setItem(TOLD, "1") } catch { /* storage blocked */ }
}

// A page that shows no field for a thread, such as Home, still hears what became of a
// message sent from it.
export const dropSent = ({thread, message_id}) => {
  const key = "ontic:draft:" + thread
  if (readDraft(key)?.id === message_id) dropDraft(key)
  try {
    const saved = JSON.parse(sessionStorage.getItem(key + ":restore") || "null")
    if (!Array.isArray(saved)) return
    const remaining = saved.filter(item => item.id !== message_id)
    if (remaining.length) sessionStorage.setItem(key + ":restore", JSON.stringify(remaining))
    else sessionStorage.removeItem(key + ":restore")
  } catch (_e) {}
}

// Words that come for a thread this page does not show wait in its draft, after what is there.
export const addToDraft = ({thread, text}) => {
  const key = "ontic:draft:" + thread
  const waited = readDraft(key)?.text
  const id = crypto.randomUUID ? crypto.randomUUID() : "m-" + Date.now() + "-" + Math.random().toString(16).slice(2)
  keepDraft(key, {id, text: waited ? waited + "\n\n" + text : text})
}

export const keepChips = ({thread, chips}) => {
  const key = "ontic:chips:" + thread
  if (chips.length) keepDraft(key, chips)
  else dropDraft(key)
}
