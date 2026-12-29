// LiveView locks the element that pushes an event until the server answers. What the server
// draws meanwhile goes into a copy of that element, and a list in it loses rows or stands
// empty. So a hook on an element that holds a list of rows pushes from #push-aside, which
// holds nothing.
let aside = null

export const PushAside = {
  mounted() { aside = this },
  destroyed() { if (aside === this) aside = null },
}

// Answers as pushEvent and pushEventTo do. `target` is what pushEventTo takes. A push that a
// lost connection swallows is no error of the page, whoever waits for the answer still hears it.
export const pushAside = (event, payload = {}, target = null) => {
  const answer = target === null
    ? aside.pushEvent(event, payload)
    : aside.pushEventTo(target, event, payload)
  answer.catch(() => {})
  return answer
}
