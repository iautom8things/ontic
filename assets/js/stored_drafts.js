// The copies the browser keeps of a thread's draft. A page that shows no field for that
// thread, such as Home, still hears what became of a message sent from it.
export const dropSent = ({thread, message_id}) => {
  const key = "ontic:draft:" + thread
  try {
    if (JSON.parse(localStorage.getItem(key) || "null")?.id === message_id) localStorage.removeItem(key)
    const saved = JSON.parse(sessionStorage.getItem(key + ":restore") || "null")
    if (!Array.isArray(saved)) return
    const remaining = saved.filter(item => item.id !== message_id)
    if (remaining.length) sessionStorage.setItem(key + ":restore", JSON.stringify(remaining))
    else sessionStorage.removeItem(key + ":restore")
  } catch (_e) {}
}

export const keepChips = ({thread, chips}) => {
  const key = "ontic:chips:" + thread
  if (chips.length) localStorage.setItem(key, JSON.stringify(chips))
  else localStorage.removeItem(key)
}
