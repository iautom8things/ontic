Code.require_file("helpers.exs", __DIR__)

defmodule Ontic.Workers.PickTest do
  # New workers on the owner's model for their domain (ontic.agents.follows_pick), on the fake
  # harness and git.
  # async: false -- contends on shared worker ticket_ref unique index
  use Ontic.RuntimeCase, async: false

  @moduletag :workers
  @moduletag spec: "ontic.agents.follows_pick"

  import Ontic.WorkersHelpers

  alias Ontic.{Agents, Repo, StartModels}
  alias Ontic.Sessions.Session

  setup %{seeded: s} do
    boards!(%{"triage" => [project: "triage", tickets: ~w(bw-pk1 bw-pk2 bw-pk3 bw-pk4)]})
    template!(%{harness: :claude, model: "opus", effort: :low})
    %{bearer: bearer} = caller!(s.pm)
    {:ok, bearer: bearer, domain: s.triage.domain}
  end

  defp ran!(bearer, ref, args \\ %{}) do
    session = Repo.get!(Session, start_worker!(bearer, ref, args)["session_id"])
    {session.harness, session.model, session.effort}
  end

  test "a worker starts on the pick when the template follows it and its start names nothing", %{
    bearer: bearer,
    domain: domain
  } do
    assert ran!(bearer, "bw-pk1") == {:claude, "opus", :low}

    choice = Enum.find(StartModels.choices_for(domain), &(&1.harness == :codex))
    pick = {:codex, choice.profile, "gpt-6-luna", "high"}
    assert :ok = StartModels.save_picks([{domain, pick}])

    # The owner changed the template by hand, so it has its own.
    {:ok, _} = StartModels.follow(Agents.get("worker"), false)
    assert ran!(bearer, "bw-pk2") == {:claude, "opus", :low}

    {:ok, _} = StartModels.follow(Agents.get("worker"))
    assert ran!(bearer, "bw-pk3") == {:codex, "gpt-6-luna", :high}

    named = %{"harness" => "claude", "model" => "sonnet"}
    assert {:claude, "sonnet", _} = ran!(bearer, "bw-pk4", named)
  end
end
