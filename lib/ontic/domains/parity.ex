defmodule Ontic.Domains.Parity do
  @moduledoc """
  Compares the two domain readers before cutover. The legacy fields still
  decide access. Run mismatches/0 on a host to check all rows in one snapshot
  without returning any project names, profile names or message text.
  """
  import Ecto.Query
  alias Ontic.Domains.ProfileDomain
  alias Ontic.Repo

  @doc "Read the legacy mapping and Personal grant in the same snapshot."
  def profile(harness, name) do
    case mapping(harness, name) do
      {legacy, granted, _} -> {legacy, granted}
      nil -> nil
    end
  end

  def mapping(harness, name) do
    query =
      from m in ProfileDomain,
        where: m.harness == ^harness and m.profile == ^name,
        join: d in "domains",
        on: d.slug == "personal",
        left_join: g in "profile_grants",
        on: g.profile_domain_id == m.id and g.domain_id == d.id and g.active == true,
        select: {m.domain, not is_nil(g.domain_id), m.disabled}

    case Repo.one(query) do
      {nil, false, disabled} ->
        {nil, nil, disabled}

      {legacy, personal?, disabled} ->
        {legacy, if(personal?, do: :personal, else: :work), disabled}

      nil ->
        nil
    end
  end

  @tables ~w(profile_domains projects nodes sessions spaces bw_boards workers watches pr_watches schedules peer_outbox)

  @rows Enum.map_join(@tables, " UNION ALL ", fn table ->
          field = if table == "peer_outbox", do: "sender_domain", else: "domain"
          "SELECT '#{table}' AS source, #{field} AS legacy, domain_id FROM #{table}"
        end)

  @doc "Nonzero mismatch counts by source, including effective authorization decisions."
  def mismatches do
    for {source, %{mismatches: n}} <- comparisons(), n > 0, into: %{}, do: {source, n}
  end

  # Compute the domain requirements once per resource. A Work reader must
  # see every endpoint and project. The grant reader checks ID containment.
  @resources """
  SELECT 'nodes_visible' AS source, n.domain = 'work' AND (p.id IS NULL OR p.domain = 'work') AS work,
         array_remove(ARRAY[n.domain_id, p.domain_id], NULL) AS required
  FROM nodes n LEFT JOIN projects p ON p.id = n.project_id
  UNION ALL
  SELECT 'facts_visible',
         s.domain = 'work' AND (o.id IS NULL OR o.domain = 'work')
         AND (p.id IS NULL OR p.domain = 'work') AND (sp.id IS NULL OR sp.domain = 'work')
         AND (op.id IS NULL OR op.domain = 'work'),
         array_remove(ARRAY[s.domain_id, o.domain_id, p.domain_id, sp.domain_id, op.domain_id], NULL)
  FROM facts f JOIN nodes s ON s.id = f.subject_id
  LEFT JOIN nodes o ON o.id = f.object_node_id
  LEFT JOIN projects p ON p.id = f.project_id
  LEFT JOIN projects sp ON sp.id = s.project_id
  LEFT JOIN projects op ON op.id = o.project_id
  UNION ALL
  SELECT 'threads_visible', coalesce(p.domain, m.domain, 'work') = 'work',
         ARRAY[coalesce(p.domain_id, m.domain_id, keys.work)]
  FROM threads t CROSS JOIN keys
  LEFT JOIN projects p ON p.id = t.project_id
  LEFT JOIN profile_domains m ON m.harness = t.harness AND m.profile = t.profile
  UNION ALL
  SELECT 'worker_visibility', coalesce(p.domain = 'work' OR (w.project_id IS NULL AND w.domain = 'work'), false),
         ARRAY[coalesce(p.domain_id, w.domain_id, keys.personal)]
  FROM workers w CROSS JOIN keys LEFT JOIN projects p ON p.id = w.project_id
  UNION ALL
  SELECT source || '_visible', legacy = 'work', ARRAY[domain_id]
  FROM stored WHERE source IN ('projects', 'watches', 'pr_watches', 'schedules')
  """

  # Include an unmapped profile and all launch target kinds, even on an
  # empty host. A work-only runtime also refuses Personal profiles.
  @decisions """
  SELECT r.source, a.personal OR r.work AS legacy, r.required <@ a.grants AS shadow
  FROM resources r CROSS JOIN access a
  UNION ALL
  SELECT 'launches',
         (NOT $1 OR (NOT a.personal AND target <> 'personal')) AND
           (target = 'work' OR a.personal OR (target = 'plain' AND a.mapped)
            OR ($1 AND target IN ('plain', 'none'))),
         (NOT $1 OR (NOT keys.personal = ANY(a.grants) AND target <> 'personal')) AND
           CASE target WHEN 'work' THEN keys.work = ANY(a.grants)
                       WHEN 'personal' THEN keys.personal = ANY(a.grants)
                       WHEN 'plain' THEN (a.mapped OR $1) AND cardinality(a.grants) > 0
                       ELSE keys.default_id = ANY(a.grants) END
  FROM access a CROSS JOIN keys CROSS JOIN (VALUES ('work'), ('personal'), ('plain'), ('none')) t(target)
  UNION ALL
  SELECT 'tool_scope', coalesce(m.domain, 'work') = 'personal',
         coalesce(keys.personal = ANY(a.grants), false)
  FROM sessions s CROSS JOIN keys
  LEFT JOIN profile_domains m ON m.harness = s.harness AND m.profile = s.profile
  LEFT JOIN access a ON a.id = m.id
  UNION ALL
  SELECT 'schedule_launches', coalesce(p.domain = 'work', $1) OR coalesce(a.personal, false),
         coalesce(p.domain_id, keys.default_id) = ANY(coalesce(a.grants, ARRAY[keys.work]))
  FROM schedules s JOIN agents agent ON agent.id = s.agent_id
  JOIN agent_versions v ON v.agent_id = agent.id AND v.n = agent.version
  CROSS JOIN keys
  LEFT JOIN projects p ON p.id = agent.project_id
  LEFT JOIN profile_domains m ON m.harness = v.harness AND m.profile = v.profile
  LEFT JOIN access a ON a.id = m.id
  UNION ALL
  SELECT 'peer_routes', o.sender_domain = ANY(peer.allowed), o.domain_id = ANY(peer.ids)
  FROM peer_outbox o CROSS JOIN keys
  CROSS JOIN LATERAL (VALUES (ARRAY['work'], ARRAY[keys.work]),
                             (ARRAY['personal'], ARRAY[keys.personal]),
                             (ARRAY['work','personal'], ARRAY[keys.work,keys.personal])) peer(allowed, ids)
  """

  @doc "Aggregate comparison counts only. Peer routes cover each supported domain allowlist."
  def comparisons do
    result =
      Repo.query!(
        """
        WITH stored AS (#{@rows}),
        keys AS (
          SELECT w.id AS work, p.id AS personal, CASE WHEN $1 THEN w.id ELSE p.id END AS default_id
          FROM domains w CROSS JOIN domains p WHERE w.slug = 'work' AND p.slug = 'personal'
        ),
        access AS (
          SELECT m.id, m.domain IS NOT NULL AS mapped, coalesce(m.domain = 'personal', false) AS personal,
                 ARRAY(SELECT g.domain_id FROM profile_grants g
                       WHERE g.profile_domain_id = m.id AND g.active) AS grants
          FROM profile_domains m
          UNION ALL SELECT NULL, false, false, ARRAY[work] FROM keys
        ),
        resources AS (#{@resources}),
        comparisons AS (
          SELECT source, legacy IS NOT DISTINCT FROM d.slug AS legacy, true AS shadow
          FROM stored LEFT JOIN domains d ON d.id = stored.domain_id
          UNION ALL
          SELECT 'profile_grants', d.slug = 'work' OR coalesce(m.domain = 'personal', false), g.domain_id IS NOT NULL
          FROM profile_domains m CROSS JOIN domains d
          LEFT JOIN profile_grants g ON g.profile_domain_id = m.id AND g.domain_id = d.id AND g.active
          UNION ALL
          #{@decisions}
        )
        SELECT source, count(*), count(*) FILTER (WHERE legacy),
               count(*) FILTER (WHERE legacy IS DISTINCT FROM shadow)
        FROM comparisons GROUP BY source
        """,
        [Ontic.Instances.work_default?()]
      )

    Map.new(result.rows, fn [source, checked, allowed, mismatches] ->
      {source, %{checked: checked, allowed: allowed, mismatches: mismatches}}
    end)
  end
end
