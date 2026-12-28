defmodule Ontic.Artifacts.ThumbsTest do
  use Ontic.DataCase, async: true

  alias Ontic.{Artifacts, Ledger, Ontology, Repo}
  alias Ontic.Artifacts.Thumbs
  alias Ontic.Parts.{Snap, SnapStub}

  @moduletag :context
  @moduletag spec: "ontic.artifacts.thumbs"

  # Tells the test about each capture and draws nothing until it is told to.
  defmodule Held do
    @behaviour Ontic.Parts.Snap
    @impl Ontic.Parts.Snap
    def capture(html, opts) do
      send(Ontic.Env.get(:thumbs_test), {:drawing, self(), html, opts})

      receive do
        :go -> {:ok, Ontic.Parts.SnapStub.png()}
        :fail -> {:error, :timeout}
      end
    end
  end

  defmodule Broken do
    @behaviour Ontic.Parts.Snap
    @impl Ontic.Parts.Snap
    def capture(_html, _opts), do: {:error, :failed}
  end

  setup do
    Ontic.TestEnv.put(Thumbs, enabled: true)
    Ontic.TestEnv.put(:part_snap, SnapStub)
    Phoenix.PubSub.subscribe(Ontic.PubSub, Thumbs.topic())
    dir = Ontic.TestTmp.dir!("thumbs")
    %{dir: dir, server: server!()}
  end

  defp server!(opts \\ []) do
    n = System.unique_integer([:positive])
    {name, tasks} = {:"thumbs_#{n}", :"thumb_tasks_#{n}"}
    start_supervised!({Task.Supervisor, name: tasks, max_children: 1}, id: tasks)
    defaults = [name: name, tasks: tasks, load: fn -> %{ratio: nil} end]
    start_supervised!({Thumbs, Keyword.merge(defaults, opts)}, id: name)
    name
  end

  defp page!(dir, name, html \\ "<h1>Retries</h1>") do
    path = Path.join(dir, name)
    File.write!(path, html)
    row!(name, %{"path" => path})
  end

  defp row!(name, props) do
    {:ok, node} =
      Ontology.create_node({:system, :test}, %{
        kind: "artifact",
        name: name,
        props: props,
        domain: :work
      })

    Artifacts.get("n-" <> node.id)
  end

  defp find(row, theme, server), do: Thumbs.find([row], theme, fn _, _ -> nil end, server)

  defp drawn!(row, theme, server) do
    stamp = Thumbs.stamp(row)
    assert find(row, theme, server) == %{}
    assert_receive {:artifact_thumb, %{stamp: ^stamp, theme: ^theme, shown: version}}, 2_000
    version
  end

  defp file(%{key: "n-" <> id}, theme, version), do: Thumbs.locate(id, theme, version)

  test "a page is drawn on the first look, each theme by itself, and found on the next", ctx do
    row = page!(ctx.dir, "retries.html")
    light = drawn!(row, "light", ctx.server)

    assert find(row, "light", ctx.server) == %{Thumbs.stamp(row) => light}
    assert {:ok, path} = file(row, "light", light)
    assert File.read!(path) == SnapStub.png()
    assert path =~ "/artifact-thumbs/work/"

    assert drawn!(row, "dark", ctx.server)
  end

  test "an edited file and a new publish each draw a new picture in place of the old", ctx do
    row = page!(ctx.dir, "retries.html")
    first = drawn!(row, "light", ctx.server)

    File.write!(row.path, "<h1>Retries, week two</h1>")
    second = drawn!(row, "light", ctx.server)
    assert second != first
    assert file(row, "light", first) == {:error, :not_found}

    "n-" <> id = row.key
    published = row.at |> DateTime.add(60) |> DateTime.to_iso8601()
    change!(id, props: %{"path" => row.path, "last_published_at" => published})
    assert drawn!(Artifacts.get(row.key), "light", ctx.server) not in [first, second]
  end

  test "only what stands has a picture, and only in the domain it is in", ctx do
    row = page!(ctx.dir, "retries.html")
    version = drawn!(row, "light", ctx.server)
    "n-" <> id = row.key

    for {theme, version} <- [{"blue", version}, {nil, version}, {"light", "../#{version}"}],
        do: assert(Thumbs.locate(id, theme, version) == {:error, :not_found})

    change!(id, domain: :personal)
    assert file(row, "light", version) == {:error, :not_found}

    change!(id, domain: :work)
    assert {:ok, _path} = file(row, "light", version)

    change!(id, retired_at: DateTime.utc_now())
    assert file(row, "light", version) == {:error, :not_found}
  end

  defp change!(id, changes) do
    {:ok, _node} =
      Ledger.transact({:system, :test}, "change artifact", fn _change ->
        {:ok, Ontology.Node |> Repo.get!(id) |> Ecto.Changeset.change(changes) |> Repo.update!()}
      end)
  end

  test "pictures are drawn one at a time, outside the two slots agents use", ctx do
    Ontic.TestEnv.put(:part_snap, Held)
    Ontic.TestEnv.put(:thumbs_test, self())
    {one, two} = {page!(ctx.dir, "one.html"), page!(ctx.dir, "two.html")}
    Thumbs.find([one, two], "dark", fn _, _ -> nil end, ctx.server)

    assert_receive {:drawing, first, html, opts}, 2_000
    assert html =~ "Retries"
    assert opts[:slot] == :caller
    assert {opts[:width], opts[:height], opts[:dpr], opts[:theme]} == {1280, 800, 0.75, "dark"}
    refute first in Task.Supervisor.children(Ontic.Parts.Snaps)
    refute_receive {:drawing, _second, _html, _opts}, 50

    send(first, :go)
    assert_receive {:drawing, second, _html, _opts}, 2_000
    send(second, :go)

    for stamp <- Enum.map([one, two], &Thumbs.stamp/1),
        do: assert_receive({:artifact_thumb, %{stamp: ^stamp}}, 2_000)
  end

  test "an artifact that moves to the other domain gets a picture at a new address", ctx do
    row = page!(ctx.dir, "retries.html")
    "n-" <> id = row.key
    work = drawn!(row, "light", ctx.server)

    change!(id, domain: :personal)
    moved = Artifacts.get(row.key)
    assert Thumbs.stamp(moved) != Thumbs.stamp(row)
    # The browser may hold the first address for a day.
    assert drawn!(moved, "light", ctx.server) != work
  end

  test "one that moves while it is queued is drawn into the domain it is in by then", ctx do
    load = start_supervised!({Agent, fn -> 3.2 end})
    server = server!(load: fn -> %{ratio: Agent.get(load, & &1)} end)
    row = page!(ctx.dir, "retries.html")
    gone = page!(ctx.dir, "gone.html")
    Thumbs.find([row, gone], "light", fn _, _ -> nil end, server)

    change!(id(row), domain: :personal)
    change!(id(gone), retired_at: DateTime.utc_now())
    Agent.update(load, fn _full -> 2.6 end)
    send(server, {:host_load_changed, %{}})

    moved = Thumbs.stamp(Artifacts.get(row.key))
    assert_receive {:artifact_thumb, %{stamp: ^moved}}, 2_000

    assert Ontic.RuntimeCase.eventually(fn ->
             match?(%{queue: [], running: nil}, :sys.get_state(server))
           end)

    assert files(row) == ["personal"]
    assert files(gone) == []
  end

  test "one that moves or changes while it is drawn is dropped", ctx do
    Ontic.TestEnv.put(:part_snap, Held)
    Ontic.TestEnv.put(:thumbs_test, self())
    {moved, edited} = {page!(ctx.dir, "moved.html"), page!(ctx.dir, "edited.html")}

    for {row, change} <- [
          {moved, fn -> change!(id(moved), domain: :personal) end},
          {edited, fn -> File.write!(edited.path, "<h1>Retries, week two</h1>") end}
        ] do
      find(row, "light", ctx.server)
      assert_receive {:drawing, pid, _html, _opts}, 2_000
      change.()
      send(pid, :go)
      settle(ctx.server)
      assert files(row) == []
    end

    refute_received {:artifact_thumb, _notice}

    # The next look draws it as it is now.
    find(Artifacts.get(moved.key), "light", ctx.server)
    assert_receive {:drawing, pid, _html, _opts}, 2_000
    send(pid, :go)
    settle(ctx.server)
    assert files(moved) == ["personal"]
  end

  defp id(%{key: "n-" <> id}), do: id

  # The domains whose folder holds something of the row.
  defp files(row) do
    for path <- Path.wildcard(Path.join(Thumbs.dir(), "*/#{id(row)}-*")),
        do: path |> Path.dirname() |> Path.basename()
  end

  test "what is on a screen waits only while the machine is really full", ctx do
    load = start_supervised!({Agent, fn -> 3.2 end})
    server = server!(load: fn -> %{ratio: Agent.get(load, & &1)} end)
    row = page!(ctx.dir, "retries.html")

    assert find(row, "light", server) == %{}
    refute_receive {:artifact_thumb, _notice}, 100

    Agent.update(load, fn _full -> 2.6 end)
    send(server, {:host_load_changed, %{}})
    assert_receive {:artifact_thumb, _notice}, 2_000
  end

  test "a machine with no browser draws nothing, and does not try again at once", ctx do
    Ontic.TestEnv.put(:part_snap, Snap)
    Ontic.TestEnv.put(:snap_browser, "/no/such/browser")
    row = page!(ctx.dir, "retries.html")

    assert find(row, "light", ctx.server) == %{}
    settle(ctx.server)

    Ontic.TestEnv.put(:part_snap, SnapStub)
    assert find(row, "light", ctx.server) == %{}
    settle(ctx.server)
    refute_receive {:artifact_thumb, _notice}
    assert find(row, "light", ctx.server) == %{}
  end

  defp settle(server) do
    assert Ontic.RuntimeCase.eventually(fn -> :sys.get_state(server).running == nil end)
  end

  test "a small image shows itself, and a large one is drawn smaller at its own shape", ctx do
    Ontic.TestEnv.put(:part_snap, Held)
    Ontic.TestEnv.put(:thumbs_test, self())
    small = Path.join(ctx.dir, "small.png")
    File.write!(small, png(20, 10, 0))
    small = row!("small.png", %{"path" => small})
    assert find(small, "light", ctx.server) == %{Thumbs.stamp(small) => :original}

    large = Path.join(ctx.dir, "large.png")
    File.write!(large, png(4_000, 1_000, 400_000))
    large = row!("large.png", %{"path" => large})
    assert find(large, "light", ctx.server) == %{}
    assert_receive {:drawing, pid, html, opts}, 2_000
    assert html =~ "data:image/png;base64,"
    assert {opts[:width], opts[:height]} == {960, 240}
    send(pid, :go)
  end

  # A picture that reads as whole, with `extra` bytes in a chunk viewers skip.
  defp png(width, height, extra) do
    row = [0, :binary.copy(<<0>>, width)]
    data = :zlib.compress(List.duplicate(row, height))

    IO.iodata_to_binary([
      <<137, "PNG\r\n", 26, 10>>,
      chunk("IHDR", <<width::32, height::32, 8, 0, 0, 0, 0>>),
      chunk("teSt", :binary.copy("x", extra)),
      chunk("IDAT", data),
      chunk("IEND", "")
    ])
  end

  defp chunk(type, data),
    do: [<<byte_size(data)::32>>, type, data, <<:erlang.crc32([type, data])::32>>]

  defmodule Reader do
    @behaviour Ontic.Artifacts.Exoterm
    @impl Ontic.Artifacts.Exoterm
    def read(_id), do: {:ok, %{source: "<h1>Published</h1>", type: "html", version: 2}}
  end

  test "an Exoterm page is drawn from its source, and a widget from its call at its own width",
       ctx do
    Ontic.TestEnv.put(Ontic.Artifacts.Exoterm, reader: Reader)
    Ontic.TestEnv.put(:part_snap, Held)
    Ontic.TestEnv.put(:thumbs_test, self())

    page =
      row!("Published", %{
        "provider" => "exoterm",
        "content_type" => "html",
        "external_id" => "ex-1"
      })

    assert find(page, "light", ctx.server) == %{}
    assert_receive {:drawing, pid, html, _opts}, 2_000
    assert html =~ "<h1>Published</h1>"
    send(pid, :go)

    agent = Ontic.Agents.get("triage-pm")
    session = Ontic.ToolsHelpers.session!(agent)

    widget =
      row!("Layout", %{
        "provider" => "widget",
        "part_ref" => "p-1",
        "call_id" => "c-1",
        "session_id" => session.id
      })

    call = fn %{id: id}, "c-1" when id == session.id ->
      spec = %{"title" => "Layout", "html" => "<p>Two columns</p>", "inherit_theme" => true}
      %{input: %{"kind" => "html", "spec" => spec}}
    end

    assert Thumbs.find([widget], "dark", call, ctx.server) == %{}
    assert_receive {:drawing, pid, html, opts}, 2_000
    assert html =~ "<p>Two columns</p>"
    assert html =~ ~s(id="ontic-look")
    assert {opts[:width], opts[:height], opts[:dpr]} == {768, 480, 1.25}
    send(pid, :go)
  end

  test "a link and a missing file have no picture", ctx do
    for props <- [
          %{"path" => Path.join(ctx.dir, "gone.html")},
          %{"url" => "https://claude.ai/artifact/brief"}
        ] do
      row = row!("Row #{System.unique_integer([:positive])}", props)
      assert find(row, "light", ctx.server) == %{}
      assert Thumbs.words(row) == nil
    end

    assert %{queue: [], running: nil, failed: failed} = :sys.get_state(ctx.server)
    assert failed == %{}
  end

  test "a chart and a note are drawn in Ontic's own styles", ctx do
    Ontic.TestEnv.put(:part_snap, Held)
    Ontic.TestEnv.put(:thumbs_test, self())
    session = Ontic.ToolsHelpers.session!(Ontic.Agents.get("triage-pm"))

    chart =
      row!("Payments", %{
        "provider" => "chart",
        "part_ref" => "p-1",
        "call_id" => "c-1",
        "session_id" => session.id
      })

    spec = %{
      "title" => "Payments by hour",
      "mark" => "bar",
      "encoding" => %{
        "x" => %{"field" => "hour", "type" => "ordinal"},
        "y" => %{"field" => "count", "type" => "quantitative"}
      },
      "data" => %{
        "values" => [%{"hour" => "9", "count" => 12}, %{"hour" => "10", "count" => 7}]
      }
    }

    styles = Path.join(ctx.dir, "app.css")
    File.write!(styles, ".o-chart{display:block}")
    Ontic.TestEnv.put(:picture_styles, styles)

    call = fn _session, "c-1" -> %{input: %{"kind" => "chart", "spec" => spec}} end
    assert Thumbs.find([chart], "light", call, ctx.server) == %{}
    assert_receive {:drawing, pid, html, opts}, 2_000
    assert html =~ "Payments by hour"
    assert html =~ "o-chart-bar"
    assert {opts[:width], opts[:height]} == {640, 400}
    send(pid, :go)

    path = Path.join(ctx.dir, "note.md")
    File.write!(path, "# Two banks\n\nBoth run for three days.")
    note = row!("note.md", %{"path" => path})
    assert find(note, "dark", ctx.server) == %{}
    assert_receive {:drawing, pid, html, _opts}, 2_000
    assert html =~ "Both run for three days."
    assert html =~ "md-prose"
    send(pid, :go)
  end

  test "a round draws the newest first before anybody looks, in the theme they looked in last",
       ctx do
    Ontic.TestEnv.put(:part_snap, Held)
    Ontic.TestEnv.put(:thumbs_test, self())
    load = start_supervised!({Agent, fn -> 1.2 end})

    server =
      server!(load: fn -> %{ratio: Agent.get(load, & &1)} end, callers: Ontic.Env.test_callers())

    looked = page!(ctx.dir, "looked.html", "<h1>Looked at</h1>")
    find(looked, "dark", server)
    assert_receive {:drawing, pid, _html, _opts}, 2_000

    [old, new] =
      for {name, day} <- [{"old.html", 1}, {"new.html", 9}] do
        path = Path.join(ctx.dir, name)
        File.write!(path, "<h1>#{name}</h1>")
        at = DateTime.to_iso8601(DateTime.new!(Date.new!(2099, 1, day), ~T[10:00:00]))
        row!(name, %{"path" => path, "last_published_at" => at})
      end

    send(server, :round)

    assert Ontic.RuntimeCase.eventually(fn ->
             match?([_, _ | _], :sys.get_state(server).later)
           end)

    send(pid, :go)

    # At its cores the machine has better to do, though a look would still be answered.
    refute_receive {:drawing, _pid, _html, _opts}, 100
    Agent.update(load, fn _busy -> 0.4 end)
    send(server, {:host_load_changed, %{}})

    for row <- [new, old] do
      assert_receive {:drawing, pid, html, opts}, 2_000
      assert html =~ row.name
      assert opts[:theme] == "dark"
      send(pid, :go)
    end
  end

  test "a round leaves what failed alone for a day, and a look tries it again", ctx do
    server = server!(callers: Ontic.Env.test_callers())
    Ontic.TestEnv.put(:part_snap, Ontic.Artifacts.ThumbsTest.Broken)
    row = page!(ctx.dir, "broken.html")
    find(row, "light", server)
    settle(server)
    assert [marker] = Path.wildcard(Path.join(Thumbs.dir(), "work/#{id(row)}-*.failed"))

    Ontic.TestEnv.put(:part_snap, SnapStub)
    :sys.replace_state(server, &%{&1 | failed: %{}})
    send(server, :round)
    stamp = Thumbs.stamp(row)
    refute_receive {:artifact_thumb, %{stamp: ^stamp}}, 200

    assert drawn!(row, "light", server)
    refute File.exists?(marker)
  end

  test "a round tries a picture once more before it leaves it alone", ctx do
    Ontic.TestEnv.put(:part_snap, Held)
    Ontic.TestEnv.put(:thumbs_test, self())
    server = server!(callers: Ontic.Env.test_callers())
    row = page!(ctx.dir, "slow.html", "<h1>Slow start</h1>")
    stamp = Thumbs.stamp(row)

    send(server, :round)
    assert_receive {:drawing, pid, _html, _opts}, 2_000
    send(pid, :fail)
    assert_receive {:drawing, pid, html, _opts}, 2_000
    assert html =~ "Slow start"
    send(pid, :go)
    assert_receive {:artifact_thumb, %{stamp: ^stamp}}, 2_000
  end

  test "a change to a node asks for a round soon, and the next one waits two minutes", ctx do
    change = {:ledger_changed, %{}}
    send(ctx.server, change)
    first = :sys.get_state(ctx.server).recent
    assert Process.read_timer(first) <= to_timeout(second: 20)

    send(ctx.server, change)
    assert :sys.get_state(ctx.server).recent == first

    send(ctx.server, :recent)
    send(ctx.server, change)
    next = Process.read_timer(:sys.get_state(ctx.server).recent)
    assert next > to_timeout(second: 100) and next <= to_timeout(minute: 2)
  end

  test "a page's first words leave out its styles, scripts and tags", ctx do
    html = """
    <html><head><title>T</title><style>h1{color:red}</style></head><body><script>let a = 1</script>
    <h1>Retries</h1><p>Seven &amp; done</p></body></html>
    """

    assert Thumbs.words(page!(ctx.dir, "words.html", html)) == "Retries Seven & done"
    note = Path.join(ctx.dir, "words.md")
    File.write!(note, "# Plan\n\n- **Import** the [rows](https://example.com/x)")
    assert Thumbs.words(row!("words.md", %{"path" => note})) == "Plan - Import the rows"
  end

  test "the least recently used pictures go first once the cache is full", ctx do
    folder = Path.join(ctx.dir, "work")
    File.mkdir_p!(folder)

    [old, used, new] =
      for {name, used} <- [{"old", 100}, {"used", 300}, {"new", 200}] do
        path = Path.join(folder, name <> ".png")
        File.write!(path, :binary.copy("x", 400))
        File.touch!(path, used)
        path
      end

    Thumbs.prune(ctx.dir, 900)
    assert Enum.map([old, used, new], &File.exists?/1) == [false, true, true]
  end
end
