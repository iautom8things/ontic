// The source of a fence, one line per span (OnticWeb.Markdown).
export const codeText = button =>
  [...(button.closest(".md-code")?.querySelectorAll(".l") || [])].map(l => l.textContent === "\n" ? "" : l.textContent).join("\n")
