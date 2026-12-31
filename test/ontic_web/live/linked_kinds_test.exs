defmodule OnticWeb.LinkedKindsTest do
  # The Schema tab of /memory for a linked machine. That machine is this Ontic, so the same kinds
  # stand here and over the link.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: "ontic.web.shell.req.linked_kinds"

  import Phoenix.LiveViewTest

  alias Ontic.{FleetStub, Ontology, Repo}
  alias Ontic.Ontology.{Kind, LinkKind}
  alias OnticWeb.Peer.ReadController

  @both %{"memory" => true, "memory_kinds" => true}

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!()
    {:ok, kind: kind!("Tide table"), link: link!("Moored at")}
  end

  defp key(label),
    do:
      "#{label |> String.downcase() |> String.replace(" ", "_")}_#{System.unique_integer([:positive])}"

  defp kind!(label) do
    {:ok, _} =
      Ontology.propose_kind({:system, :test}, %{key: key(label), label: label, family: :artifacts})

    Repo.get_by!(Kind, label: label, status: :proposed)
  end

  defp link!(label) do
    attrs = %{key: key(label), label: label, from_kinds: ["repo"], to_kinds: ["repo"]}

    {:ok, _} =
      Ontology.propose_link_kind(
        {:system, :test},
        Map.merge(attrs, %{object: :node, cardinality: :many})
      )

    Repo.get_by!(LinkKind, label: label, status: :proposed)
  end

  defp annex!(capabilities \\ @both, domains \\ [:work, :personal]) do
    FleetStub.online!("annex", %{"capabilities" => capabilities}, &there/1)
    FleetStub.link!("homebox", domains)
    # The page asks with the key it has for annex, and annex knows it as homebox's.
    FleetStub.write_key!("homebox", "key-for-annex")
  end

  defp there(conn) do
    conn
    |> Plug.Conn.put_req_header("x-ontic-peer", "homebox")
    |> OnticWeb.AgentEndpoint.call(OnticWeb.AgentEndpoint.init([]))
  end

  defp open(conn, path) do
    {:ok, view, _html} = live(conn, path)
    render_async(view, 5_000)
    view
  end

  # The tap, then the list that is read again after it.
  defp press(view, id) do
    view |> element(id) |> render_click()
    render_async(view, 5_000)
    render_async(view, 5_000)
    view
  end

  defp status(%schema{id: id}), do: Repo.get(schema, id).status

  test "the kinds read the same here and over the link, and are approved there", c do
    annex!()
    ids = ["#proposed-kind-#{c.kind.key}", "#proposed-link-#{c.link.key}", "#approved-kind-note"]
    here = open(c.conn, "/memory?tab=schema")
    there = open(c.conn, "/memory?instance=annex&tab=schema")

    for id <- ids do
      assert has_element?(there, id)
      assert text(here, id) == text(there, id)
    end

    assert has_element?(there, "#memory-not-listed", "People on annex are not listed here.")
    refute has_element?(here, "#memory-not-listed")

    press(there, "#approve-kind-#{c.kind.key}")
    assert status(c.kind) == :approved
    assert has_element?(there, "#linked-memory-said", "Approved kind Tide table.")
    assert has_element?(there, "#approved-kind-#{c.kind.key}")

    press(there, "#linked-memory-undo")
    assert status(c.kind) == :proposed
    assert has_element?(there, "#linked-memory-said", "Undone.")

    press(there, "#approve-link-kind-#{c.link.key}")
    assert status(c.link) == :approved
  end

  test "a declined kind goes below, and can still be approved", c do
    annex!()
    view = open(c.conn, "/memory?instance=annex&tab=schema")
    press(view, "#reject-kind-#{c.kind.key}")
    assert has_element?(view, "#linked-memory-said", "Declined Tide table.")
    refute has_element?(view, "#linked-memory-undo")
    refute has_element?(view, "#proposed-kind-#{c.kind.key}")
    press(view, "#approve-declined-kind-#{c.kind.key}")
    assert status(c.kind) == :approved
  end

  test "a kind that changed since is left alone, and the list is read again", c do
    annex!()
    view = open(c.conn, "/memory?instance=annex&tab=schema")
    {:ok, _} = Ontology.approve_kind(:owner, c.kind.key)
    press(view, "#reject-kind-#{c.kind.key}")
    assert status(c.kind) == :approved
    assert has_element?(view, "#linked-memory-said", "That kind changed since.")
    assert has_element?(view, "#approved-kind-#{c.kind.key}")
  end

  test "a machine for work alone shows its kinds over a link for work that manages it", c do
    Ontic.TestEnv.put(Ontic.Instances.Config, domains: [:work])
    Ontic.TestEnv.put(Ontic.Bw, Keyword.put(Ontic.Env.get(Ontic.Bw, []), :boards, []))
    root = Ontic.TestTmp.dir!("profiles")
    Ontic.TestEnv.put(Ontic.Runtime.Profiles, root: root, check_installed: true)
    snapshot = &ReadController.build_snapshot(DateTime.utc_now(), :all, :work, false, &1)
    assert snapshot.(true)["capabilities"]["memory_kinds"]
    refute snapshot.(false)["capabilities"]["memory_kinds"]

    annex!(@both, [:work])
    path = Ontic.Instances.peers_path()
    [entry] = path |> File.read!() |> Jason.decode!()
    File.write!(path, Jason.encode!([Map.put(entry, "whole_machine", true)]))
    view = open(c.conn, "/memory?instance=annex&tab=schema")
    press(view, "#approve-kind-#{c.kind.key}")
    assert status(c.kind) == :approved
  end

  test "an older Ontic, and a link for one domain, keep the page they had", c do
    annex!(%{"memory" => true})
    view = open(c.conn, "/memory?instance=annex&tab=schema")
    assert has_element?(view, "#linked-memory")
    refute has_element?(view, "#memory-tabs button", "Schema")
    line = "People and kinds on annex are not listed here."
    assert has_element?(view, "#memory-not-listed", line)

    here = open(c.conn, "/memory?tab=schema")
    assert has_element?(here, "#memory-not-listed", "Kinds on annex are not listed here.")
  end

  # The words of a row, without its ids and handlers.
  defp text(view, id) do
    html = view |> element(id) |> render()
    html |> LazyHTML.from_fragment() |> LazyHTML.text() |> String.split() |> Enum.join(" ")
  end
end
