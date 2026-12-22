defmodule Ontic.Repo.Migrations.ExtendSourceKinds do
  use Ecto.Migration

  @original ~w(slack_message slack_thread jira_issue jira_comment bw_ticket harness_turn archive_turn upload artifact manual)
  @added ~w(git_commit git_blob github_review github_pull_request truth_snapshot)

  def up do
    execute "SET LOCAL lock_timeout = '2s'"
    replace_check(@original ++ @added)
  end

  def down do
    execute "SET LOCAL lock_timeout = '2s'"

    # Keep readers running while ruling out incompatible rows and blocking new writes.
    execute "LOCK TABLE sources IN SHARE ROW EXCLUSIVE MODE"

    execute """
    DO $$
    BEGIN
      IF EXISTS (SELECT 1 FROM sources WHERE kind NOT IN (#{quoted(@original)})) THEN
        RAISE EXCEPTION 'Cannot narrow source kinds while Scribe evidence exists';
      END IF;
    END $$;
    """

    replace_check(@original)
  end

  defp quoted(kinds), do: Enum.map_join(kinds, ", ", &"'#{&1}'")

  defp replace_check(kinds) do
    execute """
    ALTER TABLE sources DROP CONSTRAINT sources_kind,
      ADD CONSTRAINT sources_kind CHECK (kind IN (#{quoted(kinds)})) NOT VALID
    """
  end
end
