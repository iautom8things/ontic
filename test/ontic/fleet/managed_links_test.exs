defmodule Ontic.Fleet.ManagedLinksTest do
  # The first start writes who manages this machine, by what each link could do until then.
  # async: false -- it clears the committed seeds, whose work project no personal machine holds.
  use Ontic.DataCase, async: false

  @moduletag :web_platform
  @moduletag spec: "ontic.access.req.manages_machine"

  import Ontic.ToolsHelpers, only: [put_env: 2]

  alias Ontic.Fleet.ManagedLinks
  alias Ontic.{Instances, Ledger, Repo}
  alias Ontic.Projects.Project

  setup do
    Ontic.DataCase.truncate_seeds!()
    Ontic.TestTmp.own_root!(:config)
    put_env(Ontic.Bw, Keyword.put(Ontic.Env.get(Ontic.Bw, []), :boards, []))
    put_env(Ontic.Runtime.Profiles, root: Ontic.TestTmp.dir!("profiles"), check_installed: true)
    put_env(Instances.Config, domains: [:work], enabled_harnesses: [:claude])
    :ok
  end

  defp entry(name, domains, more \\ %{}),
    do: Map.merge(%{"name" => name, "ssh_target" => "me@x", "allowed_domains" => domains}, more)

  defp list!(entries) do
    path = Instances.peers_path()
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, Jason.encode!(entries))
    File.chmod!(path, 0o600)
  end

  # The seeds are gone, and with them the kinds a project made by hand needs.
  defp garden! do
    home = Instances.reconcile!().id
    project = %Project{name: "Garden", slug: "garden", domain: :personal, home_instance_id: home}

    {:ok, _} =
      Ledger.transact({:system, :test}, "A fixture", fn _ -> {:ok, Repo.insert!(project)} end)
  end

  defp manages,
    do:
      for(
        name <- ~w(annex birch pine),
        into: %{},
        do: {name, Instances.whole_machine?(name)}
      )

  test "each link keeps what it could do, and a row of the other domain takes nothing away later" do
    list!([
      entry("annex", ["work"], %{"note" => "kept"}),
      entry("birch", ["personal"]),
      entry("pine", ["work", "personal"])
    ])

    ManagedLinks.settle()
    assert manages() == %{"annex" => true, "birch" => false, "pine" => true}
    assert [%{"note" => "kept"} | _] = Instances.peers_path() |> File.read!() |> Jason.decode!()

    garden!()
    before = File.read!(Instances.peers_path())
    ManagedLinks.settle()
    assert File.read!(Instances.peers_path()) == before
    assert manages()["annex"]
  end

  test "a link that saw a part of this machine gets no more" do
    garden!()
    # Both domains see it all, whatever is here, so that one manages.
    list!([entry("annex", ["work"]), entry("pine", ["work", "personal"])])
    ManagedLinks.settle()
    assert manages() == %{"annex" => false, "birch" => false, "pine" => true}
  end

  test "an entry that somebody writes later is for the owner to say" do
    list!([entry("annex", ["work"], %{"whole_machine" => false}), entry("birch", ["work"])])
    ManagedLinks.settle()
    assert manages() == %{"annex" => false, "birch" => false, "pine" => false}
  end

  test "no list and one that cannot be read stay as they are" do
    File.rm(Instances.peers_path())
    ManagedLinks.settle()
    refute File.exists?(Instances.peers_path())
    list!([])
    File.write!(Instances.peers_path(), "{")
    assert ManagedLinks.settle() == :ok
    assert File.read!(Instances.peers_path()) == "{"
  end
end
