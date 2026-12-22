// Run in a named playwright-cli session on the page from highlight_fixture.ex.
async page => {
  const errors = []
  const recordError = error => errors.push(String(error))
  const recordConsole = message => {
    if (message.type() === "error" || message.type() === "warning") errors.push(message.text())
  }
  page.on("pageerror", recordError)
  page.on("console", recordConsole)

  try {
    await page.reload()
    await page.context().grantPermissions(["clipboard-read", "clipboard-write"])
    const result = await page.evaluate(async () => {
      const check = (truth, label) => {
        if (!truth) throw new Error(label)
      }
      const nextFrame = () => new Promise(requestAnimationFrame)
      const selected = selector => document.querySelector(selector)
      const token = '[class*="hljs-"]'

      for (const [language, expected] of Object.entries({
        elixir: ".hljs-keyword", heex: ".hljs-name", sql: ".hljs-keyword",
        diff: ".hljs-addition", bash: ".hljs-comment",
      })) {
        const code = selected(`#examples .language-${language}`)
        check(code?.querySelector(expected), `Missing color for ${language}`)
        const colored = getComputedStyle(code.querySelector(expected)).color
        check(colored !== getComputedStyle(code).color, `Missing theme CSS for ${language}`)
      }
      check(selected("#examples .language-heex .hljs-keyword")?.textContent === "if", "HEEx Elixir")
      check(selected("#shown-files [data-file] .hljs-title"), "Shown file was not colored")

      const edge = selected("#edge-cases")
      const [multi, long, unknown] = edge.querySelectorAll("code")
      check(multi.children[1].querySelector(".hljs-string"), "Multiline string lost its color")
      check(multi.children[2].textContent === "\n", "Blank line lost its height")
      check(multi.children[3].querySelector(".hljs-string").textContent === "three & four", "Unbalanced span")
      check(!long.firstElementChild.querySelector(token), "Oversized line was colored")
      check(long.lastElementChild.querySelector(token), "Short line after oversized line was skipped")
      check(!unknown.querySelector(token) && unknown.textContent === "plain <text>", "Unknown language changed")

      selected("#streaming").parentElement.hidden = false
      const stream = selected("#streaming .md-code")
      const [line, , blank] = stream.querySelectorAll(".l")
      const before = stream.getBoundingClientRect().height
      const blankHeight = blank.getBoundingClientRect().height
      check(stream.hasAttribute("data-open") && !line.querySelector(token), "Open fence was colored")
      check(blankHeight > 0, "Open fence blank line had no height")
      stream.removeAttribute("data-open")
      await nextFrame()
      const delta = stream.getBoundingClientRect().height - before
      check(line.querySelector(token) && delta === 0, `Closing fence changed block height by ${delta}px`)
      check(blank.textContent === "\n" && blank.getBoundingClientRect().height === blankHeight,
        "Closing fence collapsed the blank line after a YAML block scalar")
      check(line === stream.querySelector(".l"), "Original line span was replaced")

      const code = stream.querySelector("code")
      const hash = code.dataset.highlightHash
      line.textContent = line.textContent
      await nextFrame()
      check(line.querySelector(token) && hash === code.dataset.highlightHash, "Patch lost syntax colors")
      const keyword = line.querySelector(token)
      code.removeAttribute("data-highlight-hash")
      await nextFrame()
      check(keyword === line.querySelector(token) && code.dataset.highlightHash === hash, "Unchanged markup was rewritten")

      const folded = selected("#folded .md-code")
      const visibleLines = () => [...folded.querySelectorAll(".l")].filter(line => line.offsetHeight).length
      check(visibleLines() === 20, "Fence did not fold at 30 lines")
      folded.querySelector("[data-show-all]").click()
      check(visibleLines() === 32 && folded.querySelector(".md-x .hljs-keyword"), "Show all lost colored lines")

      const copies = [
        [folded, Array.from({length: 32}, (_, index) => `SELECT ${index + 1};`).join("\n")],
        [multi.closest(".md-code"), 'data = """\none < two\n\nthree & four\n"""'],
        [stream, "message: |\n  first line\n\nnext: done"],
        [selected("#shown-files .md-code"), "defmodule Pace do\n  def delay(lines), do: lines * 21\nend"],
      ]
      for (const [block, expected] of copies) {
        block.querySelector("[data-copy-code]").click()
        check(await navigator.clipboard.readText() === expected, "Copy changed the plain text")
      }

      selected("#streaming").parentElement.hidden = true
      check(document.documentElement.scrollWidth === innerWidth, "Page scrolls sideways")
      return {closingHeightShiftPx: delta, foldedLines: 20, expandedLines: 32, copyMatchesSource: true}
    })
    if (errors.length) throw new Error(errors.join("\n"))
    return result
  } finally {
    page.off("pageerror", recordError)
    page.off("console", recordConsole)
  }
}
