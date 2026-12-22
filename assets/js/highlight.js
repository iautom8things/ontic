import hljs from "../vendor/hljs/core.js"
import bash from "../vendor/hljs/languages/bash.js"
import css from "../vendor/hljs/languages/css.js"
import diff from "../vendor/hljs/languages/diff.js"
import dockerfile from "../vendor/hljs/languages/dockerfile.js"
import elixir from "../vendor/hljs/languages/elixir.js"
import go from "../vendor/hljs/languages/go.js"
import ini from "../vendor/hljs/languages/ini.js"
import javascript from "../vendor/hljs/languages/javascript.js"
import json from "../vendor/hljs/languages/json.js"
import markdown from "../vendor/hljs/languages/markdown.js"
import python from "../vendor/hljs/languages/python.js"
import ruby from "../vendor/hljs/languages/ruby.js"
import rust from "../vendor/hljs/languages/rust.js"
import sql from "../vendor/hljs/languages/sql.js"
import typescript from "../vendor/hljs/languages/typescript.js"
import xml from "../vendor/hljs/languages/xml.js"
import yaml from "../vendor/hljs/languages/yaml.js"

function heex(hljs) {
  const quoted = [hljs.QUOTE_STRING_MODE, hljs.APOS_STRING_MODE]
  const braces = {begin: /\{/, end: /\}/, contains: ["self", ...quoted]}
  const expression = {...braces, subLanguage: "elixir"}
  const eex = {begin: /<%[=]?/, end: /%>/, subLanguage: "elixir", contains: quoted}
  const html = xml(hljs)

  return {
    ...html,
    name: "HEEx",
    aliases: ["eex"],
    contains: [
      hljs.COMMENT(/<%!--/, /--%>/),
      eex,
      expression,
      {
        begin: /<\/?(?=[.A-Za-z])/, end: /\/?>/, scope: "tag",
        contains: [
          expression,
          eex,
          ...quoted,
          {match: /[.\w:-]+(?=\s*=)/, scope: "attr"},
          {match: /[.\w:-]+/, scope: "name"},
        ],
      },
      ...html.contains,
    ],
  }
}

for (const [name, grammar] of Object.entries({
  bash, css, diff, dockerfile, elixir, go, heex, ini, javascript, json,
  markdown, python, ruby, rust, sql, typescript, xml, yaml,
})) hljs.registerLanguage(name, grammar)

for (const [languageName, aliases] of Object.entries({
  bash: ["sh", "zsh", "shell"],
  elixir: ["ex", "exs"],
  ini: ["toml"],
  javascript: ["js"],
  markdown: ["md"],
  python: ["py"],
  ruby: ["rb"],
  rust: ["rs"],
  typescript: ["ts"],
  xml: ["html"],
  yaml: ["yml"],
})) hljs.registerAliases(aliases, {languageName})

const blockSelector = ".md-code pre > code"
const languageSelector = `${blockSelector}[class*="language-"]`
const cache = new Map()
const painted = new WeakMap()
const maxEntries = 500
const maxLineLength = 1000

function contentHash(key) {
  let hash = 2166136261
  for (let index = 0; index < key.length; index++) {
    hash = Math.imul(hash ^ key.charCodeAt(index), 16777619)
  }
  return (hash >>> 0).toString(36)
}

// Highlight.js emits escaped text and nested spans. Close and reopen any
// spans crossing a newline so each original DOM line can keep its own box.
function splitHighlighted(html) {
  const open = []
  const spanTag = /<span class="[^"]*">|<\/span>/g
  return html.split("\n").map(line => {
    const start = open.join("")
    for (const tag of line.matchAll(spanTag)) {
      if (tag[0] === "</span>") open.pop()
      else open.push(tag[0])
    }
    return line.replace(spanTag, "") ? start + line + "</span>".repeat(open.length) : null
  })
}

function highlightLines(language, lines) {
  const highlighted = []
  let start = 0

  // An oversized line breaks the run. The lexer never sees that line.
  for (let end = 0; end <= lines.length; end++) {
    if (end < lines.length && lines[end].length <= maxLineLength) continue
    if (end > start) {
      const text = lines.slice(start, end).join("\n")
      const {value} = hljs.highlight(text, {language})
      for (const line of splitHighlighted(value)) highlighted.push(line)
    }
    if (end < lines.length) highlighted.push(null)
    start = end + 1
  }

  return highlighted
}

