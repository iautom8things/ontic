// Run with playwright-cli run-code on a signed-in lane. Exercise both hooks
// with a controlled patch so the check needs no remote peers or session history.
async page => page.evaluate(() => {
  const keys = window.liveSocket.getHookDefinition("OnticWeb.ShellComponents.Keys")
  const palette = window.liveSocket.getHookDefinition("OnticWeb.PaletteComponents.Palette")
  const root = document.createElement("div")
  root.innerHTML = `<div id="palette-content" data-query="test">
    <input id="palette-query" value="test"><section id="palette-places"></section>
    <section id="palette-group-test"></section></div>`
  document.body.append(root)
  const hook = {...palette, el: root.firstElementChild}
  const group = root.querySelector("#palette-group-test")
  const query = root.querySelector("input")
  const row = id => `<div data-palette-row id="${id}"><button></button></div>`
  const action = id => `<div data-palette-row data-expand id="${id}"><button></button></div>`
  const check = id => {
    if (query.getAttribute("aria-activedescendant") !== id ||
        group.querySelector("[aria-selected=true]")?.id !== id) throw Error("Expected " + id)
  }
  const patch = html => {
    hook.beforeUpdate()
    group.innerHTML = html
    hook.updated()
  }
  const expand = (results, id, next) => {
    patch(results + action(id))
    query.focus()
    keys.paletteKey("ArrowUp", root)
    check(id)
    group.addEventListener("click", () => patch(next), {once: true})
    keys.paletteKey("Enter", root)
  }
  hook.mounted()
  try {
    const five = [1, 2, 3, 4, 5].map(i => row("match-" + i)).join("")
    expand(five, "show-all", five + row("six") + row("seven"))
    check("six")
    query.dispatchEvent(new Event("input"))
    const remote = five + row("project")
    expand(remote, "more", remote + action("more"))
    check("more")
    patch(five + row("thread") + row("project"))
    check("thread")

    query.dispatchEvent(new Event("input"))
    expand(five, "more", five + row("six") + action("more"))
    check("six")
    keys.paletteKey("ArrowDown", root)
    check("more")
    patch(five + row("six"))
    check("six")
  } finally {
    hook.destroyed()
    root.remove()
  }
})
