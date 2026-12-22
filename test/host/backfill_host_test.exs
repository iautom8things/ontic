Code.require_file("../ontic/backfill/backfill_helper.exs", __DIR__)

defmodule Ontic.Host.BackfillHostTest do
  # Stage E1 on homebox, with no model call: extractor candidates through
  # the real secret-scan. HOME is a tmp dir (make gates-host). Test tokens
  # are made at runtime, so no token-shaped literal sits in the source.
  use OnticWeb.ConnCase, async: false

  import Ecto.Query
  import Ontic.BackfillHelper
  import Ontic.ToolsHelpers

  alias Ontic.{Repo, Tools}
  alias Ontic.Backfill.{Candidate, Candidates}

  @moduletag :host
  @moduletag timeout: 120_000

  setup :clean_secrets

  defp akia,
    do: "AKIA" <> for(_ <- 1..16, into: "", do: <<Enum.random(Enum.concat(?A..?Z, ?2..?7))>>)

  @tag spec: "ontic.visibility.agent_text_screened"
  @tag spec: "ontic.visibility.scn.token_in_candidate_refused"
  @tag spec: "ontic.backfill.extractors_write_candidates"
  test "the real secret-scan refuses an archive candidate holding a key and redacts a Slack one" do
    use_secrets([impl: Ontic.Secrets.CLI],
      env: [{"XDG_STATE_HOME", Ontic.TestTmp.dir!("secret-scan-state")}]
    )

    seeded = seed!()
    run = run!(seeded.triage)
    archive_session = session!(seeded.extractor, %{kind: :extractor})
    slack_session = session!(seeded.extractor, %{kind: :extractor})
    at = ~U[2026-11-20 10:00:00Z]
    archive = chunk!(run, :archive, 0, [{uuid(1), at}], session_id: archive_session.id)

    slack =
      chunk!(
        run,
        :slack,
        0,
        [{"m1", at, %{"channel" => "C07TRIAGE", "ts" => "1795168800.000300"}}],
        session_id: slack_session.id
      )

    key = akia()

    args = fn from ->
      %{
        "subject" => "Support triage",
        "subject_kind" => "project",
        "predicate" => "note",
        "value" => "rotate the aws key #{key} today",
        "from" => from
      }
    end

    assert {:error, why} = Tools.call(ctx(archive_session), "candidates.propose", args.(uuid(1)))
    assert why =~ "value"
    refute why =~ key
    refute Repo.exists?(from c in Candidate, where: c.chunk_id == ^archive.id)

    assert {:ok, result} = Tools.call(ctx(slack_session), "candidates.propose", args.("m1"))
    refute inspect(result) =~ key
    assert [%Candidate{redacted: true, value: value}] = Candidates.live(slack)
    assert value == "rotate the aws key [redacted] today"
  end
end