function paint(code) {
  const previous = painted.get(code)
  const language = [...code.classList].find(name => name.startsWith("language-"))?.slice(9).toLowerCase()
  // An unknown name can resolve to an inherited member of the alias table.
  const supported = language && hljs.getLanguage(language)?.contains

  if (!supported || !code.matches(".md-code:not([data-open]) pre > code")) {
    if (previous) {
      for (const line of code.children) {
        if (line.matches("span.l") && line.childElementCount) line.textContent = line.textContent
      }
      delete code.dataset.highlightHash
      painted.delete(code)
    }
    return
  }

  const nodes = [...code.children]
  if (!nodes.length || !nodes.every(line => line.matches("span.l"))) return

  const lines = nodes.map(line => line.textContent === "\n" ? "" : line.textContent)
  const key = language + "\0" + lines.join("\n")
  const sameSource = previous?.key === key
  const hash = sameSource ? previous.hash : contentHash(key)
  if (sameSource && nodes.every((line, index) => {
    const html = previous.html[index]
    return html === null ? !line.childElementCount : line.innerHTML === html
  })) {
    if (code.dataset.highlightHash !== hash) code.dataset.highlightHash = hash
    return
  }

  const highlighted = cache.get(key) ?? (sameSource ? previous.html : highlightLines(language, lines))
  cache.delete(key)
  cache.set(key, highlighted)
  if (cache.size > maxEntries) cache.delete(cache.keys().next().value)

  const html = nodes.map((line, index) => {
    if (lines[index].length > maxLineLength) {
      if (line.childElementCount) line.textContent = lines[index]
      return null
    }

    const fragment = highlighted[index] ?? "\n"
    if (line.innerHTML !== fragment) line.innerHTML = fragment
    return line.innerHTML
  })

  code.dataset.highlightHash = hash
  painted.set(code, {key, hash, html})
}

export function observeCode() {
  const visible = new WeakSet()
  const observed = new WeakMap()
  const observersByRoot = new WeakMap()
  let viewportObserver = null
  let mutationObserver = null

  const getObserver = root => {
    if (typeof IntersectionObserver !== "function") return null
    if (!root) {
      if (!viewportObserver) {
        viewportObserver = new IntersectionObserver(onIntersect, {rootMargin: "300px"})
      }
      return viewportObserver
    }
    let io = observersByRoot.get(root)
    if (!io) {
      io = new IntersectionObserver(onIntersect, {root, rootMargin: "300px"})
      observersByRoot.set(root, io)
    }
    return io
  }

  function onIntersect(entries) {
    let paintedAny = false
    for (const entry of entries) {
      const code = entry.target
      if (entry.isIntersecting) {
        visible.add(code)
        if (code.isConnected) {
          paint(code)
          paintedAny = true
        }
      } else {
        visible.delete(code)
      }
    }
    if (paintedAny && mutationObserver) mutationObserver.takeRecords()
  }

  const track = code => {
    if (!code.isConnected) return
    const io = getObserver(code.closest("#main"))
    if (!io) {
      paint(code)
      return
    }
    const existing = observed.get(code)
    if (existing === io) return
    if (existing) existing.unobserve(code)
    observed.set(code, io)
    io.observe(code)
  }

  const untrack = node => {
    if (node.nodeType !== Node.ELEMENT_NODE) return
    const drop = code => {
      const io = observed.get(code)
      if (io) {
        io.unobserve(code)
        observed.delete(code)
      }
      visible.delete(code)
    }
    if (node.matches(blockSelector)) drop(node)
    node.querySelectorAll(blockSelector).forEach(drop)
  }

  mutationObserver = new MutationObserver(records => {
    const added = new Set()
    const changed = new Set()

    for (const record of records) {
      const target = record.target.nodeType === Node.ELEMENT_NODE ? record.target : record.target.parentElement
      if (record.type === "attributes") {
        if (record.attributeName === "data-open" && target.matches(".md-code")) {
          target.querySelectorAll(languageSelector).forEach(code => changed.add(code))
        } else if (target.matches(blockSelector)) {
          changed.add(target)
        }
        continue
      }

      for (const node of record.removedNodes) untrack(node)

      const code = target?.closest(blockSelector)
      if (code) {
        changed.add(code)
        continue
      }
      for (const node of record.addedNodes) {
        if (node.nodeType !== Node.ELEMENT_NODE) continue
        if (node.matches(languageSelector)) added.add(node)
        node.querySelectorAll(languageSelector).forEach(el => added.add(el))
      }
    }

    for (const code of added) track(code)
    let paintedAny = false
    for (const code of changed) {
      if (!code.isConnected) continue
      track(code)
      if (typeof IntersectionObserver !== "function" || visible.has(code)) {
        paint(code)
        paintedAny = true
      }
    }
    if (paintedAny) mutationObserver.takeRecords()
  })

  document.querySelectorAll(languageSelector).forEach(track)
  mutationObserver.observe(document.body, {
    subtree: true, childList: true, characterData: true, attributes: true,
    attributeFilter: ["class", "data-open", "data-highlight-hash"],
  })
}
