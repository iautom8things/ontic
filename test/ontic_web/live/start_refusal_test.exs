defmodule OnticWeb.StartRefusalTest do
  # What a thread says when its session did not start: why, and what to do. A
  # linked machine's page shows the same words with this machine's name.
  use Ontic.DataCase, async: true

  @moduletag :web_pages

  alias Ontic.Agents.Version
  alias OnticWeb.ThreadLive.Thread

  @thread %Thread{kind: :chat, version: %Version{harness: :claude, profile: "work"}}

  defp catalog!(signed_in?) do
    Ontic.HostCatalog.put_for_test(%{
      profiles: %{claude: ["work"], codex: [], antigravity: [], grok: []},
      accounts: %{
        {:claude, "work"} => %{signed_in?: signed_in?, name: nil, at: DateTime.utc_now()}
      }
    })
  end

  @tag spec: "ontic.domains.req.launch_refuses"
  test "a signed-out login and a missing CLI each say what to do, and where" do
    catalog!(false)

    assert Thread.start_refusal(@thread, {:native_unavailable, :claude}) ==
             "work is not signed in. Sign in to Claude on this machine, then send again."

    assert Thread.start_refusal(@thread, {:native_unavailable, :claude}, "laptop") ==
             "work is not signed in. Sign in to Claude on laptop, then send again."

    catalog!(true)

    for reason <- [{:native_unavailable, :claude}, {:no_executable, :claude}, :enoent] do
      assert Thread.start_refusal(@thread, reason, "laptop") ==
               "Claude does not run on laptop. Install it there and sign in, then send again."
    end
  end

  @tag spec: "ontic.domains.req.launch_refuses"
  test "a refusal in words names the machine on a linked page" do
    assert Thread.start_refusal(@thread, {:refused, "It is off."}) == "It is off."

    assert Thread.start_refusal(@thread, {:refused, "It is off."}, "laptop") ==
             "On laptop: It is off."
  end

  @tag spec: "ontic.domains.req.launch_refuses"
  test "a profile this machine lacks names the way out" do
    catalog!(true)

    assert Thread.start_refusal(@thread, {:unknown_profile, :claude, "gone"}, "laptop") ==
             "laptop has no Claude profile named gone. Pick another one in the thread's model menu."
  end
end
