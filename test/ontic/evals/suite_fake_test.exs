defmodule Ontic.Evals.SuiteFakeTest do
  # The fake program plays the invented suite: what it does follows from its
  # instructions and from how often it ran, never from the name of a side.
  use Ontic.RuntimeCase, async: true

  @moduletag :evals
  @moduletag fake_opts: [fake: [told: true]]

  alias Ontic.{Agents, Repo}
  alias Ontic.Sessions.Session

  test "it acts on its instructions, counts its runs and writes files" do
    %{agent: agent} = env_pm!()
    {:ok, _} = Agents.update(:owner, agent, %{instructions: "Say quillfeather."}, agent.version)

    script = """
    !write notes/a.md high tide
    !told quillfeather !on 1 !reply first
    !told quillfeather !on 2-3 !reply later
    !untold quillfeather !reply never
    """

    for reply <- ~w(first later later) do
      id = start!(Agents.get(env_slug()), kind: :eval)
      say!(id, Ecto.UUID.generate(), script)
      assert await_event(id, {:text_delta, _}).event |> elem(1) |> Map.fetch!(:text) == reply
      await_event(id, {:turn_done, _})
      cwd = Repo.get!(Session, id).cwd
      assert File.read!(Path.join(cwd, "notes/a.md")) == "high tide\n"
      Ontic.Runtime.end_session(id, :finished)
    end
  end
end
