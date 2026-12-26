// Drawings that were not sent, kept in this browser until they are
// (ontic.web.shell.req.annotation_drafts). IndexedDB holds pictures, which
// localStorage has no room for. A browser that refuses it only loses the copy.
const WEEK = 7 * 24 * 60 * 60 * 1000, KEEP = 5
const OPEN = "ontic:drawing"

const store = async (mode, act) => {
  const db = await new Promise((done, failed) => {
    const request = indexedDB.open("ontic-drawings", 1)
    request.onupgradeneeded = () => request.result.createObjectStore("drawings", {keyPath: "id"})
    request.onsuccess = () => done(request.result)
    request.onerror = () => failed(request.error)
  })
  try {
    return await new Promise((done, failed) => {
      const tx = db.transaction("drawings", mode)
      const request = act(tx.objectStore("drawings"))
      tx.oncomplete = () => done(request?.result)
      tx.onerror = tx.onabort = () => failed(tx.error)
    })
  } finally { db.close() }
}

const quietly = async act => { try { return await act() } catch (_) { return null } }

// The last one of its kind: a picture they drew on, or words on a selection.
export const newest = (except, words) => quietly(async () => {
  const all = (await store("readonly", s => s.getAll())).sort((a, b) => b.at - a.at)
  const old = all.filter((d, i) => i >= KEEP || Date.now() - d.at > WEEK)
  if (old.length) await store("readwrite", s => { old.forEach(d => s.delete(d.id)) })
  return all.find(d => d.id !== except && !!d.page.quote === words && !old.includes(d)) || null
})
export const read = id => quietly(() => store("readonly", s => s.get(id)))
export const keep = drawing => quietly(() => store("readwrite", s => s.put({...drawing, at: Date.now()})))
export const drop = id => quietly(() => store("readwrite", s => s.delete(id)))

// The drawing open in this tab, so a reload brings that one back.
export const opened = {
  get: () => { try { return sessionStorage.getItem(OPEN) } catch (_) { return null } },
  set: id => { try { id ? sessionStorage.setItem(OPEN, id) : sessionStorage.removeItem(OPEN) } catch (_) {} },
}
