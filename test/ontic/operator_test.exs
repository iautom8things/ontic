defmodule Ontic.OperatorTest do
  # The Diagnose agent of an earlier release becomes the Operator, and nothing it
  # held is lost.
  # async: false -- truncates baseline seeds inside the sandbox
  use Ontic.DataCase, async: false

  import ExUnit.CaptureLog

  @moduletag :agents

  alias Ontic.{Agents, Diagnose, Domains, Instances, Ledger, Operator, Repo, Threads, Tools}
  alias Ontic.Agents.Icon
  alias Ontic.Sessions.Session

  @reads ~w(status.* conversations.read logs.* bw.* helpers.* thread.* messages.*
            routines.list routines.read)

  setup do
    truncate_seeds!()
    Instances.local!()
    Domains.seed!()
    :ok
  end

  # As an earlier release seeded it for an owner called Rae.
  @stock """
  You find out why something in Ontic failed. Rae tapped Diagnose on a
  failure, and Ontic's first message names what failed, the error, when,
  the records involved, the recent activity before it, the modules to start
  from and where Ontic's repo is.

  - Find the cause with evidence. Read the logs around the failure's time
    (logs.read with since, until and a pattern), the records (the status
    tools, and conversations.read for a session's transcript) and the code
    in Ontic's repo. State the cause in words, then list where you found it
    under Evidence.
  - Read the repo; never edit, commit or push it, and change no state in
    Ontic yourself.
  - Then give fix options, each with what it changes and its risk, and say
    which you lean to and why. Say how sure you are of the cause.
  - Offer to file a bw ticket on Ontic's board with the cause, the evidence
    and your lean. File it once Rae says yes.
  """

  defp diagnose!(attrs \\ %{}) do
    {:ok, %{agent: agent}} =
      Agents.create(
        {:system, :seeds},
        Map.merge(
          %{
            slug: "diagnose",
            name: "Diagnose",
            kind: :chat,
            instructions: @stock,
            tools: @reads,
            harness: :claude,
            model: "opus",
            profile: "personal",
            permission: :run_free
          },
          attrs
        )
      )

    agent
  end

  defp session!(agent, attrs \\ %{}) do
    {:ok, {_change, session}} =
      Ledger.transact({:system, :test}, "Made a session", fn _change ->
        Session
        |> struct!(
          Map.merge(
            %{
              agent_id: agent.id,
              agent_version_id: Agents.current_version(agent).id,
              kind: :chat,
              harness: :claude,
              profile: "personal",
              domain: :personal,
              status: :ended,
              end_reason: :ended_by_owner,
              mode: :run_free,
              started_at: DateTime.utc_now()
            },
            attrs
          )
        )
        |> Repo.insert()
      end)

    session
  end

  defp seed!, do: Ontic.Ontology.Seeds.run!()
  defp current(agent), do: agent.id |> Agents.get() |> Agents.current_version()

  @tag spec: "ontic.agents.seed_diagnose"
  test "Diagnose becomes the Operator on its own row, once, and keeps its history" do
    old = diagnose!()
    session = session!(old)
    {:ok, old} = Agents.pin(old)
    seed!()

    operator = Agents.get("operator")
    assert %{id: id, name: "Ontic Operator", pinned_at: pinned} = operator
    assert id == old.id and pinned == old.pinned_at
    assert Icon.stored(operator) == Icon.stored(old)
    assert Repo.get!(Session, session.id).agent_id == id
    # The version it ran on stands as it was.
    assert Enum.any?(Agents.versions(operator), &(&1.instructions == @stock))

    version = current(operator)
    assert version.instructions =~ Operator.opening()
    refute version.instructions =~ "change no state"
    granted = Enum.map(Tools.granted(version), & &1.name)
    for tool <- ~w(workers.read projects.create routines.list), do: assert(tool in granted)

    # Its old address finds it, and a second boot writes nothing.
    assert Agents.get("diagnose").id == id
    assert Operator.agent().id == id
    seed!()
    assert Agents.get("operator").version == operator.version
    assert Enum.count(Agents.list(), &(&1.slug in Operator.slugs())) == 1
  end

  @tag spec: "ontic.agents.seed_diagnose"
  test "what the owner changed stays: name, text, model, a removed tool and one switched off" do
    old = diagnose!(%{tools_off: ["workers.start"]})

    {:ok, _} =
      Agents.update(
        :owner,
        old,
        %{
          name: "Fixer",
          model: "sonnet",
          instructions: "Answer in Dutch.",
          tools: @reads -- ["bw.*"],
          tools_off: ["workers.start"]
        },
        1
      )

    seed!()
    operator = Agents.get("operator")
    version = current(operator)
    assert %{id: id, name: "Fixer"} = operator
    assert id == old.id
    assert version.model == "sonnet"
    assert String.starts_with?(version.instructions, Operator.opening())
    assert String.ends_with?(version.instructions, "Answer in Dutch.")
    refute "bw.*" in version.tools
    assert "workers.start" in Agents.tools_off(version)

    # A tool taken away after the change stays away too.
    {:ok, _} =
      Agents.update(:owner, operator, %{tools: version.tools -- ["watches.*"]}, version.n)

    seed!()
    refute "watches.*" in current(operator).tools
  end

  # Today's text of the Operator, and what the first three releases with one said.
  defp operator_texts do
    today =
      nil |> Ontic.Agents.Seeds.definitions(:home) |> Enum.find(&(&1.slug == "operator"))

    third =
      Regex.replace(~r/- Asked how this machine is.*\z/s, today.instructions, fn _ ->
        """
        - Another machine has an Operator of its own: messages.send to
          <machine>/operator, and say which machine you speak of. A project's
          planning belongs to its PM.
        """
      end)

    second =
      String.replace_prefix(
        third,
        "You are Ontic Operator on this machine.",
        "You operate Ontic on this machine."
      )

    first =
      Regex.replace(
        ~r/- Look yourself.*?(?=- Asked to do something)/s,
        second,
        fn _ ->
          """
          - Look yourself and answer with what you found. Asked if a worker or a thread
            is stuck, read its last output (workers.read, conversations.read) and say
            what it does now and what it waits for. "Check its thread" is no answer.
          - Start with the answer and keep it short. When you have to look something up
            first, say so in a few words before the first tool call.
          """
        end
      )

    {today.instructions, first, second, third}
  end

  defp operator!(text),
    do: diagnose!(%{slug: "operator", name: "Ontic Operator", instructions: text})

  @tag spec: "ontic.agents.seed_diagnose"
  test "an Operator still on an earlier release's text takes today's once, which says its name" do
    {today, first, second, third} = operator_texts()
    assert today =~ ~r/\AYou are Ontic Operator on this machine\. /
    refute today =~ "Diagnose"

    # What it was told as Diagnose does not count, also when the owner wrote that.
    operator = operator!("Answer in Dutch.")

    for {text, n} <- Enum.with_index([first, second, third], 1),
        do: {:ok, _} = Agents.update({:system, :seeds}, operator, %{instructions: text}, n)

    seed!()
    operator = Agents.get("operator")
    assert current(operator).instructions == today
    seed!()
    assert Agents.get("operator").version == operator.version

    # The owner goes back to the earlier text, and the next boot leaves it.
    {:ok, _} = Agents.update(:owner, operator, %{instructions: third}, operator.version)
    seed!()
    assert current(operator).instructions == third
  end

  @tag spec: "ontic.agents.seed_diagnose"
  test "an Operator whose text the owner changed keeps it" do
    {_today, _first, second, _third} = operator_texts()
    operator = operator!(second <> "Answer in Dutch.")
    seed!()
    assert current(operator).instructions == second <> "Answer in Dutch."
    assert Operator.agent().id == operator.id
  end

  @tag spec: "ontic.agents.seed_diagnose"
  test "an agent of the owner's under operator keeps its slug, and the Operator the old one" do
    {:ok, %{agent: theirs}} =
      Agents.create(:owner, %{
        slug: "operator",
        name: "Crane operator",
        kind: :chat,
        instructions: "Run the crane.",
        harness: :claude,
        model: "opus",
        profile: "personal",
        permission: :ask
      })

    # With none to upgrade, and with one.
    seed!()
    made = Operator.agent()
    assert made.slug == "diagnose" and made.id != theirs.id
    assert Operator.path() == "/chat/diagnose"
    assert Operator.operator?(made)
    refute Operator.operator?(theirs)

    seed!()
    assert Operator.agent() == made
    assert %{name: "Crane operator", version: 1} = Agents.get("operator")
    assert current(theirs).instructions == "Run the crane."
  end

  @tag spec: "ontic.agents.seed_diagnose"
  test "a Diagnose that an earlier release made again goes away unless it was used" do
    operator = diagnose!()
    seed!()

    unused = diagnose!()
    seed!()
    assert %{archived_at: %DateTime{}} = Agents.get(unused.id)
    assert Agents.get("diagnose").id == operator.id

    used = diagnose!()
    session!(used)
    seed!()
    assert %{archived_at: nil, slug: "diagnose"} = Agents.get(used.id)
    assert Operator.agent().id == operator.id
  end

  @tag spec: "ontic.web.shell.req.diagnose_thread"
  test "a thread of its own on the Operator says nothing about a failure sent to its chat" do
    diagnose!()
    seed!()
    operator = Operator.agent()
    {:ok, thread} = Threads.create_standalone(%{agent_id: operator.id}, by: :owner)
    chat = session!(operator, %{status: :idle, end_reason: nil})
    session!(operator, %{status: :idle, end_reason: nil, thread_id: thread.id})

    {:ok, _} =
      Ledger.transact({:system, :test}, "Sent a failure", fn _change ->
        Repo.insert(%Ontic.Runtime.Inbox.Row{
          session_id: chat.id,
          message_id: "diagnose-1",
          by: :owner,
          text: "It broke"
        })
      end)

    assert Diagnose.sent?(operator, "diagnose-1")
  end

  for {set, profile, permission} <- [
        {:home, "personal", :run_free},
        {:work, "default", :run_free},
        {:starter, "default", :ask}
      ] do
    @tag spec: "ontic.agents.seed_diagnose"
    test "an old Diagnose on the #{set} set becomes the Operator in whatever state it was left" do
      seed_set = unquote(set)
      if seed_set != :home, do: Ontic.TestEnv.put(Instances.Config, seed_set: seed_set)

      for left <- [:archived, :empty_text, :blank_text, :renamed, :live] do
        text = %{empty_text: "", blank_text: " \n"}
        name = if left == :renamed, do: "Doctor", else: "Diagnose"

        old =
          diagnose!(%{
            name: name,
            instructions: Map.get(text, left, @stock),
            profile: unquote(profile),
            permission: unquote(permission)
          })

        live = if left == :live, do: session!(old, %{status: :running, end_reason: nil})
        if left == :archived, do: {:ok, _} = Agents.archive(:owner, old)

        assert capture_log(fn -> assert :ok = seed!() end) =~ ~r/\A(?!.*did not become)/s
        operator = Agents.get("operator")
        assert {left, operator.id} == {left, old.id}
        assert operator.name == if(left == :renamed, do: "Doctor", else: "Ontic Operator")
        assert is_nil(operator.archived_at) == (left != :archived)

        version = current(operator)
        assert String.starts_with?(version.instructions, Operator.opening())
        refute version.instructions =~ "called Diagnose"
        assert {version.profile, version.permission} == {unquote(profile), unquote(permission)}

        # A session that runs goes on, on the version it started with.
        if live do
          assert %{status: :running, agent_version_id: v1} = Repo.get!(Session, live.id)
          assert v1 == live.agent_version_id and v1 != version.id
        end

        assert :ok = seed!()
        assert Agents.get("operator").version == operator.version

        # Its address is free again for the next one.
        {:ok, _} =
          Ledger.transact({:system, :test}, "Make room", fn _change ->
            {:ok, operator |> Ecto.Changeset.change(slug: operator.id) |> Repo.update!()}
          end)

        for %{slug: "operator"} = made <- Agents.list(), do: flunk("a second one: #{made.id}")
      end
    end
  end

  @tag spec: "ontic.agents.seed_diagnose"
  test "a Diagnose that cannot change stays as it was, and Ontic starts" do
    old = diagnose!()
    # No agent may go by the owner's name.
    Ontic.TestEnv.put(Ontic.Identity, display_name: "Ontic Operator")

    log = capture_log(fn -> assert :ok = seed!() end)
    assert log =~ "Diagnose did not become the Operator"
    assert log =~ "is reserved"
    refute log =~ "You find out why"

    assert %{slug: "diagnose", name: "Diagnose", version: 1} = Agents.get(old.id)
    assert Agents.get("chief-of-staff")
    # It is the one that failures go to, with no second one beside it.
    assert Operator.agent().id == old.id
    assert Operator.path() == "/chat/diagnose"
    assert Agents.get("operator") == nil

    # The next start tries again.
    Ontic.TestEnv.put(Ontic.Identity, display_name: "Rae")
    seed!()
    assert Agents.get("operator").id == old.id
  end
end
