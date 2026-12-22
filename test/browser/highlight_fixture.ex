# Render the production fence and shown-file components on a fixture page.
# Build with mix assets.build. Link priv/static/assets as assets inside
# SH1_FIXTURE_DIR, run this file with mix run --no-start, and serve that directory.
# Open the page in playwright-cli and pass highlight.js to run-code.
alias Ontic.Look.{CSS, Seed}
alias OnticWeb.{Markdown, ThreadComponents}

render = fn source -> Markdown.to_html(source) end

examples = ~S"""
```elixir
def greet(name) do
  "Hello, #{name}"
end
```

```heex
<.button intent={:primary}>
  <%= if @ready, do: "Send" %>
  {@label}
</.button>
```

```sql
SELECT name, count(*) FROM agents
WHERE active = true
GROUP BY name;
```

```diff
@@ -1,2 +1,2 @@
- status: idle
+ status: ready
```

```bash
# Check staged changes
if git diff --cached --quiet; then
  printf '%s\n' 'Nothing staged'
fi
```
"""

output = System.fetch_env!("SH1_FIXTURE_DIR")

paths =
  for key <- ~w(lib state config logs downloads vault)a, do: {key, Path.join(output, "#{key}")}

Application.put_env(:ontic, Ontic.Paths, paths)
{:ok, _} = Task.Supervisor.start_link(name: Ontic.Ops.Disk.Tasks)
{:ok, _} = Ontic.Ops.Disk.start_link([])

file = Path.join(output, "pace.ex")

File.write!(file, ~S"""
defmodule Pace do
  def delay(lines), do: lines * 21
end
""")

shown_file =
  ThreadComponents.shown_files(%{
    __changed__: nil,
    entry: %{
      id: "shown-files",
      files: [%{path: file, from: 1, to: 3, name: "lib/pace.ex"}],
      missed: []
    }
  })
  |> Phoenix.HTML.Safe.to_iodata()

streaming = Markdown.to_html("```yaml\nmessage: |\n  first line\n\nnext: done\n", open: true)
folded = render.("```sql\n" <> Enum.map_join(1..32, "\n", &"SELECT #{&1};") <> "\n```")

edge_cases =
  [
    ~S'''
    ```exs
    data = """
    one < two

    three & four
    """
    ```
    ''',
    "```json\n" <> String.duplicate("1", 1001) <> "\ntrue\n```",
    "```unknown\nplain <text>\n```"
  ]
  |> Enum.join("\n\n")
  |> render.()

look = CSS.compile(Seed.tokens())

File.write!(Path.join(output, "index.html"), [
  """
  <!doctype html>
  <html lang="en">
    <head>
      <meta charset="utf-8">
      <meta name="viewport" content="width=device-width, initial-scale=1">
      <meta name="csrf-token" content="fixture">
      <title>Code examples</title>
      <link rel="icon" href="data:,">
      <link rel="stylesheet" href="/assets/css/app.css">
      <script defer src="/assets/js/app.js"></script>
      <style>#{look}</style>
    </head>
    <body class="bg-canvas text-ink font-sans">
      <main id="entries" class="mx-auto w-full max-w-(--o-layout-column) px-4 pt-3 pb-12 desk:px-6 desk:pb-10">
        <div id="examples" class="md-prose text-body text-ink">#{render.(examples)}</div>
  """,
  shown_file,
  """
        <section hidden>
          <div id="streaming" class="md-prose">#{streaming}</div>
          <div id="folded" class="md-prose">#{folded}</div>
          <div id="edge-cases" class="md-prose">#{edge_cases}</div>
        </section>
      </main>
    </body>
  </html>
  """
])
