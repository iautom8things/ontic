defmodule OnticWeb.AskChecksTest do
  # What the pill and the window say about the checks of a pull request.
  use Ontic.DataCase, async: true

  alias Ontic.FleetStub
  alias Ontic.PrWatcher.Watch
  alias OnticWeb.AskChecks

  @moduletag :web_pages
  @moduletag spec: "ontic.web.shell.req.ask_kept"

  @asked "abc123def4567890abc123def4567890abc123de"
  @newer "fedcba9876543210fedcba9876543210fedcba98"

  defp watch!(fields) do
    now = DateTime.utc_now()

    Ontic.Repo.insert!(
      struct!(
        %Watch{
          repo_slug: "Northwind/Cedar",
          pr_number: 41,
          domain: :work,
          target_kind: :agent,
          target_ref: Ecto.UUID.generate(),
          status: :active,
          checks_state: :pending,
          head_sha: @asked,
          state_changed_at: now,
          expires_at: DateTime.add(now, 86_400)
        },
        fields
      )
    )
  end

  defp counts(passed, running, failed),
    do: %{"required_passed" => passed, "required_pending" => running, "required_failed" => failed}

  defp read(more \\ %{}),
    do:
      %{"repo" => "northwind/cedar", "number" => 41, "sha" => @asked}
      |> Map.merge(more)
      |> AskChecks.target()
      |> AskChecks.read()

  for {name, state, sha, counts, text, over?} <- [
        {"some run", :pending, @asked, {3, 2, 0}, "3/5 checks", false},
        {"one failed while others run", :failure, @asked, {2, 2, 1}, "1/5 failed", false},
        {"all passed", :success, @asked, {5, 0, 0}, "Passed 5/5", true},
        {"the last one ended with a failure", :failure, @asked, {4, 0, 1}, "Failed 1/5", true},
        {"a new commit starts", :pending, @newer, {0, 5, 0}, "New commit, 0/5", false},
        {"a new commit has no checks yet", nil, @newer, {0, 0, 0}, "New commit", false}
      ] do
    test "#{name}: #{text}" do
      {passed, running, failed} = unquote(Macro.escape(counts))

      watch!(
        checks_state: unquote(state),
        head_sha: unquote(sha),
        details: counts(passed, running, failed)
      )

      assert %{text: unquote(text), over?: unquote(over?)} = read()
    end
  end

  test "a passed new commit says that it is a new one" do
    watch!(checks_state: :success, head_sha: @newer, details: counts(5, 0, 0))
    assert %{text: "Passed 5/5", line: "New commit. 5 of 5 checks passed."} = read()
  end

  test "the watch that is still polled counts, then how the pull request ended" do
    assert %{text: "No longer watched", over?: true} = read()

    watch!(status: :merged)
    assert %{text: "Merged", over?: true} = read()

    watch = watch!(details: counts(3, 2, 0))
    assert %{text: "3/5 checks"} = read()

    Ontic.Repo.delete_all(Watch)
    watch!(%{status: :stopped, details: watch.details})
    assert %{text: "No longer watched"} = read()
  end

  describe "on a linked machine" do
    setup do
      FleetStub.use_stub!()
      :ok
    end

    defp annex!(status, state, {passed, running, failed}) do
      FleetStub.peer!("annex", %{
        status: status,
        snapshot: %{
          "pr_watches" => [
            Map.merge(counts(passed, running, failed), %{
              "id" => "watch-1",
              "repo_slug" => "northwind/cedar",
              "pr_number" => 41,
              "status" => "active",
              "checks_state" => state,
              "head_sha" => @asked
            })
          ]
        }
      })
    end

    test "its snapshot counts, and out of reach it keeps the last word" do
      annex!(:online, "pending", {3, 2, 0})
      assert %{text: "3/5 checks"} = read(%{"instance" => "annex"})

      annex!(:offline, "pending", {3, 2, 0})
      assert %{text: "3/5 checks, out of reach", over?: false} = read(%{"instance" => "annex"})

      annex!(:offline, "success", {5, 0, 0})
      assert %{text: "Passed 5/5", over?: true} = read(%{"instance" => "annex"})
    end

    test "a machine that sent nothing yet is out of reach, one that is gone is not watched" do
      FleetStub.peer!("annex", %{snapshot: nil})
      assert %{text: "Out of reach", over?: false} = read(%{"instance" => "annex"})
      assert %{text: "No longer watched"} = read(%{"instance" => "harbor"})
    end
  end

  test "only a well formed target comes back from the browser" do
    assert AskChecks.target(%{"repo" => "northwind/cedar", "number" => 41, "instance" => nil}) ==
             %{"repo" => "northwind/cedar", "number" => 41}

    refute AskChecks.target(%{"repo" => 7, "number" => 41})
    refute AskChecks.target(%{"repo" => String.duplicate("a", 201), "number" => 41})
    refute AskChecks.target("northwind/cedar")
  end
end
