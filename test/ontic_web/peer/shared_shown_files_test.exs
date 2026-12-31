defmodule OnticWeb.Peer.SharedShownFilesTest do
  # What an agent shows the owner in a thread or on a card of the one personal project that the
  # owner shares with a link for work goes along with it. What it only read does not.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_platform
  @moduletag spec: "ontic.access.req.shared_project"

  import Ontic.ToolsHelpers, only: [session!: 2]

  alias Ontic.{Agents, Attachments, FleetStub, Holds, Projects, Repo, Threads}
  alias Ontic.Holds.About

  @png Base.decode64!(
         "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAFUlEQVR4nGP8z8Dwn4GBgYEJRIAwAB8XAgICR7MUAAAAAElFTkSuQmCC"
       )
  # The same picture with other bytes, so it has another id.
  @read @png <> "read"

  defmodule Stored do
    def history(%{"dir" => dir, "shown" => shown, "read" => read}) do
      [shown, read] =
        for ref <- [shown, read], do: Map.new(ref, fn {k, v} -> {String.to_atom(k), v} end)

      {:ok,
       [
         %{
           role: :assistant,
           message_id: "m-0",
           text: "Here is the week.",
           at: "2026-12-09T09:00:00Z",
           tools: [
             %{
               call_id: "c-read",
               name: "Read",
               input: %{"file_path" => "/srv/trees/larkspur/secret-bed.png"},
               output: "",
               images: [read]
             },
             # Read first and then shown, so the picture stands at the place of the read.
             %{
               call_id: "c-both",
               name: "Read",
               input: %{"file_path" => "/srv/trees/larkspur/bed.png"},
               output: "",
               images: [shown]
             },
             show("c-image", "image", %{}, %{image: shown}),
             show("c-widget", "part", widget(), %{part_ref: "p-" <> String.duplicate("b", 16)}),
             show("c-file", "file", %{}, %{
               files: [
                 %{path: Path.join(dir, "beds.md"), name: "trees/beds.md", lines: "1-2"},
                 %{path: Path.join(dir, "gone.md"), name: "trees/gone.md", lines: "1-2"}
               ],
               errors: ["/srv/trees/larkspur/no.md: no such file."]
             })
           ]
         }
       ]}
    end

    defp show(id, what, input, output),
      do: %{
        call_id: id,
        name: "mcp__ontic__thread_show_" <> what,
        input: input,
        output: Jason.encode!(output)
      }

    defp widget,
      do: %{"kind" => "html", "spec" => %{"title" => "Beds", "html" => "<p>By the wall</p>"}}
  end

  setup do
    Ontic.ToolsHelpers.clean_secrets(%{})
    Ontic.ToolsHelpers.seed!()
    FleetStub.use_stub!()
    FleetStub.link!("annex", [:work])
    FleetStub.write_key!("annex", "operator-key")
    Ontic.TestEnv.put(Ontic.Harness, modules: %{claude: Stored})
    dir = Ontic.TestTmp.dir!("shared-shown")
    File.write!(Path.join(dir, "beds.md"), "Roses\nBy the wall\n")

    opened = place!("Larkspur", dir)

    {:ok, project} =
      Projects.update_autonomy(:owner, opened.project, %{"linked_messages" => true})

    {:ok, dir: dir, opened: %{opened | project: project}, closed: place!("Quillfeather", dir)}
  end

  # A personal project with one thread, in which an agent read one picture and showed another.
  defp place!(name, dir) do
    slug = String.downcase(name)
    {:ok, project} = Projects.create(:owner, %{name: name, slug: slug, domain: :personal})

    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: slug <> "-pm",
        name: name <> " PM",
        kind: :chat,
        project_id: project.id,
        harness: :claude,
        model: "opus",
        profile: "work",
        permission: :ask
      })

    {:ok, thread} = Threads.create(project, %{title: "A plan", harness: "claude"}, by: :owner)
    thread = thread |> Ecto.Changeset.change(agent_id: agent.id) |> Repo.update!()
    scope = {:personal, thread.id}
    {:ok, shown} = Attachments.put(scope, @png, "bed.png")
    {:ok, read} = Attachments.put(scope, @read, "secret-bed.png")

    session =
      session!(agent, %{
        thread_id: thread.id,
        project_id: project.id,
        harness: :claude,
        domain: :personal,
        cwd: dir,
        status: :ended,
        end_reason: :finished,
        pointer: %{"id" => slug, "dir" => dir, "shown" => shown, "read" => read}
      })

    %{project: project, thread: thread, session: session, shown: shown, read: read}
  end

  # As annex asks, over the request that this machine would send.
  defp call(path) do
    Req.Test.stub(Ontic.Req, fn conn ->
      conn
      |> put_req_header("x-ontic-peer", "annex")
      |> OnticWeb.AgentEndpoint.call(OnticWeb.AgentEndpoint.init([]))
    end)

    {:ok, key} = File.read(Ontic.Fleet.Peer.key_path("annex", :operator))
    options = [plug: {Req.Test, Ontic.Req}, retry: false, decode_body: false]
    Req.get!([url: "http://127.0.0.1" <> path, auth: {:bearer, key}] ++ options)
  end

  defp file(id), do: call("/peer/v1/operator/files/#{id}")
  defp thread_path(place), do: "/peer/v1/operator/threads/#{place.thread.id}"

  defp entries(place) do
    answer = call(thread_path(place))
    assert answer.status == 200
    refute answer.body =~ "/srv/trees" or answer.body =~ "trees/"
    Map.new(Jason.decode!(answer.body)["entries"], &{&1["id"], &1})
  end

  # A question of the thread that shows a picture and a page, each from its path.
  defp ask!(place, dir) do
    [picture, page] = paths = for name <- ~w(hedge.png hedge.html), do: Path.join(dir, name)
    File.write!(picture, @png)
    File.write!(page, "<p>The hedge</p>")
    {about, []} = About.attach(place.session, paths)

    row = %{
      agent_id: place.session.agent_id,
      session_id: place.session.id,
      project_id: place.project.id,
      turn: 1
    }

    {:ok, hold} =
      Holds.open_decision_ask(row, %{
        topic: "The hedge",
        question: "Trim it?",
        options: [%{"label" => "Yes"}, %{"label" => "No"}],
        about: about
      })

    {hold, about}
  end

  defp card(hold) do
    waiting = Jason.decode!(call("/peer/v1/snapshot?shared=1").body)["waiting"]
    Enum.find(waiting, &(&1["id"] == "decision-" <> hold.ref))
  end

  test "a card goes along with its picture and its page, and says no path", c do
    {hold, [picture, page]} = ask!(c.opened, c.dir)
    detail = card(hold)["detail"]

    assert [%{"kind" => "image"} = first, %{"kind" => "html"}] =
             about = detail["hold"]["payload"]["about"]

    assert first["id"] == picture["id"]
    assert about == Enum.map([picture, page], &Map.delete(&1, "path"))
    refute Jason.encode!(detail) =~ c.dir

    assert %{status: 200, body: @png} = file(picture["id"])
    assert %{status: 200, body: html} = file(page["id"])
    assert html =~ "The hedge"

    # An answered question still shows them.
    {:ok, _hold} = Holds.answer_decision(hold.id, "Yes")
    assert file(picture["id"]).status == 200
  end

  test "a file of a card of a closed project answers as one that is not there", c do
    {hold, [picture, page]} = ask!(c.closed, c.dir)
    assert card(hold) == nil
    none = String.replace(picture["id"], ~r/[0-9a-f]{64}/, String.duplicate("0", 64))
    nowhere = file(none)
    assert nowhere.status == 403

    for id <- [picture["id"], page["id"], c.closed.shown.id],
        do: assert(Map.take(file(id), [:status, :body]) == Map.take(nowhere, [:status, :body]))

    assert call(thread_path(c.closed) <> "/shown/part-c-widget").status == 403
  end

  test "a picture shown in the thread goes along, and one that was only read does not", c do
    entries = entries(c.opened)
    shown = c.opened.shown.id
    assert %{"kind" => "images", "images" => [%{"id" => ^shown}]} = entries["images-c-both"]
    here = Ontic.Instances.name()

    assert %{"type" => "system", "text" => text} = entries["images-c-read"]
    assert text == "Opens on #{here} only: a picture"

    assert %{status: 200, body: @png} = file(shown)
    assert file(c.opened.read.id).status == 403

    # Nothing is noted after a restart, so the thread is read again.
    :ets.delete(:ontic_shown_files, {:work, shown})
    assert file(shown).status == 200
    assert file(c.opened.read.id).status == 403

    {:ok, _project} =
      Projects.update_autonomy(:owner, c.opened.project, %{"linked_messages" => false})

    assert file(shown).status == 403
  end

  test "a widget and the lines of a file shown in the thread go along without a folder", c do
    entries = entries(c.opened)
    assert %{"kind" => "part", "title" => "Beds"} = entries["part-c-widget"]
    files = entries["files-c-file"]
    assert Enum.map(files["files"], & &1["name"]) == ["beds.md", "gone.md"]
    assert files["missed"] == ["a file"]

    widget = Jason.decode!(call(thread_path(c.opened) <> "/shown/part-c-widget").body)
    content = "/shown/part-c-widget/content?" <> URI.encode_query(token: widget["token"])
    answer = call(thread_path(c.opened) <> content)
    assert answer.status == 200
    assert :zlib.gunzip(answer.body) == "<p>By the wall</p>"

    answer = call(thread_path(c.opened) <> "/shown/files-c-file")
    assert [beds, gone] = Jason.decode!(answer.body)["blocks"]
    assert %{"name" => "beds.md", "lines" => ["Roses", "By the wall"]} = beds
    assert gone == %{"name" => "gone.md", "error" => "This can no longer be shown."}
    refute answer.body =~ c.dir
  end

  # A question as an older Ontic wrote it down, which could not show these files.
  defp old!(place, paths) do
    hold!(place, for(path <- paths, do: %{"kind" => "gone", "name" => "old.md", "path" => path}))
  end

  defp hold!(place, about) do
    row = %{
      agent_id: place.session.agent_id,
      session_id: place.session.id,
      project_id: place.project.id,
      turn: 1
    }

    {:ok, hold} =
      Holds.open_decision_ask(row, %{
        topic: "The beds",
        question: "Right?",
        options: [%{"label" => "Yes"}, %{"label" => "No"}],
        about: about
      })

    hold
  end

  defp open(place, hold, n),
    do: call(thread_path(place) <> "/holds/#{hold.ref}/about/#{n}")

  # A folder that an agent of the closed project worked in, with a file.
  defp private!(c) do
    dir = Ontic.TestTmp.dir!("quillfeather")
    file = Path.join(dir, "private.md")
    File.write!(file, "# Private")
    agent = Agents.get(c.closed.session.agent_id)
    session!(agent, %{project_id: c.closed.project.id, domain: :personal, cwd: dir})
    file
  end

  test "a file that an older card names opens over the link, without its path", c do
    hold = old!(c.opened, [Path.join(c.dir, "beds.md")])
    [item] = card(hold)["detail"]["hold"]["payload"]["about"]
    assert About.opens?(item)
    refute is_map_key(item, "path")

    answer = open(c.opened, hold, 0)
    assert answer.status == 200
    refute answer.body =~ c.dir
    assert %{"kind" => "markdown", "id" => id} = Jason.decode!(answer.body)["item"]
    assert %{status: 200, body: "Roses\nBy the wall\n"} = file(id)

    {:ok, _project} =
      Projects.update_autonomy(:owner, c.opened.project, %{"linked_messages" => false})

    assert file(id).status == 403
    assert open(c.opened, hold, 0).status == 403
  end

  test "what came to the same thread opens that way too", c do
    hold = old!(c.opened, [c.opened.shown.path])
    answer = open(c.opened, hold, 0)
    assert %{"kind" => "image", "id" => id} = Jason.decode!(answer.body)["item"]
    assert %{status: 200, body: @png} = file(id)
  end

  test "what lies in a closed project or a personal chat does not open that way", c do
    private = private!(c)
    link = Path.join(c.dir, "link.md")
    File.ln_s!(private, link)
    hold = old!(c.opened, [private, link, c.closed.shown.path])

    for n <- 0..2 do
      answer = open(c.opened, hold, n)
      assert answer.status == 422

      assert Jason.decode!(answer.body)["error"] =~
               "cannot be shown here: it lies in a project or a chat that this link does not share."

      refute answer.body =~ Path.dirname(private)
    end

    hold = old!(c.closed, [Path.join(c.dir, "beds.md")])
    assert open(c.closed, hold, 0).status == 403
    assert open(c.opened, hold, 0).status == 410
  end

  test "a file attached with a new question goes along wherever it lay", c do
    {about, []} = About.attach(c.opened.session, [private!(c)])
    hold = hold!(c.opened, about)

    assert [%{"kind" => "markdown", "id" => id}] =
             card(hold)["detail"]["hold"]["payload"]["about"]

    assert %{status: 200, body: "# Private"} = file(id)
  end
end
