// A widget's sandboxed frame as its page talks to it (OnticWeb.PartComponents). Every load gets a
// fresh port and nonce in one hello, and what comes back is a stranger's: a message without the
// current nonce is from a stale load and drops. Every load says hello. The widget's own document
// answers ready from its bridge, and one that stays silent for 2 seconds is `gone`, which can
// also mean a failed GET.
import {heard, joined, left} from "./framed_ink.js"
import {frameKeys} from "./shortcuts.js"

export const pageTheme = () => {
  const theme = document.documentElement.dataset.theme
  if (theme === "light" || theme === "dark") return theme
  return matchMedia("(prefers-color-scheme: dark)").matches ? "dark" : "light"
}

export class WidgetFrame {
  // `on` may hold height, pick, pickCancel and gone.
  constructor(frame, on = {}) {
    this.frame = frame
    this.on = on
    this.theme = pageTheme()
    frame.style.colorScheme = this.theme
    this.look = () => this.post({type: "look", css: document.getElementById("ontic-look")?.textContent || ""})
    window.addEventListener("ontic:look", this.look)
    this.keys = () => this.post({type: "keys", value: frameKeys()})
    window.addEventListener("ontic:shortcuts-changed", this.keys)
    frame.addEventListener("load", () => this.hello())
  }

  hello() {
    this.leave()
    const {frame, on} = this
    delete frame.dataset.typed
    if (!frame.hasAttribute("src")) return
    const timer = this.timer = setTimeout(() => { this.leave(); on.gone?.() }, 2000)
    const focused = name => { if (document.activeElement === frame) window.dispatchEvent(new CustomEvent(name)) }
    const says = {
      ready: () => clearTimeout(timer),
      height: d => { if (typeof d.value === "number") on.height?.(d.value) },
      pick: d => on.pick?.(d),
      pick_cancel: () => on.pickCancel?.(),
      typed: () => { frame.dataset.typed = "" },
      search: () => focused("ontic:search"),
      snap: () => focused("ontic:snap"),
      shortcuts: () => focused("ontic:shortcuts"),
      parts: d => heard(frame, d),
      boxes: d => heard(frame, d),
    }
    const channel = new MessageChannel(), nonce = crypto.randomUUID()
    channel.port1.onmessage = ({data}) => {
      if (data && data.nonce === nonce && typeof data.type === "string" && Object.hasOwn(says, data.type)) says[data.type](data)
    }
    this.port = channel.port1
    frame.contentWindow?.postMessage({type: "ontic:hello", nonce, theme: this.theme, keys: frameKeys()}, "*", [channel.port2])
    joined(frame, m => this.post(m))
  }

  post(message) { this.port?.postMessage(message) }

  paint(theme) {
    this.theme = theme
    this.frame.style.colorScheme = theme
    this.post({type: "theme", value: theme})
  }

  // Ends the talk. The next load starts a new one.
  leave() {
    clearTimeout(this.timer)
    left(this.frame)
    this.port?.close()
    this.port = null
  }

  end() {
    this.leave()
    window.removeEventListener("ontic:look", this.look)
    window.removeEventListener("ontic:shortcuts-changed", this.keys)
  }
}
