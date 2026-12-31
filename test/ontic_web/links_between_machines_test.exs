defmodule OnticWeb.LinksBetweenMachinesTest do
  # Three machines, each with its own names for the others. The one that reads calls the writer
  # devbox and the third one attic. The writer calls itself boathouse, the reader laptop and the
  # third one roof. What an agent wrote there has to open the right page here.
  use OnticWeb.ConnCase, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Ontic.Fleet.MachineNames
  alias Ontic.{FleetStub, Instances}
  alias OnticWeb.Components.{HoldWords, SideChatComponents}
  alias OnticWeb.{Entities, Markdown, ObjectComponents, PageLinks}

  @moduletag :web_threads
  @moduletag spec: "ontic.web.threads.req.links_between_machines"

  @writer "0f3a1db6-709b-4f83-aa7f-74ab55f29c21"
  @third "1c5d2b77-3f0e-4c55-9a49-2f3f6d0f8a10"
  @stranger "2d6e3c88-4a1f-4d66-8b5a-3a4a7e1a9b21"

  setup do
    FleetStub.use_stub!()
    here = Instances.local!().id

    names = %{
      "boathouse" => @writer,
      "laptop" => here,
      "roof" => @third,
      "cellar" => @stranger,
      # The writer has another machine under the name that this one has for the writer.
      "devbox" => @third
    }

    peer!("devbox", %{"instance" => "boathouse", "instance_id" => @writer, "machines" => names})
    peer!("attic", %{"instance" => "attic", "instance_id" => @third, "machines" => %{}})
    :ok
  end

  defp peer!(name, snapshot, domains \\ [:work, :personal]),
    do: FleetStub.peer!(name, %{snapshot: snapshot, allowed_domains: domains})

  test "a path opens the page of the machine that the agent meant, under its name here" do
    for {path, opens} <- [
          {"/chat/t-1", "/instances/devbox/chat/t-1"},
          {"/projects/harbor", "/instances/devbox/projects/harbor"},
          {"/agents/scribe", "/instances/devbox/agents/scribe"},
          {"/instances/boathouse/chat/t-1", "/instances/devbox/chat/t-1"},
          {"/instances/laptop/chat/t-1", "/chat/t-1"},
          {"/instances/laptop/projects/harbor", "/projects/harbor"},
          {"/instances/roof/sessions/s-1", "/instances/attic/sessions/s-1"},
          {"/instances/devbox/chat/t-1", "/instances/attic/chat/t-1"},
          {"/settings", "/instances/devbox/settings"},
          {"/instances/laptop/settings", "/settings"},
          {"/instances/roof/settings", "/instances/attic/settings"}
        ],
        do: assert(PageLinks.place(path, "devbox") == {:ok, opens}, path)

    # One that is not linked here, one that nobody knows, and a page with no view of another machine.
    for path <- ["/instances/cellar/chat/t-1", "/instances/attic/chat/t-1", "/usage"],
        do: assert(PageLinks.place(path, "devbox") == :away, path)

    for none <- ["/lib/x.ex", "//evil.test/chat/a", "https://acme.test", nil],
        do: assert(PageLinks.place(none, "devbox") == nil)
  end

  test "words of this machine use its own names" do
    own = Instances.name()

    for {path, opens} <- [
          {"/chat/t-1", {:ok, "/chat/t-1"}},
          {"/instances/#{own}/chat/t-1", {:ok, "/chat/t-1"}},
          {"/instances/devbox/chat/t-1", {:ok, "/instances/devbox/chat/t-1"}},
          {"/instances/boathouse/chat/t-1", :away},
          {"/usage", {:ok, "/usage"}}
        ],
        do: assert(PageLinks.place(path, nil) == opens, path)
  end

  test "an older Ontic is known by what it calls itself alone" do
    peer!("shed", %{"instance" => "garage"})

    assert PageLinks.place("/instances/garage/chat/t-1", "shed") ==
             {:ok, "/instances/shed/chat/t-1"}

    assert PageLinks.place("/instances/attic/chat/t-1", "shed") == :away
    assert PageLinks.place("/chat/t-1", "gone") == {:ok, "/instances/gone/chat/t-1"}
  end

  @tag spec: "ontic.access.req.machine_names"
  test "a link for one domain learns the names of the machines that serve it" do
    peer!("den", %{"instance_id" => @stranger}, [:personal])
    own = %{Instances.name() => Instances.local!().id}
    both = Map.merge(own, %{"devbox" => @writer, "attic" => @third})

    assert MachineNames.json(:work) == both
    assert MachineNames.json(nil) == Map.put(both, "den", @stranger)
  end

  test "a card links each page, and says it where a link leads nowhere" do
    text =
      "Open [the long thread](/instances/boathouse/chat/t-1), [mine](/instances/laptop/chat/t-2), " <>
        "[the cellar](/instances/cellar/chat/t-3) or /chat/t-4."

    html = render_component(&HoldWords.agent_words/1, id: "q", text: text, from: "devbox")
    doc = LazyHTML.from_fragment(html)

    assert for(
             a <- LazyHTML.query(doc, "a"),
             do: {LazyHTML.text(a), LazyHTML.attribute(a, "href")}
           ) ==
             [
               {"the long thread", ["/instances/devbox/chat/t-1"]},
               {"mine", ["/chat/t-2"]},
               {"thread", ["/instances/devbox/chat/t-4"]}
             ]

    assert LazyHTML.text(doc) =~ "the cellar Not reachable from here or thread."
    refute LazyHTML.text(doc) =~ "/instances"

    summary = render_component(&HoldWords.line_words/1, text: "As in [it](/chat/t-1)", from: nil)
    assert summary =~ ~s(>As in <a href="/chat/t-1")

    # On the page of the very thread there is nothing to open.
    PageLinks.stand_at(["/instances/devbox/chat/t-1"], "devbox")
    html = render_component(&HoldWords.agent_words/1, id: "q", text: text, from: "devbox")
    assert html |> LazyHTML.from_fragment() |> LazyHTML.text() =~ "the long thread this thread,"
    refute html =~ ~s(href="/instances/devbox/chat/t-1")
  end

  @tag spec: "ontic.attention.question_shows"
  test "a page that a card names is a button that opens on its machine" do
    page = &%{"kind" => "page", "page" => &1, "name" => &2}

    hold = %Ontic.Holds.Hold{
      id: Ecto.UUID.generate(),
      ref: "h-7",
      status: :pending,
      payload: %{
        "about" => [
          page.("/chat/t-1", "Open the import"),
          page.("/instances/laptop/settings", "Open your settings"),
          page.("/instances/cellar/chat/t-3", "Open the cellar"),
          page.("https://evil.test", "Open that")
        ]
      }
    }

    doc =
      (&ObjectComponents.about_tiles/1)
      |> render_component(id: "card", hold: hold, instance: "devbox")
      |> LazyHTML.from_fragment()

    assert for(
             a <- LazyHTML.query(doc, "a"),
             do: {a |> LazyHTML.text() |> String.trim(), LazyHTML.attribute(a, "href")}
           ) ==
             [
               {"Open the import", ["/instances/devbox/chat/t-1"]},
               {"Open your settings", ["/settings"]}
             ]

    assert LazyHTML.text(doc) =~ "Open the cellar: not reachable from here."
    refute LazyHTML.text(doc) =~ "evil"
  end

  test "a reply draws the same links" do
    links = Entities.linked("devbox")
    page = &Entities.lookup(links, :page, &1, :all)

    assert %{href: "/instances/devbox/chat/t-1"} = page.("/instances/boathouse/chat/t-1")
    assert %{href: "/chat/t-1"} = page.("/instances/laptop/chat/t-1")
    assert page.("/instances/cellar/chat/t-1") == :away

    assert [{:chat, "t-1", "/chat/t-1"}, {:page, "/instances/roof/chat/t-2", _path}] =
             for(
               {:entity, kind, key, label, _i} <-
                 Markdown.parts("In /chat/t-1. Then /instances/roof/chat/t-2", entities: %{}),
               do: {kind, key, label}
             )

    for words <- ["see lib/chat/t-1", "GET /chat/t-1/files", "x=/chat/t-1", "`/chat/t-1`"],
        do: assert(Markdown.entity_keys(words) -- [chat: "t-1"] == [], words)
  end

  test "a side chat about a linked thread opens the pages of that machine" do
    PageLinks.stand_at([], "devbox")
    turn = %{id: "1", question: "Where?", answer: "In [it](/chat/t-1).", status: :done}

    html =
      render_component(&SideChatComponents.side_chat_drawer/1,
        view: %{status: :ready, turns: [turn]}
      )

    assert html =~ ~s(<a href="/instances/devbox/chat/t-1")
  end

  test "one line shows the words of a link and no Markdown" do
    assert Markdown.plain(
             "Here: [open **the** thread](/instances/boathouse/chat/t-1 \"x\") `now`."
           ) ==
             "Here: open the thread now."
  end
end
