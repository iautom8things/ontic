defmodule Ontic.Tools.StatusGoOnTest do
  # Whether an ended session can go on, as status.sessions says it.
  use Ontic.DataCase, async: true, group: :logins

  @moduletag :tools
  @moduletag spec: "ontic.tools.status_sessions"

  import Ontic.ToolsHelpers

  alias Ontic.{Domains, Ledger, Repo, Threads, Tools}
  alias Ontic.Holds.Hold

  setup do
    s = seed!()
    home = Ontic.TestTmp.dir!("codex-home")
    File.mkdir_p!(Path.join(home, "sessions"))
    %{s: s, home: home}
  end

  # An ended session in a thread of its own, whose conversation the harness still has.
  defp ended!(c, attrs) do
    {:ok, thread} = Threads.create(c.s.triage, %{title: "Fix login"}, by: :owner)
    id = "c" <> String.replace(Ecto.UUID.generate(), "-", "")
    File.write!(Path.join([c.home, "sessions", "rollout-1-#{id}.jsonl"]), "")

    session!(
      c.s.pm,
      Map.merge(
        %{
          thread_id: thread.id,
          harness: :codex,
          profile: "work",
          harness_session_id: id,
          pointer: %{"home" => c.home, "id" => id},
          status: :ended,
          end_reason: :idle,
          ended_at: DateTime.utc_now()
        },
        attrs
      )
    )
  end

  defp said(c) do
    later = DateTime.add(DateTime.utc_now(), 1, :minute)
    {:ok, %{ended: ended}} = Tools.call(ctx(session!(c.s.pm), later), "status.sessions", %{})
    Map.new(ended, &{&1.id, &1.can_go_on})
  end

  test "it names the way on, or says no", c do
    tomorrow = DateTime.add(DateTime.utc_now(), 1, :day)
    asked = ended!(c, %{})
    older = ended!(c, %{})
    session!(c.s.pm, %{thread_id: older.thread_id})

    {:ok, _} =
      Ledger.transact({:system, :test}, "An ask", fn _change ->
        {:ok,
         Repo.insert!(%Hold{
           n: 900_001,
           ref: Hold.ref(900_001),
           kind: :ask,
           target: "Which branch?",
           status: :pending,
           agent_id: asked.agent_id,
           session_id: asked.id
         })}
      end)

    expected = %{
      ended!(c, %{}).id => "resume",
      ended!(c, %{end_reason: :login_expired}).id => "sign in",
      ended!(c, %{end_reason: :quota, reset_at: tomorrow}).id => "after the limit resets",
      ended!(c, %{end_reason: :quota}).id => "resume",
      ended!(c, %{pointer: %{"home" => c.home, "id" => "gone"}}).id => "no",
      ended!(c, %{kind: :side_chat}).id => "no",
      asked.id => "waits for the owner",
      older.id => "went on already"
    }

    assert said(c) == expected

    {:ok, _} = Domains.set_profile_disabled(:owner, {:codex, "work"}, true)

    assert said(c)[Enum.find_value(expected, fn {id, words} -> words == "sign in" && id end)] ==
             "no"
  end
end
