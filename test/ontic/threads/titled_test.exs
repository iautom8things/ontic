defmodule Ontic.Threads.TitledTest do
  use Ontic.RuntimeCase, async: true

  @moduletag :holds
  @moduletag spec: "ontic.attention.card_thread_titles"

  alias Ontic.{FleetStub, Holds, Projects, Repo, Threads, Tools, ToolsHelpers}
  alias Ontic.Threads.Titled
  alias Ontic.Tools.Context

  @far "0f3a1db6-709b-4f83-aa7f-74ab55f29c21"

  setup do
    FleetStub.use_stub!()
    ToolsHelpers.clean_secrets(%{})
    {project, pm} = project!(:work)
    {:ok, project: project, session: ToolsHelpers.session!(pm)}
  end

  defp project!(domain) do
    name = "Harbor #{System.unique_integer([:positive])}"
    {:ok, project} = Projects.create(:owner, %{name: name, domain: domain})
    {:ok, pm} = Projects.Lead.ensure(:owner, project)
    {Repo.reload!(project), pm}
  end

  # A call sees the threads up to its own time, so its context comes last.
  defp link(text, session), do: Titled.link(text, Context.for_session(session))

  defp thread!(project, title) do
    {:ok, thread} = Threads.create(project, %{title: title})
    thread
  end

  defp peer!(agents) do
    rows =
      for {slug, name, more} <- agents,
          do: Map.merge(%{"slug" => slug, "name" => name, "domain" => "work"}, more)

    FleetStub.peer!("annex", %{
      snapshot: %{"agents" => rows},
      allowed_domains: [:work, :personal]
    })
  end

  test "a card links the title of a thread in quotes", %{project: project, session: session} do
    thread = thread!(project, "Paint the pier")

    {:ok, %{hold_id: id}} =
      Tools.call(Context.for_session(session), "decisions.ask", %{
        "topic" => "The pier",
        "question" => ~s(Open "paint the pier" and say stop.),
        "impact" => "Then “Paint the pier” ends.",
        "options" => [%{"label" => "Done"}, %{"label" => "Later"}]
      })

    payload = Holds.get(id).payload
    assert payload["question"] == ~s|Open "[paint the pier](/chat/#{thread.id})" and say stop.|
    assert payload["impact"] == "Then “[Paint the pier](/chat/#{thread.id})” ends."
  end

  test "a title that none or several have stays, and so do code and a link",
       %{project: project, session: session} do
    thread!(project, "Paint the pier")
    thread!(project, "Count the boats")
    thread!(project, "Count the boats")

    for text <- [
          ~s(See "Count the boats" and "No such thread"),
          ~s|See `"Paint the pier"` and ["Paint the pier"](/chat/x)|,
          "Paint the pier"
        ],
        do: assert(link(text, session) == text)

    assert link(nil, session) == nil
  end

  test "a thread on another machine links there, and one that moved only there",
       %{project: project, session: session} do
    thread = thread!(project, "Paint the pier")
    peer!([{@far, "Paint the pier", %{}}, {"t-2", "Count the boats", %{}}])

    assert link(~s("Count the boats"), session) ==
             ~s|"[Count the boats](/instances/annex/chat/t-2)"|

    assert link(~s("Paint the pier"), session) == ~s("Paint the pier")

    away = %{"state" => "gone", "instance" => "annex", "slug" => @far}
    thread |> Ecto.Changeset.change(away: away) |> Repo.update!()

    assert link(~s("Paint the pier"), session) ==
             ~s|"[Paint the pier](/instances/annex/chat/#{@far})"|
  end

  test "a work session finds no personal thread", %{session: session} do
    {home, _pm} = project!(:personal)
    thread!(home, "Paint the pier")
    peer!([{"t-2", "Count the boats", %{"domain" => "personal"}}])

    for text <- [~s("Paint the pier"), ~s("Count the boats")],
        do: assert(link(text, session) == text)
  end
end
