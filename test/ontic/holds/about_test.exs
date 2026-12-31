defmodule Ontic.Holds.AboutTest do
  use Ontic.DataCase, async: true

  @moduletag :runtime

  alias Ontic.{Attachments, Holds, Projects, Tools}
  alias Ontic.Holds.About
  alias Ontic.ToolsHelpers

  @png Base.decode64!(
         "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="
       )

  defmodule Stored do
    # What the program wrote down about a widget and a chart it showed.
    def history(%{"id" => "slow"}) do
      receive do
        :never -> {:ok, []}
      end
    end

    def history(%{"id" => "stopped"}), do: Process.exit(self(), :kill)

    def history(%{"id" => "path", "path" => path}) do
      input = %{"kind" => "html", "spec" => %{"title" => "Page", "path" => path}}
      sha256 = Base.encode16(:crypto.hash(:sha256, File.read!(path)), case: :lower)
      tool = tool("c-3", input, "p-dddddddddddddddd", %{source: %{path: path, sha256: sha256}})
      at = DateTime.to_iso8601(DateTime.utc_now())
      {:ok, [%{role: :assistant, message_id: "m-2", text: "", at: at, tools: [tool]}]}
    end

    def history(_pointer) do
      chart = %{
        "mark" => "bar",
        "title" => "Orders by day",
        "data" => %{"values" => [%{"day" => "Mon", "n" => 3}, %{"day" => "Tue", "n" => 5}]},
        "encoding" => %{
          "x" => %{"field" => "day", "type" => "nominal"},
          "y" => %{"field" => "n", "type" => "quantitative"}
        }
      }

      widget = %{"title" => "Queue layout", "html" => "<p>queue</p>", "inherit_theme" => true}

      tools = [
        tool("c-1", %{"kind" => "html", "spec" => widget}, "p-aaaaaaaaaaaaaaaa"),
        tool("c-2", %{"kind" => "chart", "spec" => chart}, "p-bbbbbbbbbbbbbbbb")
      ]

      at = DateTime.to_iso8601(DateTime.utc_now())
      {:ok, [%{role: :assistant, message_id: "m-1", text: "", at: at, tools: tools}]}
    end

    defp tool(id, input, ref, more \\ %{}),
      do: %{
        call_id: id,
        name: "mcp__ontic__thread_show_part",
        input: input,
        output: Jason.encode!(Map.put(more, :part_ref, ref))
      }
  end

  defmodule Planted do
    @behaviour Ontic.Secrets
    @impl Ontic.Secrets
    def screen(text, _opts) do
      case :binary.match(text, "PLANTED") do
        :nomatch -> :clean
        {at, length} -> {:found, [%{kind: "api_key", start: at, length: length}]}
      end
    end
  end

  setup do
    ToolsHelpers.clean_secrets(%{})
    Ontic.TestEnv.put(Ontic.Harness, modules: %{claude: Stored})
    %{pm: pm} = ToolsHelpers.seed!()
    cwd = Ontic.TestTmp.dir!("about")
    File.write!(Path.join(cwd, "home.png"), @png)
    File.write!(Path.join(cwd, "plan.html"), "<h1>The plan</h1>")

    session =
      ToolsHelpers.session!(pm, %{harness: :claude, cwd: cwd, pointer: %{"id" => "s-1"}})

    %{pm: pm, cwd: cwd, session: session, ctx: Tools.Context.for_session(session)}
  end

  defp ask(ctx, about) do
    {:ok, answer} =
      Tools.call(ctx, "decisions.ask", %{
        "topic" => "The new Home",
        "question" => "Should it go in?",
        "options" => [%{"label" => "Yes"}, %{"label" => "No"}],
        "about" => about
      })

    {answer, About.items(Holds.get(answer.hold_id))}
  end

  @tag spec: "ontic.attention.question_shows"
  test "a decision keeps its own copy of the pictures, pages and links it is about",
       %{ctx: ctx, cwd: cwd} do
    url = "https://github.com/acme/ledger/pull/41"
    {answer, items} = ask(ctx, ["home.png", Path.join(cwd, "plan.html"), url])
    File.rm_rf!(cwd)

    refute Map.has_key?(answer, :not_attached)
    assert [%{"kind" => "image", "name" => "home.png"} = image, page, link] = items
    assert {:ok, @png, "image/png"} = Attachments.read(image["id"], false)
    assert %{"kind" => "html", "name" => "plan.html"} = page
    assert {:ok, %{kind: :html, html: "<h1>The plan</h1>"}} = About.part(page)
    assert link == %{"kind" => "link", "url" => url, "name" => "acme/ledger #41"}

    # The id of a picture shown before names it too.
    assert {_answer, [%{"kind" => "image"} = again]} = ask(ctx, [image["id"]])
    assert again["id"] == image["id"]
  end

  @tag spec: "ontic.attention.question_shows"
  test "a page of Ontic is a button with the words of the agent, or the name of the page",
       %{ctx: ctx, pm: pm} do
    [chat, hidden] =
      for {name, domain, title} <- [
            {"Harbor", :work, "Paint the pier"},
            {"Garden", :personal, "Plant the beds"}
          ] do
        slug = String.downcase(name)
        {:ok, project} = Projects.create(:owner, %{name: name, slug: slug, domain: domain})
        {:ok, thread} = Ontic.Threads.create(project, %{title: title}, by: :owner)
        "/chat/" <> thread.id
      end

    page = &%{"kind" => "page", "page" => &1, "name" => &2}

    {answer, items} = ask(ctx, ["[Open the machines](/instances)", "/settings", chat])
    refute Map.has_key?(answer, :not_attached)

    assert items == [
             page.("/instances", "Open the machines"),
             page.("/settings", "Open Settings"),
             page.(chat, "Open Paint the pier")
           ]

    # What a work thread may not see reads as what is not there.
    work = ToolsHelpers.session!(pm, %{harness: :claude, domain: :work})

    given = [
      "[Open it](#{hidden})",
      "[Open it](/chat/#{Ecto.UUID.generate()})",
      "[Open it](/instances/nowhere/chat/t-1)"
    ]

    {gone, missing} = About.attach(work, given)
    why = "it is no page that opens from here"

    assert for(item <- gone, do: {item["kind"], item["name"], item["why"]}) ==
             List.duplicate({"gone", "Open it", why}, 3)

    assert length(missing) == 3
    refute inspect({gone, missing}) =~ "beds"
  end

  @tag spec: "ontic.attention.question_shows"
  test "a work login links the threads of the personal project it works in, and of no other" do
    [{pm, own}, {_other, closed}] =
      for name <- ["Garden", "Cellar"] do
        slug = String.downcase(name)
        {:ok, project} = Projects.create(:owner, %{name: name, slug: slug, domain: :personal})
        {:ok, thread} = Ontic.Threads.create(project, %{title: "#{name} plan"}, by: :owner)

        {:ok, %{agent: agent}} =
          Ontic.Agents.create(:owner, %{
            slug: slug <> "-pm",
            name: name,
            kind: :chat,
            project_id: project.id,
            harness: :claude,
            model: "opus",
            profile: "work",
            permission: :ask
          })

        {agent, "/chat/" <> thread.id}
      end

    session = ToolsHelpers.session!(pm, %{harness: :claude, profile: "work", domain: :work})
    assert Tools.Context.work?(Tools.Context.for_session(session))

    assert {[%{"kind" => "page", "name" => "Open Garden plan"}, project, gone], [_why]} =
             About.attach(session, [own, "/projects/garden", closed])

    assert %{"kind" => "page", "name" => "Open Garden"} = project
    assert %{"kind" => "gone"} = gone
    refute inspect(gone) =~ "Cellar"

    # A personal login reads both.
    session =
      ToolsHelpers.session!(pm, %{harness: :claude, profile: "personal", domain: :personal})

    assert {[%{"name" => "Open Garden plan"}, %{"name" => "Open Cellar plan"}], []} =
             About.attach(session, [own, closed])
  end

  @tag spec: "ontic.attention.question_shows"
  test "a widget and a chart shown before are kept by their part_ref", %{ctx: ctx} do
    {_answer, [widget, chart]} = ask(ctx, ["p-aaaaaaaaaaaaaaaa", "p-bbbbbbbbbbbbbbbb"])

    assert {:ok, %{kind: :html, html: "<p>queue</p>", title: "Queue layout", inherit_theme: true}} =
             About.part(widget)

    assert {:ok, %{kind: :chart, title: "Orders by day", points: points}} = About.part(chart)
    assert Enum.map(points, &{&1.x, &1.y}) == [{"Mon", 3}, {"Tue", 5}]
  end

  @tag spec: "ontic.attention.question_shows"
  test "what cannot be attached is named and the question opens without it", %{ctx: ctx} do
    given = ["gone.png", "p-cccccccccccccccc", %{"path" => "home.png"}, 7]
    {answer, items} = ask(ctx, given)

    assert [gone, earlier, %{"name" => "home.png"}, _seven] = items
    assert %{"name" => "gone.png", "why" => "the file is no longer there"} = gone

    assert %{"name" => "Something it showed earlier", "why" => "this thread did not show it"} =
             earlier

    assert ["gone.png: " <> _, "p-cccccccccccccccc: " <> _, "7: " <> _] = answer.not_attached

    {answer, items} = ask(ctx, for(n <- 1..8, do: "https://example.com/#{n}"))
    assert length(items) == About.max()
    assert length(answer.not_attached) == 2
  end

  @tag spec: "ontic.attention.question_shows"
  test "a harness's own question shows what its words name", %{session: session} do
    questions = [
      %{
        "id" => "q",
        "question" =>
          "Does home.png look right, or p-aaaaaaaaaaaaaaaa? See https://example.com/a.",
        "options" => [%{"label" => "The picture", "description" => "As in (missing/other.png)."}]
      }
    ]

    assert About.named(questions) ==
             ["https://example.com/a", "home.png", "p-aaaaaaaaaaaaaaaa", "missing/other.png"]

    assert About.named([%{"question" => "Which color, v1.2 or e.g. blue?"}]) == []

    row = %{agent_id: session.agent_id, session_id: session.id, project_id: nil}
    call = %{tool: "AskUserQuestion", tool_use_id: "t-1", questions: questions}
    {:ok, hold} = Holds.open_question(row, call, "req-1")
    assert ["link", "image", "html"] = hold |> About.items() |> Enum.map(& &1["kind"])
  end

  @tag spec: "ontic.attention.question_shows"
  test "the card says why a file is missing, and names its files without their folders",
       %{ctx: ctx, cwd: cwd} do
    [home, big, page] = for name <- ["home.png", "big.png", "none.html"], do: Path.join(cwd, name)
    File.write!(big, :binary.copy("x", Attachments.max_bytes() + 1))
    {answer, [_home | missing]} = ask(ctx, [home, big, page])

    assert Enum.map(missing, &{&1["name"], &1["why"]}) == [
             {"big.png", "it is too big"},
             {"none.html", "the file is no longer there"}
           ]

    hold = Holds.get(answer.hold_id)
    text = "Should #{home} replace #{big}, or #{cwd}/other.png?"
    assert About.words(text, hold) == "Should home.png replace big.png, or #{cwd}/other.png?"
  end

  @tag spec: "ontic.attention.question_shows"
  test "Markdown and text files are kept as they were, and nothing that can hold secrets",
       %{ctx: ctx, cwd: cwd} do
    for {name, text} <- [
          {"notes.md", "# Notes"},
          {"run.log", "ok ✓"},
          {".env", "A=1"},
          {"long.txt", String.duplicate("x", 500_001)},
          {"blob.bin", <<0, 255>>},
          {"empty.txt", ""}
        ],
        do: File.write!(Path.join(cwd, name), text)

    names = ["notes.md", Path.join(cwd, "run.log"), ".env", "long.txt", "blob.bin", "empty.txt"]
    {answer, [notes, log | missing]} = ask(ctx, names)
    File.rm_rf!(cwd)

    assert %{"kind" => "markdown", "name" => "notes.md"} = notes
    assert About.load(notes, nil) == {:ok, %{kind: :markdown, text: "# Notes"}}
    assert %{"kind" => "text", "name" => "run.log"} = log
    assert About.load(log, nil) == {:ok, %{kind: :text, text: "ok ✓"}}

    assert Enum.map(missing, & &1["why"]) == [
             "it can hold secrets",
             "it is too big",
             "Ontic cannot show this kind of file",
             "it is empty"
           ]

    assert length(answer.not_attached) == 4
    refute Enum.any?(missing, &About.opens?/1)
    assert About.named([%{"question" => "Is docs/plan.md right?"}]) == ["docs/plan.md"]
  end

  @tag spec: "ontic.attention.question_shows"
  test "a work thread copies nothing personal, whatever link leads there",
       %{pm: pm, cwd: cwd} do
    temp = Path.join(cwd, "kept")
    File.write!(temp, "# Private")
    owner = {:personal, Ecto.UUID.generate()}
    {:ok, note} = Attachments.put_file(owner, temp, "note.md")
    {:ok, picture} = Attachments.put(owner, @png, "home.png")
    File.write!(temp, "<p>private</p>")
    {:ok, page} = Attachments.put_file(owner, temp, "page.html")

    links =
      for {name, ref} <- [{"a.md", note}, {"b.png", picture}, {"c.html", page}] do
        link = Path.join(cwd, name)
        File.ln_s!(ref.path, link)
        link
      end

    session = ToolsHelpers.session!(pm, %{harness: :claude, cwd: cwd, domain: :work})
    given = [note.path | links]
    {items, missing} = About.attach(session, given)
    assert length(missing) == 4

    for item <- items,
        do: assert(item["why"] == "it is personal, and this thread is for work")

    # Nor a widget that the thread showed from such a file.
    for {path, copied} <- [{Path.join(cwd, "plan.html"), true}, {List.last(links), false}] do
      pointer = %{"id" => "path", "path" => path}
      login = %{harness: :claude, cwd: cwd, domain: :work, pointer: pointer}
      {[item], _missing} = About.attach(ToolsHelpers.session!(pm, login), ["p-dddddddddddddddd"])
      if copied, do: assert(item["kind"] == "html"), else: assert(item["why"] =~ "it is personal")
    end

    # What came to this very thread is its own.
    File.write!(temp, "# Mine")
    {:ok, mine} = Attachments.put_file(Attachments.scope(session), temp, "mine.md")
    assert {[%{"kind" => "markdown"}], []} = About.attach(session, [mine.path])

    # Nor when an older card's file is opened later, here or for a linked machine.
    old = for path <- given, do: %{"kind" => "gone", "name" => "a.md", "path" => path}
    hold = %Holds.Hold{session_id: session.id, payload: %{"about" => old}}

    for n <- 0..3 do
      assert {:error, words} = About.open(hold, n)
      assert words =~ "it is personal"
    end
  end

  @tag spec: "ontic.attention.question_shows"
  test "a personal project is closed to work also when its saved folder goes through a link",
       %{pm: pm, cwd: cwd} do
    folder = Ontic.TestTmp.dir!("personal-project")
    File.write!(Path.join(folder, "plan.md"), "# Private")
    saved = Path.join(Ontic.TestTmp.dir!("personal-link"), "garden")
    File.ln_s!(folder, saved)

    {:ok, _project} =
      Ontic.Projects.create(:owner, %{name: "Garden plans", domain: :personal, workdir: saved})

    link = Path.join(cwd, "a.md")
    File.ln_s!(Path.join(saved, "plan.md"), link)
    {:ok, real} = Ontic.Files.realpath(link)

    session = ToolsHelpers.session!(pm, %{harness: :claude, cwd: cwd, domain: :work})
    {items, _missing} = About.attach(session, [link, real])
    assert [%{"why" => "it is personal" <> _}, %{"why" => "it is personal" <> _}] = items
  end

  @tag spec: "ontic.attention.question_shows"
  test "text that begins like a PDF is checked for secrets as any text is",
       %{session: session, cwd: cwd} do
    Ontic.TestEnv.put(Ontic.Secrets, impl: Planted)
    for name <- ["a.md", "b.txt"], do: File.write!(Path.join(cwd, name), "%PDF-1.7 PLANTED")

    {[markdown, text], []} = About.attach(session, ["a.md", "b.txt"])
    assert {:ok, %{kind: :markdown, text: "%PDF-1.7 [redacted]"}} = About.load(markdown, nil)
    assert {:ok, %{kind: :text, text: "%PDF-1.7 [redacted]"}} = About.load(text, nil)

    # Without a check nothing is kept.
    ToolsHelpers.unfinished_secrets()
    {items, [_, _]} = About.attach(session, ["a.md", "b.txt"])
    for item <- items, do: assert(item["why"] == "it could not be checked for secrets")
  end

  @tag spec: "ontic.attention.question_shows"
  test "a file that an older card could not show opens as it is now", %{ctx: ctx, cwd: cwd} do
    {answer, _items} = ask(ctx, [])
    path = Path.join(cwd, "plan.md")
    old = %{"kind" => "gone", "name" => "plan.md", "path" => path}
    secret = %{"kind" => "gone", "name" => ".env", "path" => Path.join(cwd, ".env")}
    known = Map.put(old, "why", "it is too big")
    hold = Holds.get(answer.hold_id)
    hold = %{hold | payload: Map.put(hold.payload, "about", [old, secret, known])}

    assert Enum.map(About.items(hold), &About.opens?/1) == [true, false, false]

    assert About.open(hold, 0) ==
             {:error, "plan.md cannot be shown here: the file is no longer there."}

    File.write!(path, "# Plan")
    assert {:ok, %{"kind" => "markdown"} = item} = About.open(hold, 0)
    assert {:ok, %{text: "# Plan"}} = About.load(item, nil)
    for n <- [1, 2, 3], do: assert({:error, _words} = About.open(hold, n))

    # Over a link that sees the project only in part it opens too, and its path stays here.
    assert [open, closed] = About.opened([old, known], "")
    refute is_map_key(open, "path") or is_map_key(closed, "path")
    assert About.opens?(open) and not About.opens?(closed)
  end

  @tag spec: "ontic.attention.question_shows"
  test "what is not read in time is left out, and the rest shows", %{pm: pm, cwd: cwd} do
    session = &ToolsHelpers.session!(pm, %{harness: :claude, cwd: cwd, pointer: %{"id" => &1}})
    late = "p-aaaaaaaaaaaaaaaa"

    # Long enough to be past the database, whose connection a stopped read would take along.
    assert {[%{"kind" => "gone", "why" => "it took too long to read"} = gone], [_]} =
             About.attach(session.("slow"), [late], 1_000)

    # The picture has no clock, since a busy machine can need long for it. The other read is
    # stopped from the start, as the clock stops a slow one.
    assert {[%{"kind" => "image"}, ^gone], [^late <> ": " <> _]} =
             About.attach(session.("stopped"), ["home.png", late], :infinity)
  end
end
