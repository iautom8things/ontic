defmodule Ontic.Repo.Migrations.TitleSlackSources do
  # The backfill and refresh wrote Slack sources with no title, so the
  # project page showed their channel ids (ontic.backfill.slack_sources_titled).
  # This titles each untitled Slack source from the approved source lists:
  # the entry whose id is the locator's channel, else the one whose name is,
  # the source's own project's list first. A source no entry matches keeps
  # no title. One ledgered change by {:system, :migrations}; down clears the
  # titles that change wrote, in a change of its own. Plain queries, not the
  # app's schemas, so a later column never breaks this migration.
  use Ecto.Migration

  @reason "Titled Slack sources from the approved source lists"

  def up do
    entries = entries()

    %{rows: rows} =
      repo().query!("""
      SELECT id, locator, project_id FROM sources
      WHERE kind IN ('slack_message', 'slack_thread') AND coalesce(title, '') = ''
      """)

    titled =
      for [id, locator, project_id] <- rows,
          title = title(entries, locator["channel"], project_id),
          do: [title, id]

    ledgered(@reason, titled, "UPDATE sources SET title = $1 WHERE id = $2")
  end

  def down do
    %{rows: rows} =
      repo().query!(
        """
        SELECT DISTINCT r.row_id::uuid FROM change_rows r JOIN changes c ON c.id = r.change_id
        WHERE c.actor_kind = 'system' AND c.actor_id = 'migrations' AND c.reason = $1
          AND r.table_name = 'sources'
        """,
        [@reason]
      )

    ledgered(
      "Cleared the Slack source titles the lists gave",
      rows,
      "UPDATE sources SET title = NULL WHERE id = $1"
    )
  end

  # Runs `sql` once per row of params inside one change by
  # {:system, :migrations}, or writes nothing when there are none.
  defp ledgered(_reason, [], _sql), do: :ok

  defp ledgered(reason, params, sql) do
    change_id = Ecto.UUID.bingenerate(version: 7)

    repo().insert_all("changes", [
      %{
        id: change_id,
        actor_kind: "system",
        actor_id: "migrations",
        reason: reason,
        at: NaiveDateTime.utc_now()
      }
    ])

    repo().query!("SELECT set_config('ontic.change_id', $1, true)", [Ecto.UUID.load!(change_id)])
    Enum.each(params, &repo().query!(sql, &1))
    repo().query!("SELECT set_config('ontic.change_id', '', true)")
  end

  # Every Slack entry of an approved list, with its project and title.
  defp entries do
    %{rows: rows} =
      repo().query!(
        "SELECT project_id, sources FROM source_lists WHERE status = 'approved' ORDER BY approved_at"
      )

    for [project_id, sources] <- rows,
        %{"kind" => "slack"} = entry <- sources,
        title = slack_title(entry),
        do: %{project_id: project_id, id: entry["id"], name: entry["name"], title: title}
  end

  defp title(entries, channel, project_id) when is_binary(channel) do
    {own, rest} = Enum.split_with(entries, &(&1.project_id == project_id))
    ordered = own ++ rest

    match =
      Enum.find(ordered, &(&1.id == channel)) ||
        Enum.find(ordered, &(name_key(&1.name) == name_key(channel)))

    match && match.title
  end

  defp title(_entries, _channel, _project_id), do: nil

  defp name_key(name) when is_binary(name),
    do: name |> String.trim() |> String.trim_leading("#") |> String.downcase()

  defp name_key(_name), do: nil

  # Ontic.Sources.slack_title/1 as of this migration.
  defp slack_title(%{"name" => name} = entry) when is_binary(name) do
    name = String.trim(name)

    cond do
      name == "" or slack_id?(name) -> nil
      Regex.match?(~r/^[a-z0-9][a-z0-9._-]*$/, name) and not dm_id?(entry["id"]) -> "#" <> name
      true -> name
    end
  end

  defp slack_title(_entry), do: nil

  defp slack_id?(text), do: Regex.match?(~r/\b[CDG](?=[A-Z0-9]*\d)[A-Z0-9]{8,}\b/, text)

  defp dm_id?("D" <> _ = id), do: slack_id?(id)
  defp dm_id?(_id), do: false
end
