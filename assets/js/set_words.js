// Changes the words of `el` in the text that is there. Safari drops a click when the text under the
// pointer was replaced by a new one between press and release, so words that change by themselves
// on something that takes a click go through here.
export const setWords = (el, words) => {
  const text = el.childNodes.length === 1 && el.firstChild.nodeType === Node.TEXT_NODE && el.firstChild
  if (text) {
    if (text.data !== words) text.data = words
  } else if (el.textContent !== words) el.textContent = words
}
