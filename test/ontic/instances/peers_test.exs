defmodule Ontic.Instances.PeersTest do
  # peers.json: what loads, what is refused and why, the self false rows it
  # reconciles, the self row it never touches, and the fleet it fills.
  use Ontic.DataCase, async: true

  @moduletag :projects

  import Ecto.Query, only: [from: 2]

  alias Ontic.Fleet.Store
  alias Ontic.Instances
  alias Ontic.Projects.Instance

  defp write!(dir, peers) do
    path = Path.join(dir, "peers.json")
    File.write!(path, Jason.encode!(peers))
    File.chmod!(path, 0o600)
    path
  end

  defp name(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"

  defp peer_rows, do: Repo.all(from i in Instance, where: not i.self, order_by: i.name)

  @tag spec: "ontic.platform.peer_registry"
  test "a linked machine that can run work here has the terminals, unless its entry says otherwise" do
    Ontic.FleetStub.use_stub!()
    Ontic.FleetStub.link!("annex")

    may? = fn fields ->
      change = fn [entry] ->
        kept = Map.take(entry, ~w(name ssh_target ssh_key_path allowed_domains))
        {:ok, [Map.merge(kept, fields)]}
      end

      :ok = Ontic.HostFiles.update_json(Instances.peers_path(), [], change)
      Instances.may_terminal_here?("annex")
    end

    reads = %{"may_start_here" => false, "whole_machine" => false}

    # An entry from before says nothing of terminals.
    assert may?.(%{})
    assert may?.(%{reads | "may_start_here" => true})
    assert may?.(%{reads | "whole_machine" => true})
    assert may?.(%{"allowed_domains" => ["work"]})
    refute may?.(%{"allowed_domains" => ["work"], "may_start_here" => false})
    refute may?.(reads)
    refute may?.(%{"may_call_here" => false})

    # A false alone came from a save and not from the owner.
    assert may?.(%{"may_terminal_here" => false})
    refute may?.(Map.put(reads, "may_terminal_here", false))

    # The owner's word wins over both.
    refute may?.(%{"may_terminal_here" => false, "terminals_off" => true})
    assert may?.(Map.put(reads, "may_terminal_here", true))

    refute Instances.may_terminal_here?("unlisted")

    # A word that is neither closes the whole entry, as with every other switch.
    refute may?.(%{"may_terminal_here" => "yes"})
  end

  @tag :tmp_dir
  @tag spec: "ontic.platform.peer_registry"
  test "read_peers validates entries and load_peers reconciles non-self rows and the fleet",
       %{tmp_dir: dir} do
    assert Instances.read_peers(Path.join(dir, "missing.json")) ==
             {:ok, %{peers: [], refused: []}}

    me = Instances.local!()
    [a, b] = Enum.sort([name("alpha"), name("beta")])

    bad_path =
      write!(dir, [
        %{"name" => a, "ssh_target" => "me@" <> a, "allowed_domains" => ["work"]},
        %{"name" => "--", "ssh_target" => "me@x", "allowed_domains" => ["work"]},
        %{"name" => Instances.name(), "ssh_target" => "me@me", "allowed_domains" => ["work"]},
        %{"name" => "nodomain", "ssh_target" => "me@x", "allowed_domains" => ["play"]},
        %{
          "name" => "vague",
          "ssh_target" => "me@x",
          "allowed_domains" => ["work"],
          "may_call_here" => "no"
        }
      ])

    assert {:ok, %{peers: [%{name: ^a}], refused: refused}} = Instances.read_peers(bad_path)
    assert length(refused) == 4
    assert {"vague", "needs may_call_here as true or false"} in refused

    path =
      write!(dir, [
        %{
          "name" => a,
          "ssh_target" => "me@" <> a,
          "allowed_domains" => ["personal", "work"],
          "ssh_key_path" => "~/.ssh/ontic-peer",
          "shared_projects" => "a word of a newer Ontic"
        },
        %{
          "name" => b,
          "ssh_target" => "me@" <> b,
          "allowed_domains" => ["work"],
          "enabled" => false,
          "may_call_here" => false,
          "shared_projects" => "full"
        }
      ])

    assert {:ok, [%{name: ^a}, %{name: ^b}]} = Instances.load_peers(path)

    assert [
             %Instance{name: ^a, self: false, domains: [:work, :personal]} = row_a,
             %Instance{name: ^b, self: false, domains: [:work]}
           ] = peer_rows()

    assert [
             %{
               name: ^a,
               status: :offline,
               enabled: true,
               may_call_here: true,
               may_start_here: true,
               spillover_here: false,
               whole_machine: true,
               shared_projects: :messages
             } = fleet_a,
             # Its entry says nothing about starts, so they follow may_call_here.
             %{
               name: ^b,
               status: :offline,
               enabled: false,
               may_call_here: false,
               may_write_here: false,
               may_ask_here: false,
               may_start_here: false,
               shared_projects: :full
             }
           ] = Store.list()

    assert fleet_a.last_seen_at == nil
    assert fleet_a.instance_id == row_a.id
    assert fleet_a.ssh_key_path == "~/.ssh/ontic-peer"

    File.write!(
      path,
      Jason.encode!([%{"name" => a, "ssh_target" => "me@" <> a, "allowed_domains" => ["work"]}])
    )

    assert {:ok, [_]} = Instances.load_peers(path)
    assert [%Instance{id: id, domains: [:work]}] = peer_rows()
    assert id == row_a.id
    assert [%{name: ^a}] = Store.list()
    assert Repo.one!(from i in Instance, where: i.self) == me
  end
end
