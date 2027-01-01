defmodule OnticWeb.Peer.UsageEntriesTest do
  # What a linked machine gets of the use counted here: each row, and only within its domains.
  use OnticWeb.ConnCase, async: true, group: :logins

  @moduletag :web_platform
  @moduletag spec: "ontic.usage.linked"

  alias Ontic.{Domains, FleetStub, Instances, Ledger, Projects, Repo, ToolsHelpers}
  alias Ontic.Usage.{Entries, Entry, WorkLinks}
  alias Ontic.Workers.Worker

  @at ~U[2027-01-05 10:00:00.000000Z]

  setup do
    ToolsHelpers.clean_secrets(%{})
    seeded = ToolsHelpers.seed!()
    FleetStub.use_stub!()
    for scope <- [:operator, :agent_work], do: FleetStub.write_key!("annex", "#{scope}", scope)
    Domains.set_profile_domain(:owner, {:claude, "work"}, :work)
    Domains.set_profile_domain(:owner, {:claude, "home"}, :personal)
    {:ok, home} = Projects.create(:owner, %{slug: "shed", name: "Shed", domain: :personal})
    Map.put(seeded, :home, home)
  end

  defp link!(domains) do
    path = Instances.peers_path()
    File.mkdir_p!(Path.dirname(path))
    entry = %{name: "annex", ssh_target: "me@annex", allowed_domains: domains}
    File.write!(path, Jason.encode!([entry]))
    File.chmod!(path, 0o600)
  end

  defp call(params \\ %{}, status \\ 200, key \\ "operator") do
    build_conn()
    |> put_req_header("x-ontic-peer", "annex")
    |> put_req_header("authorization", "Bearer #{key}")
    |> dispatch(OnticWeb.AgentEndpoint, :get, "/peer/v1/operator/usage/entries", params)
    |> json_response(status)
  end

  defp used!(c, project, profile, domain, input, more \\ %{}) do
    attrs = %{harness: :claude, profile: profile, domain: domain, project_id: project.id}
    session = ToolsHelpers.session!(c.pm, Map.merge(attrs, more))
    Entries.add!(session, %{"input" => input}, @at)
    session
  end

  defp inputs(page), do: page["entries"] |> Enum.map(& &1["input"]) |> Enum.sort()

  test "a link for one domain gets what is of it by project and by login", c do
    work = used!(c, c.triage, "work", :work, 100)
    used!(c, c.home, "home", :personal, 20)
    used!(c, c.home, "work", :work, 3)
    used!(c, c.triage, "home", :work, 4)
    Repo.insert!(%Entry{id: "gone", bucket_at: @at, harness: "claude", domain: "work", input: 5})

    link!(["work"])
    page = call()
    assert inputs(page) == [100]
    assert [%{"id" => id, "domain" => "work", "project_slug" => "triage"}] = page["sessions"]
    assert id == work.id
    refute inspect(page) =~ "Shed"
    assert page["domains"] == ["work"]
    assert page["machine"] == Instances.local!().id

    link!(["work", "personal"])
    page = call()
    assert inputs(page) == [3, 4, 5, 20, 100]

    assert Enum.sort_by(page["sessions"], & &1["domain"])
           |> Enum.map(& &1["domain"])
           |> Enum.uniq()
           |> Enum.sort() == [nil, "personal", "work"]

    assert call(%{}, 403, "agent_work")
  end

  test "it goes on after a mark, and gives nothing that came from a third machine", c do
    used!(c, c.triage, "work", :work, 1)
    used!(c, c.triage, "work", :work, 2)
    third = %Entry{id: "third", machine: Ecto.UUID.generate(), bucket_at: @at, harness: "claude"}
    Repo.insert!(%{third | domain: "work", input: 9})
    link!(["work", "personal"])

    page = call()
    assert inputs(page) == [1, 2]
    assert page["more"] == false
    [first, second] = page["entries"]
    assert [^second] = call(%{"at" => first["updated_at"]})["entries"]
    mark = Map.reject(page["mark"], fn {_key, value} -> is_nil(value) end)

    assert %{"entries" => [], "mark" => ^mark} =
             Map.update!(call(mark), "mark", &Map.reject(&1, fn {_k, v} -> is_nil(v) end))

    assert call(%{"at" => "yesterday"}, 422)
    assert call(%{"who" => "true"}) == Map.take(page, ["machine", "domains"])
  end

  test "a page over its size ends with all rows of its last moment", c do
    session = ToolsHelpers.session!(c.pm, %{harness: :claude, profile: "work", domain: :work})
    row = %{bucket_at: @at, harness: "claude", domain: "work", session_id: session.id}

    rows =
      for n <- 1..510 do
        # Rows 499 to 505 were saved at one moment.
        at = DateTime.add(@at, if(n in 499..505, do: 499, else: n))
        Map.merge(row, %{id: "e#{n}", input: n, inserted_at: at, updated_at: at})
      end

    Repo.insert_all(Entry, rows)
    link!(["work", "personal"])

    first = call()
    assert {length(first["entries"]), first["more"]} == {505, true}
    rest = call(%{"at" => first["mark"]["at"]})
    assert {inputs(rest), rest["more"]} == {Enum.to_list(506..510), false}
  end

  test "pull requests go with their sessions, and a prompt is no ticket", c do
    session = used!(c, c.triage, "work", :work, 1, %{kind: :worker, ticket_ref: "app-1"})
    adhoc = used!(c, c.triage, "work", :work, 1, %{kind: :worker, ticket_ref: "adhoc-1"})
    private = used!(c, c.home, "home", :personal, 1)

    {:ok, _} =
      Ledger.transact({:system, :test}, "Workers for the test", fn _change ->
        for {ref, mode} <- [{"app-1", :ticket}, {"adhoc-1", :prompt}] do
          base = %Worker{ticket_ref: ref, title: ref, repo: "/tmp/x", status: :started}
          Repo.insert!(%{base | domain: :work, mode: mode, project_id: c.triage.id})
        end

        {:ok, nil}
      end)

    WorkLinks.opened!(session.id, "harbor/quay", 1, @at)
    WorkLinks.opened!(private.id, "harbor/shed", 2, @at)

    for number <- [1, 2] do
      repo = if number == 1, do: "harbor/quay", else: "harbor/shed"
      link = %WorkLinks{repo_slug: repo, pr_number: number, event: :merged, at: @at}
      Repo.insert!(link)
    end

    link!(["work"])
    page = call()

    # Two saved within one millisecond can come in either order.
    assert Enum.sort(for l <- page["links"], do: {l["event"], l["pr_number"]}) ==
             [{"merged", 1}, {"opened", 1}]

    assert Enum.all?(page["links"], &(&1["session_id"] == session.id))
    refs = Map.new(page["sessions"], &{&1["id"], &1["ticket_ref"]})
    assert refs == %{session.id => "app-1", adhoc.id => nil}
  end
end
