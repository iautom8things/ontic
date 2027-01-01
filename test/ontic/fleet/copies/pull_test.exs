defmodule Ontic.Fleet.Copies.PullTest do
  # A machine that stays takes the records of a temporary one and confirms them. Both ends run on
  # this database, each with tables of its own, and answer through the real routes.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_platform
  @moduletag spec: "ontic.platform.copy_receipts"

  import Ecto.Query, only: [from: 2]

  alias Ontic.Fleet.Copies.{Kept, Pull, Receipts}
  alias Ontic.Fleet.{Copies, Protocol, Served, Store}
  alias Ontic.{FleetStub, Instances, Projects, Repo, TestEnv}
  alias Ontic.Projects.Project

  @both [:work, :personal]

  # The projects of this test, with their names as versions.
  defmodule Names do
    @behaviour Ontic.Fleet.Copies.Kind

    @impl true
    def name, do: "names"

    @impl true
    def rows(domain) do
      from p in Project,
        where: p.domain == ^domain and like(p.repo_key, "copied/%"),
        select: %{key: p.slug, version: p.name}
    end

    @impl true
    def bodies(keys) do
      for p <- Repo.all(from p in Project, where: p.slug in ^keys),
          into: %{},
          do: {p.slug, %{"name" => p.name}}
    end
  end

  setup do
    Ontic.ToolsHelpers.clean_secrets(%{})
    FleetStub.use_stub!()
    TestEnv.put(Copies, kinds: [Names])
    link!()
    :ok
  end

  defp link!(entry \\ %{}) do
    path = Instances.peers_path()
    File.mkdir_p!(Path.dirname(path))

    entry =
      Map.merge(
        %{name: "annex", ssh_target: "me@annex", allowed_domains: @both, accepts_offload: true},
        entry
      )

    File.write!(path, Jason.encode!([entry]))
    File.chmod!(path, 0o600)
  end

  defp project!(name, domain \\ :work) do
    slug = "copied-#{System.unique_integer([:positive])}"
    attrs = %{name: name, slug: slug, domain: domain, repo_key: "copied/" <> slug}
    {:ok, project} = Projects.create(:owner, attrs)
    project
  end

  # annex is the temporary machine, and here both are one. `change` edits its answer.
  defp online!(change \\ fn _act, answer -> answer end) do
    test = self()

    FleetStub.online!("annex", %{"protocol_version" => Protocol.version()}, fn conn ->
      "/peer/v1/operator/copies/" <> act = conn.request_path
      send(test, {:asked, act})
      change.(act, as_temporary(fn -> endpoint(conn) end))
    end)
  end

  defp as_temporary(fun) do
    Served.learn_keeps("annex", ["yes"])
    TestEnv.put(Instances.Config, domains: @both, lifetime: :temporary)
    fun.()
  after
    TestEnv.put(Instances.Config, domains: @both, lifetime: :lasting)
  end

  defp endpoint(conn) do
    conn
    |> put_req_header("x-ontic-peer", "annex")
    |> OnticWeb.AgentEndpoint.call(OnticWeb.AgentEndpoint.init([]))
  end

  defp kept do
    for k <- Repo.all(from k in Kept, where: k.machine == "annex"),
        into: %{},
        do: {k.key, {k.domain, k.version, Jason.decode!(k.body)}}
  end

  defp asked(acts \\ []) do
    receive do
      {:asked, act} -> asked([act | acts])
    after
      0 -> Enum.reverse(acts)
    end
  end

  test "records are kept and confirmed once, and a changed one goes again" do
    birch = project!("Birch")
    fern = project!("Fern", :personal)
    online!()
    assert Receipts.count("annex", @both) == 2

    assert Pull.run("annex") == {:ok, 2}

    assert kept() == %{
             birch.slug => {:work, "Birch", %{"name" => "Birch"}},
             fern.slug => {:personal, "Fern", %{"name" => "Fern"}}
           }

    assert Receipts.count("annex", @both) == 0
    # Another keeper has confirmed nothing.
    assert Receipts.count("attic", @both) == 2

    asked()
    assert Pull.run("annex") == {:ok, 0}
    assert asked() == ["waiting"]

    {:ok, _} = Projects.update(:owner, birch, %{name: "Birch and elm"})
    assert Receipts.count("annex", @both) == 1
    assert Pull.run("annex") == {:ok, 1}
    assert {:work, "Birch and elm", %{"name" => "Birch and elm"}} = kept()[birch.slug]
  end

  test "more records than one answer holds all arrive" do
    for n <- 1..203, do: project!("Birch #{n}")
    online!()
    assert Pull.run("annex") == {:ok, 203}
    assert map_size(kept()) == 203
    assert Receipts.count("annex", @both) == 0
  end

  test "a record that arrives damaged is not kept and not confirmed" do
    project!("Birch")

    online!(fn
      "waiting", answer ->
        %{answer | resp_body: String.replace(answer.resp_body, "Birch\\", "Bitch\\")}

      _act, answer ->
        answer
    end)

    assert {:error, "A record of annex arrived damaged."} = Pull.run("annex")
    assert kept() == %{}
    assert asked() == ["waiting"]
    assert Receipts.count("annex", @both) == 1
  end

  test "receipts that do not arrive leave the records waiting, and the next run ends it" do
    project!("Birch")

    Process.put(:lost, true)

    online!(fn act, answer ->
      if act == "receipts" and Process.get(:lost), do: %{answer | status: 503}, else: answer
    end)

    # The receipt was kept there, and its answer was lost.
    assert {:error, "annex is restarting or away."} = Pull.run("annex")
    Process.put(:lost, false)
    assert Pull.run("annex") == {:ok, 0}
  end

  test "only the domains that both entries of the link have are copied" do
    project!("Birch")
    fern = project!("Fern", :personal)
    link!(%{allowed_domains: [:work]})
    online!()
    assert Pull.run("annex") == {:ok, 1}
    refute Map.has_key?(kept(), fern.slug)
    assert Receipts.count("annex", [:personal]) == 1
  end

  test "nothing is asked of a machine whose copies are not kept here, or that is older" do
    online!()
    link!(%{accepts_offload: false})
    assert Pull.run("annex") == {:error, :skipped}

    link!()
    Store.update("annex", &put_in(&1, [:snapshot, "protocol_version"], 11))
    assert Pull.run("annex") == {:error, :skipped}
    assert Pull.run("attic") == {:error, :skipped}
    assert asked() == []
  end

  describe "the routes" do
    defp post_as_annex(act, body, key \\ "operator-key") do
      FleetStub.write_key!("annex", key)

      build_conn()
      |> put_req_header("x-ontic-peer", "annex")
      |> put_req_header("authorization", "Bearer #{key}")
      |> put_req_header("content-type", "application/json")
      |> dispatch(
        OnticWeb.AgentEndpoint,
        :post,
        "/peer/v1/operator/copies/#{act}",
        Jason.encode!(body)
      )
    end

    test "answer 409 unless this machine is temporary and that one keeps its copies" do
      assert json_response(post_as_annex("waiting", %{kinds: ["names"]}), 409)
      TestEnv.put(Instances.Config, domains: @both, lifetime: :temporary)
      assert json_response(post_as_annex("waiting", %{kinds: ["names"]}), 409)
      Served.learn_keeps("annex", ["yes"])
      assert json_response(post_as_annex("waiting", %{kinds: ["names"]}), 200) == %{"rows" => []}
    end

    test "a receipt for a record of a domain the link does not have counts for nothing" do
      fern = project!("Fern", :personal)
      receipt = %{kind: "names", key: fern.slug, version: "Fern", sha256: "x"}
      link!(%{allowed_domains: [:work]})

      as_temporary(fn ->
        assert json_response(post_as_annex("receipts", %{receipts: [receipt]}), 200) ==
                 %{"kept" => 0}

        unknown = %{receipt | kind: "others"}

        assert json_response(post_as_annex("receipts", %{receipts: [unknown]}), 200) ==
                 %{"kept" => 0}

        assert json_response(post_as_annex("receipts", %{receipts: [%{kind: "names"}]}), 422)
      end)

      assert Receipts.count("annex", [:personal]) == 1
    end
  end
end
