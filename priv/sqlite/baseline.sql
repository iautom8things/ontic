-- frozen
-- Written by mix ontic.sqlite.baseline from the Postgres migrations. Do not edit.
-- Covers: 20261204203922 20261204223127 20261204223129 20261205002752 20261205090000 20261205090100 20261205093000 20261205100000 20261205110000 20261205113000 20261205130000 20261205140000 20261205150000 20261205160000 20261205170000 20261205180000 20261205215050 20261205230000 20261206125551 20261206130000 20261206150000 20261206170000 20261206205942 20261206224320 20261207120000 20261207155802 20261207203545 20261207205118 20261207205120 20261207210132 20261207230740 20261208011204 20261208011205 20261208034159 20261208052855 20261208052906 20261208072151 20261208115500 20261208115536 20261208125856 20261208202536 20261209002210 20261209015032 20261209144703 20261209152306 20261209164951 20261209174144 20261209185829 20261209194112 20261209203000 20261210020000 20261210031433 20261210033710 20261210040000 20261210044736 20261210082122 20261210090000 20261210120000 20261210120100 20261210130000 20261210140000 20261210140100 20261210190000 20261210200000 20261210210000 20261210210300 20261210210400 20261210210500 20261210213803 20261210230000 20261210233000 20261211023921 20261211033512 20261211035953 20261211040300 20261211051923 20261211065251 20261211065859 20261211120000 20261211120100 20261211140000 20261211150100 20261211160000 20261211170000 20261211172541 20261211181621 20261211230139 20261212004137 20261212011530 20261212112909 20261212112912 20261212220916 20261212220919 20261212233015 20261212233016 20261213011325 20261213015213 20261213015214 20261213063500 20261213064706 20261213084023 20261213084026 20261213084114 20261213090959 20261213091634 20261213091635 20261213091636 20261213122038 20261213133000 20261213133051 20261213141119 20261213141120 20261213162640 20261213163532 20261214195247 20261214195733 20261215021938 20261215045318 20261215090515 20261215131439 20261215143302 20261215165219 20261215172110 20261215212425 20261216113159 20261216142358 20261216143454 20261216151311 20261216201627 20261216234255 20261216235211 20261217002101 20261217020109 20261217105922 20261217132153 20261218045020 20261218045529 20261218045530 20261218053031 20261218054419 20261218100447 20261218100515 20261218175533 20261218175820 20261218181830 20261221200000 20261224120000 20261225120000
-- Tables and indexes.
CREATE TABLE "accounts" (
  "id" TEXT NOT NULL,
  "system" TEXT NOT NULL,
  "workspace" TEXT,
  "external_id" TEXT NOT NULL,
  "is_bot" BOOL NOT NULL DEFAULT 0,
  "node_id" TEXT,
  "first_seen" TEXT NOT NULL,
  "last_seen" TEXT NOT NULL,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  CONSTRAINT "accounts_pkey" PRIMARY KEY (id),
  CONSTRAINT "accounts_system" CHECK ((system IN ('slack_user', 'slack_bot', 'jira_user', 'github_user'))),
  CONSTRAINT "accounts_node_id_fkey" FOREIGN KEY (node_id) REFERENCES nodes(id)
);

CREATE TABLE "agent_promises" (
  "id" TEXT NOT NULL,
  "project_id" TEXT,
  "thread_id" TEXT,
  "session_id" TEXT,
  "agent_id" TEXT,
  "domain" TEXT NOT NULL DEFAULT 'work',
  "summary" TEXT NOT NULL,
  "next_action" TEXT,
  "wake_trigger" TEXT NOT NULL DEFAULT 'manual',
  "status" TEXT NOT NULL DEFAULT 'open',
  "resolution" TEXT,
  "due_at" TEXT,
  "resolved_at" TEXT,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  "reminded_at" TEXT,
  CONSTRAINT "agent_promises_pkey" PRIMARY KEY (id),
  CONSTRAINT "agent_promises_status" CHECK ((status IN ('open', 'blocked', 'done', 'cancelled'))),
  CONSTRAINT "agent_promises_wake_trigger" CHECK ((wake_trigger IN ('worker_done', 'pr_event', 'decision_answered', 'watch', 'manual'))),
  CONSTRAINT "agent_promises_agent_id_fkey" FOREIGN KEY (agent_id) REFERENCES agents(id) ON DELETE SET NULL,
  CONSTRAINT "agent_promises_project_id_fkey" FOREIGN KEY (project_id) REFERENCES projects(id) ON DELETE SET NULL,
  CONSTRAINT "agent_promises_session_id_fkey" FOREIGN KEY (session_id) REFERENCES sessions(id) ON DELETE SET NULL,
  CONSTRAINT "agent_promises_thread_id_fkey" FOREIGN KEY (thread_id) REFERENCES threads(id) ON DELETE SET NULL
);

CREATE TABLE "agent_versions" (
  "id" TEXT NOT NULL,
  "agent_id" TEXT NOT NULL,
  "n" INTEGER NOT NULL,
  "instructions" TEXT NOT NULL DEFAULT '',
  "tools" JSON_TEXT NOT NULL DEFAULT '[]',
  "skills" JSON_TEXT NOT NULL DEFAULT '[]',
  "mcpd_mounts" JSON_TEXT NOT NULL DEFAULT '[]',
  "builtin_tools" BOOL NOT NULL DEFAULT 1,
  "harness" TEXT NOT NULL,
  "model" TEXT NOT NULL,
  "profile" TEXT NOT NULL,
  "permission" TEXT NOT NULL,
  "change_id" TEXT NOT NULL,
  "inserted_at" TEXT NOT NULL,
  "effort" TEXT,
  "autonomy" JSON_TEXT NOT NULL DEFAULT '{}',
  "blueprint_role" TEXT CONSTRAINT "agent_versions_blueprint_role_limit" CHECK (length("blueprint_role") <= 255),
  "default_instance" TEXT CONSTRAINT "agent_versions_default_instance_limit" CHECK (length("default_instance") <= 255),
  CONSTRAINT "agent_versions_pkey" PRIMARY KEY (id),
  CONSTRAINT "agent_versions_effort" CHECK ((effort IN ('low', 'medium', 'high', 'xhigh', 'max', 'ultra', 'persistent'))),
  CONSTRAINT "agent_versions_harness" CHECK ((harness IN ('claude', 'codex', 'antigravity', 'grok'))),
  CONSTRAINT "agent_versions_permission" CHECK ((permission IN ('run_free', 'ask'))),
  CONSTRAINT "agent_versions_agent_id_fkey" FOREIGN KEY (agent_id) REFERENCES agents(id),
  CONSTRAINT "agent_versions_change_id_fkey" FOREIGN KEY (change_id) REFERENCES changes(id)
);

CREATE TABLE "agents" (
  "id" TEXT NOT NULL,
  "slug" TEXT NOT NULL,
  "name" TEXT NOT NULL,
  "kind" TEXT NOT NULL,
  "project_id" TEXT,
  "version" INTEGER NOT NULL,
  "icon_shape" TEXT,
  "icon_hue" TEXT,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  "archived_at" TEXT,
  "settled_at" TEXT,
  "snoozed_until" TEXT,
  CONSTRAINT "agents_pkey" PRIMARY KEY (id),
  CONSTRAINT "agents_kind" CHECK ((kind IN ('chat', 'worker_template', 'system'))),
  CONSTRAINT "agents_project_id_fkey" FOREIGN KEY (project_id) REFERENCES projects(id)
);

CREATE TABLE "archive_files" (
  "id" TEXT NOT NULL,
  "archive_id" TEXT NOT NULL,
  "project_id" TEXT NOT NULL,
  "name" TEXT NOT NULL,
  "path" TEXT NOT NULL,
  "sha256" TEXT NOT NULL,
  "size" INTEGER NOT NULL,
  "record_count" INTEGER NOT NULL DEFAULT 0,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  CONSTRAINT "archive_files_pkey" PRIMARY KEY (id),
  CONSTRAINT "archive_files_archive_id_fkey" FOREIGN KEY (archive_id) REFERENCES archives(id),
  CONSTRAINT "archive_files_project_id_fkey" FOREIGN KEY (project_id) REFERENCES projects(id)
);

CREATE TABLE "archives" (
  "id" TEXT NOT NULL,
  "project_id" TEXT NOT NULL,
  "handover_from" TEXT,
  "record_count" INTEGER NOT NULL DEFAULT 0,
  "first_at" TEXT,
  "last_at" TEXT,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  CONSTRAINT "archives_pkey" PRIMARY KEY (id),
  CONSTRAINT "archives_project_id_fkey" FOREIGN KEY (project_id) REFERENCES projects(id)
);

CREATE TABLE "artifact_memberships" (
  "id" TEXT NOT NULL,
  "artifact_id" TEXT NOT NULL,
  "session_id" TEXT,
  "agent_id" TEXT,
  "project_id" TEXT,
  "turn" INTEGER,
  CONSTRAINT "artifact_memberships_pkey" PRIMARY KEY (id),
  CONSTRAINT "artifact_memberships_artifact_id_fkey" FOREIGN KEY (artifact_id) REFERENCES nodes(id) ON DELETE CASCADE
);

CREATE TABLE "attention_acks" (
  "id" TEXT NOT NULL,
  "kind" TEXT NOT NULL,
  "key" TEXT NOT NULL,
  "marker" TEXT NOT NULL,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  CONSTRAINT "attention_acks_pkey" PRIMARY KEY (id),
  CONSTRAINT "attention_acks_kind" CHECK ((kind IN ('bw', 'slack')))
);

CREATE TABLE "backfill_chunks" (
  "id" TEXT NOT NULL,
  "run_id" TEXT NOT NULL,
  "project_id" TEXT NOT NULL,
  "source" TEXT NOT NULL,
  "n" INTEGER NOT NULL,
  "target" TEXT,
  "archive_id" TEXT,
  "first_uuid" TEXT,
  "last_uuid" TEXT,
  "items" JSON_TEXT_LIST NOT NULL DEFAULT '[]',
  "record_count" INTEGER NOT NULL DEFAULT 0,
  "token_count" INTEGER NOT NULL DEFAULT 0,
  "status" TEXT NOT NULL DEFAULT 'pending',
  "attempts" INTEGER NOT NULL DEFAULT 0,
  "session_id" TEXT,
  "reason" TEXT,
  "retry_at" TEXT,
  "refused" INTEGER NOT NULL DEFAULT 0,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  CONSTRAINT "backfill_chunks_pkey" PRIMARY KEY (id),
  CONSTRAINT "backfill_chunks_source" CHECK ((source IN ('archive', 'slack', 'jira', 'bw', 'artifacts'))),
  CONSTRAINT "backfill_chunks_status" CHECK ((status IN ('pending', 'running', 'waiting', 'done', 'failed'))),
  CONSTRAINT "backfill_chunks_archive_id_fkey" FOREIGN KEY (archive_id) REFERENCES archives(id),
  CONSTRAINT "backfill_chunks_project_id_fkey" FOREIGN KEY (project_id) REFERENCES projects(id),
  CONSTRAINT "backfill_chunks_run_id_fkey" FOREIGN KEY (run_id) REFERENCES backfill_runs(id)
);

CREATE TABLE "backfill_runs" (
  "id" TEXT NOT NULL,
  "project_id" TEXT NOT NULL,
  "source_list_id" TEXT,
  "status" TEXT NOT NULL DEFAULT 'running',
  "started_at" TEXT NOT NULL,
  "wait_until" TEXT,
  "merged_at" TEXT,
  "consolidated_at" TEXT,
  "finished_at" TEXT,
  "digest_item_id" TEXT,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  "reason" TEXT,
  CONSTRAINT "backfill_runs_pkey" PRIMARY KEY (id),
  CONSTRAINT "backfill_runs_status" CHECK ((status IN ('starting', 'start_failed', 'running', 'waiting', 'merging', 'done'))),
  CONSTRAINT "backfill_runs_project_id_fkey" FOREIGN KEY (project_id) REFERENCES projects(id),
  CONSTRAINT "backfill_runs_source_list_id_fkey" FOREIGN KEY (source_list_id) REFERENCES source_lists(id)
);

CREATE TABLE "board_identities" (
  "id" TEXT NOT NULL,
  "instance_id" TEXT NOT NULL,
  "common_dir" TEXT NOT NULL,
  "fingerprint" TEXT NOT NULL,
  CONSTRAINT "board_identities_pkey" PRIMARY KEY (id),
  CONSTRAINT "board_identities_instance_id_fkey" FOREIGN KEY (instance_id) REFERENCES instances(id)
);

CREATE TABLE "bw_boards" (
  "id" TEXT NOT NULL,
  "path" TEXT NOT NULL,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  "domain" TEXT,
  "watch_on_home" BOOL NOT NULL DEFAULT 1,
  "domain_id" TEXT GENERATED ALWAYS AS ((CASE domain WHEN 'personal' THEN 'ca333599-15bd-0405-ee87-bf9c75046a11' WHEN 'work' THEN '2cc43414-8be6-700b-8d7f-d6688887c3dd' END)) STORED,
  CONSTRAINT "bw_boards_pkey" PRIMARY KEY (id),
  CONSTRAINT "bw_boards_domain" CHECK ((domain IN ('work', 'personal'))),
  CONSTRAINT "bw_boards_domain_id_fkey" FOREIGN KEY (domain_id) REFERENCES domains(id)
);

CREATE TABLE "bw_bridge_intents" (
  "id" TEXT NOT NULL,
  "link_id" TEXT NOT NULL,
  "title" TEXT NOT NULL,
  CONSTRAINT "bw_bridge_intents_pkey" PRIMARY KEY (id),
  CONSTRAINT "bw_bridge_intents_link_id_fkey" FOREIGN KEY (link_id) REFERENCES bw_bridge_links(id)
);

CREATE TABLE "bw_bridge_links" (
  "id" TEXT NOT NULL,
  "board_uuid" TEXT NOT NULL,
  "domain" TEXT NOT NULL,
  "tracker" TEXT NOT NULL,
  "external_id" TEXT NOT NULL,
  "mapping_id" TEXT,
  "baseline" TEXT NOT NULL,
  "approved" BOOL NOT NULL DEFAULT 0,
  "unlinked" BOOL NOT NULL DEFAULT 0,
  CONSTRAINT "bw_bridge_links_pkey" PRIMARY KEY (id),
  CONSTRAINT "bw_bridge_links_board_uuid_fkey" FOREIGN KEY (board_uuid) REFERENCES board_identities(id),
  CONSTRAINT "bw_bridge_links_mapping_id_fkey" FOREIGN KEY (mapping_id) REFERENCES bw_bridge_mappings(id)
);

CREATE TABLE "bw_bridge_mappings" (
  "id" TEXT NOT NULL,
  "ticket_key_id" TEXT NOT NULL,
  "tracker" TEXT NOT NULL,
  "external_id" TEXT NOT NULL,
  CONSTRAINT "bw_bridge_mappings_pkey" PRIMARY KEY (id),
  CONSTRAINT "bw_bridge_mappings_ticket_key_id_fkey" FOREIGN KEY (ticket_key_id) REFERENCES bw_ticket_keys(id)
);

CREATE TABLE "bw_ticket_keys" (
  "id" TEXT NOT NULL,
  "instance_id" TEXT NOT NULL,
  "board_uuid" TEXT NOT NULL,
  "ticket_id" TEXT NOT NULL,
  "worker_ref" TEXT NOT NULL,
  CONSTRAINT "bw_ticket_keys_pkey" PRIMARY KEY (id),
  CONSTRAINT "bw_ticket_keys_board_uuid_fkey" FOREIGN KEY (board_uuid, instance_id) REFERENCES board_identities(id, instance_id)
);

CREATE TABLE "change_rows" (
  "id" TEXT NOT NULL DEFAULT (lower(hex(randomblob(4)) || '-' || hex(randomblob(2)) || '-4' ||
  substr(hex(randomblob(2)), 2) || '-' || substr('89ab', 1 + (random() & 3), 1) ||
  substr(hex(randomblob(2)), 2) || '-' || hex(randomblob(6)))),
  "change_id" TEXT NOT NULL,
  "table_name" TEXT NOT NULL,
  "row_id" TEXT NOT NULL,
  "op" TEXT NOT NULL,
  "old" JSON_TEXT,
  "project_id" TEXT,
  "at" TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%f000Z', 'now')),
  CONSTRAINT "change_rows_pkey" PRIMARY KEY (id),
  CONSTRAINT "change_rows_op" CHECK ((op IN ('INSERT', 'UPDATE'))),
  CONSTRAINT "change_rows_change_id_fkey" FOREIGN KEY (change_id) REFERENCES changes(id)
);

CREATE TABLE "changes" (
  "id" TEXT NOT NULL,
  "actor_kind" TEXT NOT NULL,
  "actor_id" TEXT NOT NULL,
  "session_id" TEXT,
  "turn_seq" INTEGER,
  "reason" TEXT,
  "evidence_source_id" TEXT,
  "undoes_change_id" TEXT,
  "restores_ref" TEXT,
  "redacted_fields" JSON_TEXT NOT NULL DEFAULT '[]',
  "unscreened_fields" JSON_TEXT NOT NULL DEFAULT '[]',
  "at" TEXT NOT NULL,
  CONSTRAINT "changes_pkey" PRIMARY KEY (id),
  CONSTRAINT "changes_actor_kind" CHECK ((actor_kind IN ('owner', '{old:owner}', 'agent', 'system', 'backfill', 'remote_agent'))),
  CONSTRAINT "changes_agent_session" CHECK (((actor_kind <> 'agent') OR ((session_id IS NOT NULL) AND (turn_seq IS NOT NULL)))),
  CONSTRAINT "changes_undoes_change_id_fkey" FOREIGN KEY (undoes_change_id) REFERENCES changes(id)
);

CREATE TABLE "conflicts" (
  "id" TEXT NOT NULL,
  "fact_a_id" TEXT NOT NULL,
  "fact_b_id" TEXT NOT NULL,
  "project_id" TEXT,
  "status" TEXT NOT NULL,
  "resolution" TEXT,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  CONSTRAINT "conflicts_pkey" PRIMARY KEY (id),
  CONSTRAINT "conflicts_resolution" CHECK ((resolution IN ('kept_a', 'kept_b', 'kept_both', 'combined'))),
  CONSTRAINT "conflicts_status" CHECK ((status IN ('open', 'resolved'))),
  CONSTRAINT "conflicts_fact_a_id_fkey" FOREIGN KEY (fact_a_id) REFERENCES facts(id),
  CONSTRAINT "conflicts_fact_b_id_fkey" FOREIGN KEY (fact_b_id) REFERENCES facts(id),
  CONSTRAINT "conflicts_project_id_fkey" FOREIGN KEY (project_id) REFERENCES projects(id)
);

CREATE TABLE "delivery_intents" (
  "id" TEXT NOT NULL,
  "hold_id" TEXT NOT NULL,
  "receipt" TEXT,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  CONSTRAINT "delivery_intents_pkey" PRIMARY KEY (id),
  CONSTRAINT "delivery_intents_hold_id_fkey" FOREIGN KEY (hold_id) REFERENCES holds(id)
);

CREATE TABLE "domains" (
  "id" TEXT NOT NULL,
  "slug" TEXT NOT NULL,
  "name" TEXT NOT NULL,
  CONSTRAINT "domains_pkey" PRIMARY KEY (id),
  CONSTRAINT "rollback_domains" CHECK (((slug IN ('work', 'personal')) AND (id = (CASE slug WHEN 'personal' THEN 'ca333599-15bd-0405-ee87-bf9c75046a11' WHEN 'work' THEN '2cc43414-8be6-700b-8d7f-d6688887c3dd' END))))
);

CREATE TABLE "eval_answers" (
  "id" TEXT NOT NULL,
  "run_id" TEXT NOT NULL,
  "project_id" TEXT NOT NULL,
  "question_id" TEXT NOT NULL,
  "position" INTEGER NOT NULL,
  "session_id" TEXT NOT NULL,
  "turn" INTEGER NOT NULL,
  "cited_refs" JSON_TEXT NOT NULL DEFAULT '[]',
  "cited_source_ids" JSON_TEXT NOT NULL DEFAULT '[]',
  "unserved_refs" JSON_TEXT NOT NULL DEFAULT '[]',
  "unknown_refs" JSON_TEXT NOT NULL DEFAULT '[]',
  "grader_grade" TEXT,
  "missing_source_ids" JSON_TEXT NOT NULL DEFAULT '[]',
  "grader_reason" TEXT,
  "grade" TEXT,
  "graded_by" TEXT,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  CONSTRAINT "eval_answers_pkey" PRIMARY KEY (id),
  CONSTRAINT "eval_answers_grade" CHECK (((grade IS NULL) OR (grade IN ('right', 'wrong', 'pass', 'fail')))),
  CONSTRAINT "eval_answers_graded_by" CHECK ((((grade IS NULL) = (graded_by IS NULL)) AND ((graded_by IS NULL) OR (graded_by IN ('owner', '{old:owner}', 'grader'))))),
  CONSTRAINT "eval_answers_grader_grade" CHECK (((grader_grade IS NULL) OR (grader_grade IN ('pass', 'fail')))),
  CONSTRAINT "eval_answers_project_id_fkey" FOREIGN KEY (project_id) REFERENCES projects(id),
  CONSTRAINT "eval_answers_run_id_fkey" FOREIGN KEY (run_id) REFERENCES eval_runs(id)
);

CREATE TABLE "eval_questions" (
  "id" TEXT NOT NULL,
  "project_id" TEXT NOT NULL,
  "n" INTEGER,
  "text" TEXT NOT NULL,
  "missed" BOOL NOT NULL DEFAULT 0,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  "accepted_source_ids" JSON_TEXT NOT NULL DEFAULT '[]',
  "accepted_answer_id" TEXT,
  CONSTRAINT "eval_questions_pkey" PRIMARY KEY (id),
  CONSTRAINT "eval_questions_n" CHECK ((missed OR ((n >= 1) AND (n <= 10)))),
  CONSTRAINT "eval_questions_project_id_fkey" FOREIGN KEY (project_id) REFERENCES projects(id)
);

CREATE TABLE "eval_rehearsal_questions" (
  "id" TEXT NOT NULL,
  "project_id" TEXT NOT NULL,
  "n" INTEGER NOT NULL,
  "text" TEXT NOT NULL,
  "board" TEXT NOT NULL,
  "ticket" TEXT NOT NULL,
  "accepted_source_ids" JSON_TEXT NOT NULL DEFAULT '[]',
  "accepted_answer_id" TEXT,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  CONSTRAINT "eval_rehearsal_questions_pkey" PRIMARY KEY (id),
  CONSTRAINT "eval_rehearsal_questions_n" CHECK (((n >= 1) AND (n <= 3))),
  CONSTRAINT "eval_rehearsal_questions_project_id_fkey" FOREIGN KEY (project_id) REFERENCES projects(id)
);

CREATE TABLE "eval_runs" (
  "id" TEXT NOT NULL,
  "project_id" TEXT NOT NULL,
  "set" TEXT NOT NULL DEFAULT 'acceptance',
  "harness" TEXT NOT NULL,
  "model" TEXT,
  "profile" TEXT NOT NULL,
  "session_id" TEXT,
  "question_ids" JSON_TEXT NOT NULL DEFAULT '[]',
  "status" TEXT NOT NULL DEFAULT 'running',
  "asking" INTEGER,
  "failure_reason" TEXT,
  "reset_at" TEXT,
  "stopped_at" INTEGER,
  "started_at" TEXT NOT NULL,
  "finished_at" TEXT,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  CONSTRAINT "eval_runs_pkey" PRIMARY KEY (id),
  CONSTRAINT "eval_runs_harness" CHECK ((harness IN ('claude', 'codex', 'antigravity', 'grok'))),
  CONSTRAINT "eval_runs_set" CHECK (("set" IN ('acceptance', 'rehearsal'))),
  CONSTRAINT "eval_runs_status" CHECK ((status IN ('running', 'done', 'failed'))),
  CONSTRAINT "eval_runs_project_id_fkey" FOREIGN KEY (project_id) REFERENCES projects(id)
);

CREATE TABLE "eval_slides" (
  "id" TEXT NOT NULL,
  "project_id" TEXT NOT NULL,
  "harness" TEXT NOT NULL,
  "recorded_at" TEXT NOT NULL,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  CONSTRAINT "eval_slides_pkey" PRIMARY KEY (id),
  CONSTRAINT "eval_slides_grok_only" CHECK ((harness = 'grok')),
  CONSTRAINT "eval_slides_project_id_fkey" FOREIGN KEY (project_id) REFERENCES projects(id)
);

CREATE TABLE "fact_candidates" (
  "id" TEXT NOT NULL,
  "run_id" TEXT NOT NULL,
  "project_id" TEXT NOT NULL,
  "chunk_id" TEXT NOT NULL,
  "attempt" INTEGER NOT NULL,
  "source_kind" TEXT NOT NULL,
  "locator" JSON_TEXT NOT NULL,
  "observed_at" TEXT,
  "subject" TEXT NOT NULL,
  "subject_kind" TEXT NOT NULL,
  "predicate" TEXT NOT NULL,
  "value" TEXT NOT NULL,
  "object_kind" TEXT,
  "valid_from" TEXT,
  "equivalents" JSON_TEXT NOT NULL DEFAULT '[]',
  "excerpt" TEXT,
  "archive" BOOL NOT NULL DEFAULT 0,
  "redacted" BOOL NOT NULL DEFAULT 0,
  "status" TEXT NOT NULL DEFAULT 'pending',
  "fact_id" TEXT,
  "note" TEXT,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  "author_account_id" TEXT,
  "sent_by_agent" BOOL NOT NULL DEFAULT 0,
  CONSTRAINT "fact_candidates_pkey" PRIMARY KEY (id),
  CONSTRAINT "fact_candidates_excerpt" CHECK (((excerpt IS NULL) OR (length(excerpt) <= 280))),
  CONSTRAINT "fact_candidates_status" CHECK ((status IN ('pending', 'merged', 'skipped'))),
  CONSTRAINT "fact_candidates_author_account_id_fkey" FOREIGN KEY (author_account_id) REFERENCES accounts(id),
  CONSTRAINT "fact_candidates_chunk_id_fkey" FOREIGN KEY (chunk_id) REFERENCES backfill_chunks(id),
  CONSTRAINT "fact_candidates_fact_id_fkey" FOREIGN KEY (fact_id) REFERENCES facts(id),
  CONSTRAINT "fact_candidates_project_id_fkey" FOREIGN KEY (project_id) REFERENCES projects(id),
  CONSTRAINT "fact_candidates_run_id_fkey" FOREIGN KEY (run_id) REFERENCES backfill_runs(id)
);

CREATE TABLE "fact_derivations" (
  "id" TEXT NOT NULL,
  "derived_fact_id" TEXT NOT NULL,
  "premise_fact_id" TEXT NOT NULL,
  "settled_at" TEXT,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  "retired_at" TEXT,
  CONSTRAINT "fact_derivations_pkey" PRIMARY KEY (id),
  CONSTRAINT "fact_derivations_not_self" CHECK ((derived_fact_id <> premise_fact_id)),
  CONSTRAINT "fact_derivations_derived_fact_id_fkey" FOREIGN KEY (derived_fact_id) REFERENCES facts(id),
  CONSTRAINT "fact_derivations_premise_fact_id_fkey" FOREIGN KEY (premise_fact_id) REFERENCES facts(id)
);

CREATE TABLE "fact_sources" (
  "id" TEXT NOT NULL,
  "fact_id" TEXT NOT NULL,
  "source_id" TEXT NOT NULL,
  "excerpt" TEXT,
  "project_id" TEXT,
  "inserted_at" TEXT NOT NULL,
  "proposal_id" TEXT,
  CONSTRAINT "fact_sources_pkey" PRIMARY KEY (id),
  CONSTRAINT "fact_sources_excerpt_280" CHECK ((length(excerpt) <= 280)),
  CONSTRAINT "fact_sources_fact_id_fkey" FOREIGN KEY (fact_id) REFERENCES facts(id),
  CONSTRAINT "fact_sources_project_id_fkey" FOREIGN KEY (project_id) REFERENCES projects(id),
  CONSTRAINT "fact_sources_proposal_id_fkey" FOREIGN KEY (proposal_id) REFERENCES scribe_proposals(id),
  CONSTRAINT "fact_sources_source_id_fkey" FOREIGN KEY (source_id) REFERENCES sources(id)
);

CREATE TABLE "facts" (
  "id" TEXT NOT NULL,
  "ref" TEXT NOT NULL,
  "subject_id" TEXT NOT NULL,
  "predicate" TEXT NOT NULL,
  "object_node_id" TEXT,
  "value" JSON_TEXT,
  "value_text" TEXT,
  "object_key" TEXT NOT NULL,
  "project_id" TEXT,
  "valid_from" TEXT,
  "valid_to" TEXT,
  "retired_at" TEXT,
  "status" TEXT NOT NULL,
  "review" TEXT NOT NULL,
  "replaced_by_id" TEXT,
  "agent_changed" BOOL NOT NULL DEFAULT 0,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  "end_reason" TEXT,
  "corrected_from_id" TEXT,
  "qualifiers" JSON_TEXT NOT NULL DEFAULT '{}',
  CONSTRAINT "facts_pkey" PRIMARY KEY (id),
  CONSTRAINT "facts_end_reason" CHECK ((end_reason IN ('superseded', 'conflict_lost', 'overridden', 'combined', 'retracted', 'merged'))),
  CONSTRAINT "facts_object" CHECK (((object_node_id IS NULL) <> (value IS NULL))),
  CONSTRAINT "facts_qualifiers_object" CHECK ((json_type(qualifiers) = 'object')),
  CONSTRAINT "facts_review" CHECK ((review IN ('unreviewed', 'confirmed', 'corrected', 'overridden'))),
  CONSTRAINT "facts_status" CHECK ((status IN ('current', 'replaced', 'conflict'))),
  CONSTRAINT "facts_valid_range" CHECK (((valid_to IS NULL) OR (valid_from IS NULL) OR (valid_to >= valid_from))),
  CONSTRAINT "facts_corrected_from_id_fkey" FOREIGN KEY (corrected_from_id) REFERENCES facts(id),
  CONSTRAINT "facts_object_node_id_fkey" FOREIGN KEY (object_node_id) REFERENCES nodes(id),
  CONSTRAINT "facts_predicate_fkey" FOREIGN KEY (predicate) REFERENCES link_kinds(key),
  CONSTRAINT "facts_project_id_fkey" FOREIGN KEY (project_id) REFERENCES projects(id),
  CONSTRAINT "facts_replaced_by_id_fkey" FOREIGN KEY (replaced_by_id) REFERENCES facts(id),
  CONSTRAINT "facts_subject_id_fkey" FOREIGN KEY (subject_id) REFERENCES nodes(id)
);

CREATE TABLE "flow_runs" (
  "id" TEXT NOT NULL,
  "project_id" TEXT,
  "parent_thread_id" TEXT,
  "parent_session_id" TEXT,
  "domain" TEXT CONSTRAINT "flow_runs_domain_limit" CHECK (length("domain") <= 255),
  "title" TEXT NOT NULL CONSTRAINT "flow_runs_title_limit" CHECK (length("title") <= 255),
  "mode" TEXT NOT NULL CONSTRAINT "flow_runs_mode_limit" CHECK (length("mode") <= 255),
  "status" TEXT NOT NULL DEFAULT 'queued' CONSTRAINT "flow_runs_status_limit" CHECK (length("status") <= 255),
  "definition" JSON_TEXT NOT NULL DEFAULT '{}',
  "context" JSON_TEXT NOT NULL DEFAULT '{}',
  "current_stage" INTEGER NOT NULL DEFAULT 0,
  "error" TEXT,
  "started_at" TEXT,
  "finished_at" TEXT,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  CONSTRAINT "flow_runs_pkey" PRIMARY KEY (id),
  CONSTRAINT "flow_runs_current_stage" CHECK ((current_stage >= 0)),
  CONSTRAINT "flow_runs_domain" CHECK (((domain IS NULL) OR ((domain) IN ('work', 'personal')))),
  CONSTRAINT "flow_runs_mode" CHECK (((mode) IN ('sequential', 'parallel', 'fan_out_join'))),
  CONSTRAINT "flow_runs_status" CHECK (((status) IN ('queued', 'running', 'completed', 'failed', 'cancelled'))),
  CONSTRAINT "flow_runs_parent_session_id_fkey" FOREIGN KEY (parent_session_id) REFERENCES sessions(id) ON DELETE SET NULL,
  CONSTRAINT "flow_runs_parent_thread_id_fkey" FOREIGN KEY (parent_thread_id) REFERENCES threads(id) ON DELETE SET NULL,
  CONSTRAINT "flow_runs_project_id_fkey" FOREIGN KEY (project_id) REFERENCES projects(id) ON DELETE SET NULL
);

CREATE TABLE "flow_steps" (
  "id" TEXT NOT NULL,
  "flow_run_id" TEXT NOT NULL,
  "stage_index" INTEGER NOT NULL,
  "name" TEXT NOT NULL CONSTRAINT "flow_steps_name_limit" CHECK (length("name") <= 255),
  "role" TEXT CONSTRAINT "flow_steps_role_limit" CHECK (length("role") <= 255),
  "prompt" TEXT NOT NULL,
  "harness" TEXT CONSTRAINT "flow_steps_harness_limit" CHECK (length("harness") <= 255),
  "status" TEXT NOT NULL DEFAULT 'pending' CONSTRAINT "flow_steps_status_limit" CHECK (length("status") <= 255),
  "session_id" TEXT,
  "thread_id" TEXT,
  "output" TEXT,
  "error" TEXT,
  "attempt" INTEGER NOT NULL DEFAULT 0,
  "max_attempts" INTEGER NOT NULL DEFAULT 2,
  "started_at" TEXT,
  "finished_at" TEXT,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  CONSTRAINT "flow_steps_pkey" PRIMARY KEY (id),
  CONSTRAINT "flow_steps_attempt" CHECK ((attempt >= 0)),
  CONSTRAINT "flow_steps_max_attempts" CHECK ((max_attempts >= 1)),
  CONSTRAINT "flow_steps_stage_index" CHECK ((stage_index >= 0)),
  CONSTRAINT "flow_steps_status" CHECK (((status) IN ('pending', 'running', 'completed', 'failed', 'cancelled'))),
  CONSTRAINT "flow_steps_flow_run_id_fkey" FOREIGN KEY (flow_run_id) REFERENCES flow_runs(id) ON DELETE CASCADE
);

CREATE TABLE "holds" (
  "id" TEXT NOT NULL,
  "n" INTEGER NOT NULL,
  "ref" TEXT NOT NULL,
  "kind" TEXT NOT NULL,
  "agent_id" TEXT,
  "session_id" TEXT,
  "project_id" TEXT,
  "target" TEXT,
  "tool" TEXT,
  "payload" JSON_TEXT NOT NULL DEFAULT '{}',
  "digest" TEXT,
  "cites" JSON_TEXT NOT NULL DEFAULT '[]',
  "mcpd_card_id" TEXT,
  "card_state" TEXT NOT NULL DEFAULT 'none',
  "status" TEXT NOT NULL DEFAULT 'pending',
  "decided_via" TEXT,
  "result" TEXT,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  "class" TEXT,
  "used_at" TEXT,
  "backend" TEXT NOT NULL DEFAULT 'mcpd',
  CONSTRAINT "holds_pkey" PRIMARY KEY (id),
  CONSTRAINT "holds_card_state" CHECK ((card_state IN ('none', 'queued', 'live', 'expired', 'withdrawn', 'gone'))),
  CONSTRAINT "holds_class" CHECK ((class IN ('delete', 'external_message', 'remote_delete', 'sql_delete', 'spending', 'unreadable', 'outside_agent'))),
  CONSTRAINT "holds_decided_via" CHECK ((decided_via IN ('ontic', 'mcpd_inbox', 'slack'))),
  CONSTRAINT "holds_kind" CHECK ((kind IN ('draft', 'tool', 'ask', 'field_change', 'cross_domain', 'question', 'decision_ask', 'routine_proposal'))),
  CONSTRAINT "holds_status" CHECK ((status IN ('pending', 'approved', 'denied', 'sent', 'failed', 'withdrawn'))),
  CONSTRAINT "holds_agent_id_fkey" FOREIGN KEY (agent_id) REFERENCES agents(id),
  CONSTRAINT "holds_project_id_fkey" FOREIGN KEY (project_id) REFERENCES projects(id),
  CONSTRAINT "holds_session_id_fkey" FOREIGN KEY (session_id) REFERENCES sessions(id)
);

CREATE TABLE "house_model" (
  "id" BOOL NOT NULL DEFAULT 1,
  "harness" TEXT NOT NULL,
  "model" TEXT NOT NULL,
  "profile" TEXT NOT NULL,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  CONSTRAINT "house_model_pkey" PRIMARY KEY (id),
  CONSTRAINT "house_model_harness" CHECK ((harness IN ('claude', 'codex'))),
  CONSTRAINT "house_model_singleton" CHECK (id)
);

CREATE TABLE "house_runs" (
  "id" TEXT NOT NULL,
  "task" TEXT NOT NULL,
  "subject_id" TEXT,
  "harness" TEXT NOT NULL,
  "model" TEXT NOT NULL,
  "profile" TEXT NOT NULL,
  "error" TEXT,
  "inserted_at" TEXT NOT NULL,
  CONSTRAINT "house_runs_pkey" PRIMARY KEY (id)
);

CREATE TABLE "image_gen" (
  "id" BOOL NOT NULL DEFAULT 1,
  "mode" TEXT NOT NULL,
  "harness" TEXT,
  "profile" TEXT,
  "model" TEXT,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  CONSTRAINT "image_gen_pkey" PRIMARY KEY (id),
  CONSTRAINT "image_gen_custom_names_profile" CHECK (((mode <> 'custom') OR ((harness IS NOT NULL) AND (profile IS NOT NULL)))),
  CONSTRAINT "image_gen_harness" CHECK (((harness IS NULL) OR (harness IN ('codex', 'grok', 'antigravity')))),
  CONSTRAINT "image_gen_mode" CHECK ((mode IN ('auto', 'custom', 'off'))),
  CONSTRAINT "image_gen_singleton" CHECK (id)
);

CREATE TABLE "instances" (
  "id" TEXT NOT NULL,
  "name" TEXT NOT NULL,
  "host" TEXT,
  "self" BOOL NOT NULL DEFAULT 0,
  "domains" JSON_TEXT NOT NULL DEFAULT '[]',
  "last_seen_at" TEXT,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  CONSTRAINT "instances_pkey" PRIMARY KEY (id)
);

CREATE TABLE "kinds" (
  "id" TEXT NOT NULL,
  "key" TEXT NOT NULL,
  "label" TEXT NOT NULL,
  "family" TEXT NOT NULL,
  "glyph" TEXT,
  "status" TEXT NOT NULL,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  CONSTRAINT "kinds_pkey" PRIMARY KEY (id),
  CONSTRAINT "kinds_family" CHECK ((family IN ('people', 'decisions', 'work', 'artifacts', 'sources', 'agents'))),
  CONSTRAINT "kinds_status" CHECK ((status IN ('approved', 'proposed')))
);

CREATE TABLE "link_kinds" (
  "id" TEXT NOT NULL,
  "key" TEXT NOT NULL,
  "label" TEXT NOT NULL,
  "from_kinds" JSON_TEXT NOT NULL DEFAULT '[]',
  "to_kinds" JSON_TEXT NOT NULL DEFAULT '[]',
  "object" TEXT NOT NULL DEFAULT 'node',
  "cardinality" TEXT NOT NULL,
  "status" TEXT NOT NULL,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  "value_type" TEXT NOT NULL DEFAULT 'text',
  "allowed_values" JSON_TEXT NOT NULL DEFAULT '[]',
  "acyclic" BOOL NOT NULL DEFAULT 0,
  "irreflexive" BOOL NOT NULL DEFAULT 0,
  CONSTRAINT "link_kinds_pkey" PRIMARY KEY (id),
  CONSTRAINT "link_kinds_cardinality" CHECK ((cardinality IN ('one', 'many'))),
  CONSTRAINT "link_kinds_object" CHECK ((object IN ('node', 'value'))),
  CONSTRAINT "link_kinds_status" CHECK ((status IN ('approved', 'proposed'))),
  CONSTRAINT "link_kinds_value_type" CHECK ((value_type IN ('text', 'date', 'datetime', 'number', 'boolean', 'enum')))
);

CREATE TABLE "look_preset_revisions" (
  "id" TEXT NOT NULL,
  "n" INTEGER NOT NULL,
  "revision" INTEGER NOT NULL,
  "change_id" TEXT NOT NULL,
  "who" TEXT NOT NULL,
  "what" TEXT NOT NULL,
  "ask" TEXT,
  "via" TEXT NOT NULL,
  "diff" JSON_TEXT_LIST NOT NULL,
  "undoes" INTEGER,
  "restores" INTEGER,
  "inserted_at" TEXT NOT NULL,
  CONSTRAINT "look_preset_revisions_pkey" PRIMARY KEY (id),
  CONSTRAINT "look_preset_revisions_change_id_fkey" FOREIGN KEY (change_id) REFERENCES changes(id),
  CONSTRAINT "look_preset_revisions_n_fkey" FOREIGN KEY (n) REFERENCES look_versions(n)
);

CREATE TABLE "look_tokens" (
  "name" TEXT NOT NULL,
  "group" TEXT NOT NULL,
  "sub" TEXT,
  "type" TEXT NOT NULL,
  "use" TEXT,
  "light" TEXT,
  "dark" TEXT,
  "value" TEXT,
  "min" TEXT,
  "max" TEXT,
  CONSTRAINT "look_tokens_pkey" PRIMARY KEY (name),
  CONSTRAINT "look_tokens_type" CHECK ((type IN ('color', 'dimension', 'number', 'duration', 'cubic_bezier', 'font_family', 'shadow'))),
  CONSTRAINT "look_tokens_values" CHECK ((((value IS NOT NULL) AND (light IS NULL) AND (dark IS NULL)) OR ((value IS NULL) AND (light IS NOT NULL) AND (dark IS NOT NULL))))
);

CREATE TABLE "look_versions" (
  "id" TEXT NOT NULL,
  "n" INTEGER NOT NULL,
  "change_id" TEXT NOT NULL,
  "who" TEXT NOT NULL,
  "what" TEXT NOT NULL,
  "ask" TEXT,
  "via" TEXT NOT NULL,
  "diff" JSON_TEXT_LIST NOT NULL,
  "undoes" INTEGER,
  "restores" INTEGER,
  "inserted_at" TEXT NOT NULL,
  "revision" INTEGER NOT NULL DEFAULT 0,
  CONSTRAINT "look_versions_pkey" PRIMARY KEY (id),
  CONSTRAINT "look_versions_change_id_fkey" FOREIGN KEY (change_id) REFERENCES changes(id)
);

CREATE TABLE "mcp_tokens" (
  "id" TEXT NOT NULL,
  "session_id" TEXT NOT NULL,
  "token_hash" BLOB NOT NULL,
  "expires_at" TEXT,
  "revoked_at" TEXT,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  CONSTRAINT "mcp_tokens_pkey" PRIMARY KEY (id),
  CONSTRAINT "mcp_tokens_sha256" CHECK ((length(token_hash) = 32)),
  CONSTRAINT "mcp_tokens_session_id_fkey" FOREIGN KEY (session_id) REFERENCES sessions(id)
);

CREATE TABLE "node_merge_rejections" (
  "id" TEXT NOT NULL,
  "node_a_id" TEXT NOT NULL,
  "node_b_id" TEXT NOT NULL,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  CONSTRAINT "node_merge_rejections_pkey" PRIMARY KEY (id),
  CONSTRAINT "node_merge_rejections_ordered" CHECK ((node_a_id < node_b_id)),
  CONSTRAINT "node_merge_rejections_node_a_id_fkey" FOREIGN KEY (node_a_id) REFERENCES nodes(id),
  CONSTRAINT "node_merge_rejections_node_b_id_fkey" FOREIGN KEY (node_b_id) REFERENCES nodes(id)
);

CREATE TABLE "nodes" (
  "id" TEXT NOT NULL,
  "kind_key" TEXT NOT NULL,
  "name" TEXT NOT NULL,
  "name_key" TEXT NOT NULL,
  "aliases" JSON_TEXT NOT NULL DEFAULT '[]',
  "domain" TEXT NOT NULL,
  "project_id" TEXT,
  "home_instance_id" TEXT NOT NULL,
  "props" JSON_TEXT NOT NULL DEFAULT '{}',
  "retired_at" TEXT,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  "merged_into_id" TEXT,
  "alias_keys" JSON_TEXT NOT NULL DEFAULT '[]',
  "domain_id" TEXT GENERATED ALWAYS AS ((CASE domain WHEN 'personal' THEN 'ca333599-15bd-0405-ee87-bf9c75046a11' WHEN 'work' THEN '2cc43414-8be6-700b-8d7f-d6688887c3dd' END)) STORED,
  CONSTRAINT "nodes_pkey" PRIMARY KEY (id),
  CONSTRAINT "nodes_domain" CHECK ((domain IN ('work', 'personal'))),
  CONSTRAINT "nodes_domain_id_fkey" FOREIGN KEY (domain_id) REFERENCES domains(id),
  CONSTRAINT "nodes_home_instance_id_fkey" FOREIGN KEY (home_instance_id) REFERENCES instances(id),
  CONSTRAINT "nodes_kind_key_fkey" FOREIGN KEY (kind_key) REFERENCES kinds(key),
  CONSTRAINT "nodes_merged_into_id_fkey" FOREIGN KEY (merged_into_id) REFERENCES nodes(id),
  CONSTRAINT "nodes_project_id_fkey" FOREIGN KEY (project_id) REFERENCES projects(id)
);

CREATE TABLE "peer_outbox" (
  "id" TEXT NOT NULL,
  "status" TEXT NOT NULL DEFAULT 'queued',
  "message_id" TEXT NOT NULL,
  "sender_session_id" TEXT NOT NULL,
  "sender_agent_id" TEXT,
  "sender_name" TEXT NOT NULL,
  "sender_domain" TEXT NOT NULL,
  "target_instance" TEXT NOT NULL,
  "target_ref" TEXT NOT NULL,
  "target_session_id" TEXT,
  "target_name" TEXT,
  "via" TEXT NOT NULL,
  "body" TEXT,
  "attempts" INTEGER NOT NULL DEFAULT 0,
  "next_attempt_at" TEXT,
  "expires_at" TEXT NOT NULL,
  "delivered_at" TEXT,
  "last_error" TEXT,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  "domain_id" TEXT GENERATED ALWAYS AS ((CASE sender_domain WHEN 'personal' THEN 'ca333599-15bd-0405-ee87-bf9c75046a11' WHEN 'work' THEN '2cc43414-8be6-700b-8d7f-d6688887c3dd' END)) STORED,
  CONSTRAINT "peer_outbox_pkey" PRIMARY KEY (id),
  CONSTRAINT "peer_outbox_sender_domain" CHECK ((sender_domain IN ('work', 'personal'))),
  CONSTRAINT "peer_outbox_status" CHECK ((status IN ('queued', 'delivered', 'expired', 'failed'))),
  CONSTRAINT "peer_outbox_domain_id_fkey" FOREIGN KEY (domain_id) REFERENCES domains(id)
);

CREATE TABLE "pending_items" (
  "id" TEXT NOT NULL,
  "kind" TEXT NOT NULL,
  "status" TEXT NOT NULL DEFAULT 'open',
  "summary" TEXT NOT NULL,
  "refs" JSON_TEXT NOT NULL DEFAULT '{}',
  "offers" JSON_TEXT NOT NULL DEFAULT '[]',
  "agent_id" TEXT,
  "project_id" TEXT,
  "receipt" TEXT,
  "settled_change_id" TEXT,
  "settled_at" TEXT,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  CONSTRAINT "pending_items_pkey" PRIMARY KEY (id),
  CONSTRAINT "pending_items_kind" CHECK ((kind IN ('report', 'conflict', 'proposal', 'digest', 'hold', 'quota_turn', 'agent_changed', 'handover_step', 'grade_run', 'unguarded_session', 'protocol_drift', 'message_loop', 'thread_move'))),
  CONSTRAINT "pending_items_status" CHECK ((status IN ('open', 'settled'))),
  CONSTRAINT "pending_items_agent_id_fkey" FOREIGN KEY (agent_id) REFERENCES agents(id),
  CONSTRAINT "pending_items_project_id_fkey" FOREIGN KEY (project_id) REFERENCES projects(id),
  CONSTRAINT "pending_items_settled_change_id_fkey" FOREIGN KEY (settled_change_id) REFERENCES changes(id)
);

CREATE TABLE "pm_commitments" (
  "id" TEXT NOT NULL,
  "project_id" TEXT NOT NULL,
  "owner_id" TEXT NOT NULL,
  "board" TEXT NOT NULL,
  "ticket" TEXT NOT NULL,
  "revision" INTEGER NOT NULL,
  "instruction" TEXT NOT NULL,
  "outcome" TEXT NOT NULL,
  "evidence" TEXT,
  "source" TEXT NOT NULL,
  "request_id" TEXT NOT NULL,
  "dispatched_at" TEXT,
  "dispatch_session_id" TEXT,
  "notice_state" TEXT,
  "attempts" INTEGER NOT NULL DEFAULT 0,
  "retry_at" TEXT,
  "failure" TEXT,
  "observed" TEXT,
  "generation" INTEGER NOT NULL DEFAULT 0,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  "quote" TEXT,
  "dispatch_after" TEXT,
  "cancelled_at" TEXT,
  "approved" BOOL NOT NULL DEFAULT 0,
  CONSTRAINT "pm_commitments_pkey" PRIMARY KEY (id),
  CONSTRAINT "pm_instruction" CHECK ((instruction IN ('propose', 'accept', 'hold', 'resume', 'verify'))),
  CONSTRAINT "pm_commitments_dispatch_session_id_fkey" FOREIGN KEY (dispatch_session_id) REFERENCES sessions(id),
  CONSTRAINT "pm_commitments_owner_id_fkey" FOREIGN KEY (owner_id) REFERENCES agents(id),
  CONSTRAINT "pm_commitments_project_id_fkey" FOREIGN KEY (project_id) REFERENCES projects(id)
);

CREATE TABLE "pm_proposals" (
  "id" TEXT NOT NULL,
  "project_id" TEXT NOT NULL,
  "lead_id" TEXT NOT NULL,
  "session_id" TEXT NOT NULL,
  "turn" INTEGER NOT NULL,
  "source" TEXT NOT NULL,
  "board" TEXT NOT NULL,
  "ticket" TEXT NOT NULL,
  "fingerprint" BLOB NOT NULL,
  "revision" INTEGER NOT NULL,
  "title" TEXT NOT NULL,
  "outcome" TEXT NOT NULL,
  "resolved_at" TEXT,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  CONSTRAINT "pm_proposals_pkey" PRIMARY KEY (id)
);

CREATE TABLE "pm_wakes" (
  "id" TEXT NOT NULL,
  "key" TEXT NOT NULL,
  "attempts" INTEGER NOT NULL,
  "retry_at" TEXT NOT NULL,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  CONSTRAINT "pm_wakes_pkey" PRIMARY KEY (id)
);

CREATE TABLE "pr_watches" (
  "id" TEXT NOT NULL,
  "repo_slug" TEXT NOT NULL,
  "pr_number" INTEGER NOT NULL,
  "domain" TEXT NOT NULL,
  "target_kind" TEXT NOT NULL,
  "target_ref" TEXT NOT NULL,
  "status" TEXT NOT NULL DEFAULT 'active',
  "head_sha" TEXT,
  "checks_state" TEXT,
  "review_state" TEXT,
  "mergeable" TEXT,
  "wake_on" JSON_TEXT NOT NULL DEFAULT '["checks_failed", "changes_requested", "merge_conflict"]',
  "last_event_key" TEXT,
  "events" INTEGER NOT NULL DEFAULT 0,
  "last_event_summary" TEXT,
  "last_checked_at" TEXT,
  "next_check_at" TEXT,
  "expires_at" TEXT NOT NULL,
  "error" TEXT,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  "domain_id" TEXT GENERATED ALWAYS AS ((CASE domain WHEN 'personal' THEN 'ca333599-15bd-0405-ee87-bf9c75046a11' WHEN 'work' THEN '2cc43414-8be6-700b-8d7f-d6688887c3dd' END)) STORED,
  "details" JSON_TEXT NOT NULL DEFAULT '{}',
  "details_hash" TEXT,
  "last_succeeded_at" TEXT,
  "state_changed_at" TEXT,
  "pending_delivery" JSON_TEXT,
  "merge_reconcile_pending" BOOL NOT NULL DEFAULT 0,
  CONSTRAINT "pr_watches_pkey" PRIMARY KEY (id),
  CONSTRAINT "pr_watches_checks_state" CHECK (((checks_state IS NULL) OR (checks_state IN ('pending', 'success', 'failure')))),
  CONSTRAINT "pr_watches_domain" CHECK ((domain IN ('work', 'personal'))),
  CONSTRAINT "pr_watches_events" CHECK ((events >= 0)),
  CONSTRAINT "pr_watches_mergeable" CHECK (((mergeable IS NULL) OR (mergeable IN ('mergeable', 'conflicting', 'unknown')))),
  CONSTRAINT "pr_watches_pr_number" CHECK ((pr_number > 0)),
  CONSTRAINT "pr_watches_review_state" CHECK (((review_state IS NULL) OR (review_state IN ('approved', 'changes_requested', 'review_required')))),
  CONSTRAINT "pr_watches_status" CHECK ((status IN ('active', 'merged', 'closed', 'paused', 'errored', 'stopped'))),
  CONSTRAINT "pr_watches_target_kind" CHECK ((target_kind IN ('worker', 'thread', 'agent'))),
  CONSTRAINT "pr_watches_wake_on" CHECK ((json_type(wake_on) = 'array')),
  CONSTRAINT "pr_watches_domain_id_fkey" FOREIGN KEY (domain_id) REFERENCES domains(id)
);

CREATE TABLE "profile_domains" (
  "id" TEXT NOT NULL,
  "harness" TEXT NOT NULL,
  "profile" TEXT NOT NULL,
  "domain" TEXT,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  "domain_id" TEXT GENERATED ALWAYS AS ((CASE domain WHEN 'personal' THEN 'ca333599-15bd-0405-ee87-bf9c75046a11' WHEN 'work' THEN '2cc43414-8be6-700b-8d7f-d6688887c3dd' END)) STORED,
  "disabled" BOOL NOT NULL DEFAULT 0,
  "note" TEXT,
  CONSTRAINT "profile_domains_pkey" PRIMARY KEY (id),
  CONSTRAINT "profile_domains_domain" CHECK ((domain IN ('work', 'personal'))),
  CONSTRAINT "profile_domains_harness" CHECK ((harness IN ('claude', 'codex', 'antigravity', 'grok'))),
  CONSTRAINT "profile_domains_domain_id_fkey" FOREIGN KEY (domain_id) REFERENCES domains(id)
);

CREATE TABLE "profile_grants" (
  "id" TEXT NOT NULL,
  "profile_domain_id" TEXT NOT NULL,
  "domain_id" TEXT NOT NULL,
  "active" BOOL NOT NULL DEFAULT 1,
  CONSTRAINT "profile_grants_pkey" PRIMARY KEY (id),
  CONSTRAINT "profile_grants_domain_id_fkey" FOREIGN KEY (domain_id) REFERENCES domains(id),
  CONSTRAINT "profile_grants_profile_domain_id_fkey" FOREIGN KEY (profile_domain_id) REFERENCES profile_domains(id)
);

CREATE TABLE "project_boards" (
  "id" TEXT NOT NULL,
  "project_id" TEXT NOT NULL,
  "board_path" TEXT NOT NULL,
  "unlinked_at" TEXT,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  CONSTRAINT "project_boards_pkey" PRIMARY KEY (id),
  CONSTRAINT "project_boards_project_id_fkey" FOREIGN KEY (project_id) REFERENCES projects(id)
);

CREATE TABLE "projects" (
  "id" TEXT NOT NULL,
  "slug" TEXT NOT NULL,
  "name" TEXT NOT NULL,
  "kind" TEXT NOT NULL DEFAULT 'unit',
  "domain" TEXT NOT NULL,
  "parent_id" TEXT,
  "spun_out_of_id" TEXT,
  "home_instance_id" TEXT NOT NULL,
  "lead_agent_id" TEXT,
  "node_id" TEXT,
  "workdir" TEXT,
  "handover_from" TEXT,
  "refresh_marks" JSON_TEXT NOT NULL DEFAULT '{}',
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  "repo_key" TEXT,
  "repo_node_id" TEXT,
  "rail_pinned" BOOL NOT NULL DEFAULT 1,
  "space_id" TEXT,
  "description" TEXT,
  "description_source" TEXT,
  "described_at" TEXT,
  "domain_id" TEXT GENERATED ALWAYS AS ((CASE domain WHEN 'personal' THEN 'ca333599-15bd-0405-ee87-bf9c75046a11' WHEN 'work' THEN '2cc43414-8be6-700b-8d7f-d6688887c3dd' END)) STORED,
  "allow_work_profiles" BOOL NOT NULL DEFAULT 0,
  "autonomy" JSON_TEXT NOT NULL DEFAULT '{}',
  "archived_at" TEXT,
  CONSTRAINT "projects_pkey" PRIMARY KEY (id),
  CONSTRAINT "projects_description_length" CHECK ((length(description) <= 280)),
  CONSTRAINT "projects_description_source" CHECK ((description_source IN ('manual', 'agent', 'ontic'))),
  CONSTRAINT "projects_domain" CHECK ((domain IN ('work', 'personal'))),
  CONSTRAINT "projects_kind" CHECK ((kind IN ('unit', 'initiative', 'program'))),
  CONSTRAINT "projects_domain_id_fkey" FOREIGN KEY (domain_id) REFERENCES domains(id),
  CONSTRAINT "projects_home_instance_id_fkey" FOREIGN KEY (home_instance_id) REFERENCES instances(id),
  CONSTRAINT "projects_lead_agent_id_fkey" FOREIGN KEY (lead_agent_id) REFERENCES agents(id),
  CONSTRAINT "projects_node_id_fkey" FOREIGN KEY (node_id) REFERENCES nodes(id) DEFERRABLE INITIALLY DEFERRED,
  CONSTRAINT "projects_parent_id_fkey" FOREIGN KEY (parent_id) REFERENCES projects(id),
  CONSTRAINT "projects_repo_node_id_fkey" FOREIGN KEY (repo_node_id) REFERENCES nodes(id) ON DELETE RESTRICT,
  CONSTRAINT "projects_space_wall" FOREIGN KEY (space_id, domain) REFERENCES spaces(id, domain) ON DELETE RESTRICT,
  CONSTRAINT "projects_spun_out_of_id_fkey" FOREIGN KEY (spun_out_of_id) REFERENCES projects(id)
);

CREATE TABLE "quota_acks" (
  "id" TEXT NOT NULL,
  "key" TEXT NOT NULL,
  "marker" TEXT NOT NULL,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  CONSTRAINT "quota_acks_pkey" PRIMARY KEY (id)
);

CREATE TABLE "remote_worker_watches" (
  "id" TEXT NOT NULL,
  "peer" TEXT NOT NULL,
  "ticket_ref" TEXT NOT NULL,
  "starter_session_id" TEXT NOT NULL,
  "starter_agent_id" TEXT NOT NULL,
  "starter_thread_id" TEXT,
  "project_id" TEXT,
  "domain" TEXT NOT NULL DEFAULT 'work',
  "last_state" TEXT,
  "status" TEXT NOT NULL DEFAULT 'active',
  "notified_at" TEXT,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  CONSTRAINT "remote_worker_watches_pkey" PRIMARY KEY (id),
  CONSTRAINT "remote_worker_watches_status" CHECK ((status IN ('active', 'notified', 'cancelled'))),
  CONSTRAINT "remote_worker_watches_project_id_fkey" FOREIGN KEY (project_id) REFERENCES projects(id) ON DELETE SET NULL,
  CONSTRAINT "remote_worker_watches_starter_agent_id_fkey" FOREIGN KEY (starter_agent_id) REFERENCES agents(id) ON DELETE CASCADE,
  CONSTRAINT "remote_worker_watches_starter_session_id_fkey" FOREIGN KEY (starter_session_id) REFERENCES sessions(id) ON DELETE CASCADE,
  CONSTRAINT "remote_worker_watches_starter_thread_id_fkey" FOREIGN KEY (starter_thread_id) REFERENCES threads(id) ON DELETE SET NULL
);

CREATE TABLE "runtime_bindings" (
  "id" TEXT NOT NULL,
  "operation" TEXT NOT NULL,
  "operation_id" TEXT NOT NULL,
  "project_id" TEXT,
  "harness" TEXT,
  "profile" TEXT,
  "model" TEXT,
  "revisions" JSON_TEXT NOT NULL,
  "blocked" BOOL NOT NULL,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  CONSTRAINT "runtime_bindings_pkey" PRIMARY KEY (id)
);

CREATE TABLE "schedule_runs" (
  "id" TEXT NOT NULL,
  "schedule_id" TEXT NOT NULL,
  "trigger" TEXT NOT NULL,
  "scheduled_for" TEXT,
  "status" TEXT NOT NULL,
  "message_id" TEXT NOT NULL,
  "thread_id" TEXT,
  "session_id" TEXT,
  "error" TEXT,
  "started_at" TEXT NOT NULL,
  "finished_at" TEXT,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  CONSTRAINT "schedule_runs_pkey" PRIMARY KEY (id),
  CONSTRAINT "schedule_runs_status" CHECK ((status IN ('sent', 'failed', 'skipped'))),
  CONSTRAINT "schedule_runs_trigger" CHECK ((trigger IN ('scheduled', 'manual'))),
  CONSTRAINT "schedule_runs_schedule_id_fkey" FOREIGN KEY (schedule_id) REFERENCES schedules(id) ON DELETE CASCADE
);

CREATE TABLE "schedules" (
  "id" TEXT NOT NULL,
  "name" TEXT NOT NULL,
  "prompt" TEXT NOT NULL,
  "agent_id" TEXT NOT NULL,
  "project_id" TEXT,
  "domain" TEXT NOT NULL,
  "cron" TEXT NOT NULL,
  "delivery" TEXT NOT NULL DEFAULT 'own_thread',
  "enabled" BOOL NOT NULL DEFAULT 1,
  "next_run_at" TEXT,
  "thread_id" TEXT,
  "deleted_at" TEXT,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  "domain_id" TEXT GENERATED ALWAYS AS ((CASE domain WHEN 'personal' THEN 'ca333599-15bd-0405-ee87-bf9c75046a11' WHEN 'work' THEN '2cc43414-8be6-700b-8d7f-d6688887c3dd' END)) STORED,
  CONSTRAINT "schedules_pkey" PRIMARY KEY (id),
  CONSTRAINT "schedules_delivery" CHECK ((delivery IN ('own_thread', 'main_chat'))),
  CONSTRAINT "schedules_domain" CHECK ((domain IN ('work', 'personal'))),
  CONSTRAINT "schedules_agent_id_fkey" FOREIGN KEY (agent_id) REFERENCES agents(id) ON DELETE CASCADE,
  CONSTRAINT "schedules_domain_id_fkey" FOREIGN KEY (domain_id) REFERENCES domains(id),
  CONSTRAINT "schedules_project_id_fkey" FOREIGN KEY (project_id) REFERENCES projects(id) ON DELETE SET NULL,
  CONSTRAINT "schedules_thread_id_fkey" FOREIGN KEY (thread_id) REFERENCES threads(id) ON DELETE SET NULL
);

CREATE TABLE "scribe_events" (
  "id" TEXT NOT NULL,
  "project_id" TEXT NOT NULL,
  "kind" TEXT NOT NULL,
  "locator" JSON_TEXT NOT NULL,
  "digest" TEXT NOT NULL,
  "inserted_at" TEXT NOT NULL,
  CONSTRAINT "scribe_events_pkey" PRIMARY KEY (id),
  CONSTRAINT "scribe_events_project_id_fkey" FOREIGN KEY (project_id) REFERENCES projects(id)
);

CREATE TABLE "scribe_proposals" (
  "id" TEXT NOT NULL,
  "event_id" TEXT NOT NULL,
  "project_id" TEXT NOT NULL,
  "item_id" TEXT NOT NULL,
  "line" INTEGER NOT NULL,
  "excerpt" TEXT NOT NULL,
  "inserted_at" TEXT NOT NULL,
  CONSTRAINT "scribe_proposals_pkey" PRIMARY KEY (id),
  CONSTRAINT "valid_excerpt" CHECK (((line > 0) AND ((length(excerpt) >= 1) AND (length(excerpt) <= 280)))),
  CONSTRAINT "scribe_proposals_event_id_fkey" FOREIGN KEY (event_id) REFERENCES scribe_events(id),
  CONSTRAINT "scribe_proposals_item_id_fkey" FOREIGN KEY (item_id) REFERENCES pending_items(id),
  CONSTRAINT "scribe_proposals_project_id_fkey" FOREIGN KEY (project_id) REFERENCES projects(id)
);

CREATE TABLE "served_refs" (
  "id" TEXT NOT NULL,
  "session_id" TEXT NOT NULL,
  "turn_seq" INTEGER NOT NULL,
  "ref" TEXT NOT NULL,
  "inserted_at" TEXT NOT NULL,
  CONSTRAINT "served_refs_pkey" PRIMARY KEY (id),
  CONSTRAINT "served_refs_session_id_fkey" FOREIGN KEY (session_id) REFERENCES sessions(id)
);

CREATE TABLE "session_checkpoints" (
  "id" TEXT NOT NULL,
  "session_id" TEXT,
  "thread_id" TEXT,
  "agent_id" TEXT,
  "project_id" TEXT,
  "domain" TEXT NOT NULL DEFAULT 'work',
  "trigger" TEXT NOT NULL,
  "summary" TEXT,
  "open_loops" JSON_TEXT NOT NULL DEFAULT '[]',
  "watch_findings" JSON_TEXT NOT NULL DEFAULT '[]',
  "carried_stats" JSON_TEXT NOT NULL DEFAULT '{}',
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  CONSTRAINT "session_checkpoints_pkey" PRIMARY KEY (id),
  CONSTRAINT "session_checkpoints_domain" CHECK ((domain IN ('work', 'personal'))),
  CONSTRAINT "session_checkpoints_trigger" CHECK ((trigger IN ('rotate', 'idle', 'ended', 'pre_compact'))),
  CONSTRAINT "session_checkpoints_agent_id_fkey" FOREIGN KEY (agent_id) REFERENCES agents(id) ON DELETE SET NULL,
  CONSTRAINT "session_checkpoints_project_id_fkey" FOREIGN KEY (project_id) REFERENCES projects(id) ON DELETE SET NULL,
  CONSTRAINT "session_checkpoints_session_id_fkey" FOREIGN KEY (session_id) REFERENCES sessions(id) ON DELETE SET NULL,
  CONSTRAINT "session_checkpoints_thread_id_fkey" FOREIGN KEY (thread_id) REFERENCES threads(id) ON DELETE SET NULL
);

CREATE TABLE "session_inbox" (
  "id" TEXT NOT NULL,
  "session_id" TEXT NOT NULL,
  "message_id" TEXT NOT NULL,
  "by" TEXT NOT NULL,
  "text" TEXT,
  "delivered_at" TEXT,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  "sender_session_id" TEXT,
  "via" TEXT CONSTRAINT "session_inbox_via_limit" CHECK (length("via") <= 255),
  "attachments" JSON_TEXT NOT NULL DEFAULT '{}',
  "sender_instance" TEXT CONSTRAINT "session_inbox_sender_instance_limit" CHECK (length("sender_instance") <= 255),
  "sender_name" TEXT CONSTRAINT "session_inbox_sender_name_limit" CHECK (length("sender_name") <= 255),
  CONSTRAINT "session_inbox_pkey" PRIMARY KEY (id),
  CONSTRAINT "session_inbox_by" CHECK ((by IN ('owner', '{old:owner}', 'agent', 'system', 'peer'))),
  CONSTRAINT "session_inbox_session_id_fkey" FOREIGN KEY (session_id) REFERENCES sessions(id)
);

CREATE TABLE "session_setting_refs" (
  "id" TEXT NOT NULL,
  "session_id" TEXT NOT NULL,
  "project_id" TEXT,
  "revision_id" TEXT NOT NULL,
  "inserted_at" TEXT NOT NULL,
  CONSTRAINT "session_setting_refs_pkey" PRIMARY KEY (id),
  CONSTRAINT "session_setting_refs_project_id_fkey" FOREIGN KEY (project_id) REFERENCES projects(id),
  CONSTRAINT "session_setting_refs_revision_id_fkey" FOREIGN KEY (revision_id) REFERENCES setting_revisions(id),
  CONSTRAINT "session_setting_refs_session_id_fkey" FOREIGN KEY (session_id) REFERENCES sessions(id)
);

CREATE TABLE "sessions" (
  "id" TEXT NOT NULL,
  "agent_id" TEXT NOT NULL,
  "agent_version_id" TEXT NOT NULL,
  "kind" TEXT NOT NULL,
  "harness" TEXT NOT NULL,
  "model" TEXT,
  "profile" TEXT NOT NULL,
  "domain" TEXT NOT NULL,
  "project_id" TEXT,
  "ticket_ref" TEXT,
  "worktree" TEXT,
  "cwd" TEXT,
  "binary_version" TEXT,
  "harness_session_id" TEXT,
  "pointer" JSON_TEXT,
  "status" TEXT NOT NULL,
  "started_at" TEXT,
  "ended_at" TEXT,
  "end_reason" TEXT,
  "reset_at" TEXT,
  "usage" JSON_TEXT NOT NULL DEFAULT '{}',
  "parent_session_id" TEXT,
  "handoff_from_id" TEXT,
  "last_seq" INTEGER NOT NULL DEFAULT 0,
  "last_visit_at" TEXT,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  "foreign_servers" JSON_TEXT NOT NULL DEFAULT '[]',
  "mode" TEXT,
  "effort" TEXT,
  "thread_id" TEXT,
  "council_id" TEXT,
  "council_topic" TEXT,
  "council_role" TEXT,
  "council_position" INTEGER,
  "council_outcome" TEXT,
  "unread_mark_at" TEXT,
  "service_tier" TEXT CONSTRAINT "sessions_service_tier_limit" CHECK (length("service_tier") <= 255),
  "domain_id" TEXT GENERATED ALWAYS AS ((CASE domain WHEN 'personal' THEN 'ca333599-15bd-0405-ee87-bf9c75046a11' WHEN 'work' THEN '2cc43414-8be6-700b-8d7f-d6688887c3dd' END)) STORED,
  "title" TEXT CONSTRAINT "sessions_title_limit" CHECK (length("title") <= 120),
  "council_answer_text" TEXT,
  "stderr_tail" TEXT,
  "source" TEXT NOT NULL DEFAULT 'ontic',
  "context_primed_at" TEXT,
  "external_path" TEXT,
  CONSTRAINT "sessions_pkey" PRIMARY KEY (id),
  CONSTRAINT "sessions_council_outcome" CHECK ((council_outcome IN ('running', 'answered', 'ended'))),
  CONSTRAINT "sessions_council_position" CHECK (((council_position >= 0) AND (council_position <= 19))),
  CONSTRAINT "sessions_domain" CHECK ((domain IN ('work', 'personal'))),
  CONSTRAINT "sessions_effort" CHECK ((effort IN ('low', 'medium', 'high', 'xhigh', 'max', 'ultra', 'persistent'))),
  CONSTRAINT "sessions_end_reason" CHECK ((end_reason IN ('restarted', 'finished', 'ended_by_owner', '{old:ended_by_owner}', 'idle', 'crashed', 'hung', 'host_restarted', 'quota', 'login_expired', 'harness_switched', 'error', 'handed_off'))),
  CONSTRAINT "sessions_harness" CHECK ((harness IN ('claude', 'codex', 'antigravity', 'grok'))),
  CONSTRAINT "sessions_kind" CHECK ((kind IN ('chat', 'worker', 'extractor', 'eval', 'helper', 'side_chat'))),
  CONSTRAINT "sessions_mode" CHECK ((mode IN ('run_free', 'ask', 'gate_answered'))),
  CONSTRAINT "sessions_status" CHECK ((status IN ('starting', 'running', 'waiting', 'idle', 'ended'))),
  CONSTRAINT "sessions_agent_id_fkey" FOREIGN KEY (agent_id) REFERENCES agents(id),
  CONSTRAINT "sessions_agent_version_id_fkey" FOREIGN KEY (agent_version_id) REFERENCES agent_versions(id),
  CONSTRAINT "sessions_domain_id_fkey" FOREIGN KEY (domain_id) REFERENCES domains(id),
  CONSTRAINT "sessions_handoff_from_id_fkey" FOREIGN KEY (handoff_from_id) REFERENCES sessions(id),
  CONSTRAINT "sessions_parent_session_id_fkey" FOREIGN KEY (parent_session_id) REFERENCES sessions(id),
  CONSTRAINT "sessions_project_id_fkey" FOREIGN KEY (project_id) REFERENCES projects(id),
  CONSTRAINT "sessions_thread_id_fkey" FOREIGN KEY (thread_id) REFERENCES threads(id) ON DELETE RESTRICT
);

CREATE TABLE "setting_heads" (
  "id" TEXT NOT NULL,
  "scope" TEXT NOT NULL,
  "project_id" TEXT,
  "revision_id" TEXT NOT NULL,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  CONSTRAINT "setting_heads_pkey" PRIMARY KEY (id),
  CONSTRAINT "valid_scope" CHECK ((scope = COALESCE((project_id), 'workspace'))),
  CONSTRAINT "setting_heads_project_id_fkey" FOREIGN KEY (project_id) REFERENCES projects(id),
  CONSTRAINT "setting_heads_revision_id_fkey" FOREIGN KEY (revision_id, scope) REFERENCES setting_revisions(id, scope)
);

CREATE TABLE "setting_revisions" (
  "id" TEXT NOT NULL,
  "scope" TEXT NOT NULL,
  "project_id" TEXT,
  "version" INTEGER NOT NULL,
  "values" JSON_TEXT NOT NULL,
  "change_id" TEXT NOT NULL,
  "inserted_at" TEXT NOT NULL,
  CONSTRAINT "setting_revisions_pkey" PRIMARY KEY (id),
  CONSTRAINT "positive_version" CHECK ((version > 0)),
  CONSTRAINT "valid_scope" CHECK ((scope = COALESCE((project_id), 'workspace'))),
  CONSTRAINT "setting_revisions_change_id_fkey" FOREIGN KEY (change_id) REFERENCES changes(id),
  CONSTRAINT "setting_revisions_project_id_fkey" FOREIGN KEY (project_id) REFERENCES projects(id)
);

CREATE TABLE "setup_claims" (
  "id" TEXT NOT NULL,
  "token_digest" BLOB NOT NULL,
  "expires_at" TEXT NOT NULL,
  "consumed_at" TEXT,
  "attempts" INTEGER NOT NULL DEFAULT 0,
  "max_attempts" INTEGER NOT NULL DEFAULT 5,
  "last_attempt_at" TEXT,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  CONSTRAINT "setup_claims_pkey" PRIMARY KEY (id),
  CONSTRAINT "setup_claims_attempts_non_negative" CHECK ((attempts >= 0)),
  CONSTRAINT "setup_claims_expiry_after_insert" CHECK ((expires_at > inserted_at)),
  CONSTRAINT "setup_claims_max_attempts_positive" CHECK ((max_attempts >= 1))
);

CREATE TABLE "shared_docs" (
  "id" TEXT NOT NULL,
  "project_id" TEXT NOT NULL,
  "name" TEXT NOT NULL,
  "sha256" TEXT NOT NULL,
  "bytes" INTEGER NOT NULL,
  "agent_id" TEXT NOT NULL,
  "session_id" TEXT NOT NULL,
  "turn_seq" INTEGER NOT NULL,
  "written_at" TEXT NOT NULL,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  CONSTRAINT "shared_docs_pkey" PRIMARY KEY (id),
  CONSTRAINT "shared_docs_agent_id_fkey" FOREIGN KEY (agent_id) REFERENCES agents(id),
  CONSTRAINT "shared_docs_project_id_fkey" FOREIGN KEY (project_id) REFERENCES projects(id),
  CONSTRAINT "shared_docs_session_id_fkey" FOREIGN KEY (session_id) REFERENCES sessions(id)
);

CREATE TABLE "source_lists" (
  "id" TEXT NOT NULL,
  "project_id" TEXT NOT NULL,
  "status" TEXT NOT NULL DEFAULT 'proposed',
  "sources" JSON_TEXT_LIST NOT NULL DEFAULT '[]',
  "item_id" TEXT,
  "approved_at" TEXT,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  CONSTRAINT "source_lists_pkey" PRIMARY KEY (id),
  CONSTRAINT "source_lists_status" CHECK ((status IN ('proposed', 'approved', 'replaced'))),
  CONSTRAINT "source_lists_project_id_fkey" FOREIGN KEY (project_id) REFERENCES projects(id)
);

CREATE TABLE "source_marks" (
  "id" TEXT NOT NULL,
  "project_id" TEXT NOT NULL,
  "key" TEXT NOT NULL,
  "mark" TEXT NOT NULL,
  "count" INTEGER,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  CONSTRAINT "source_marks_pkey" PRIMARY KEY (id),
  CONSTRAINT "source_marks_project_id_fkey" FOREIGN KEY (project_id) REFERENCES projects(id)
);

CREATE TABLE "sources" (
  "id" TEXT NOT NULL,
  "kind" TEXT NOT NULL,
  "locator" JSON_TEXT NOT NULL,
  "locator_key" TEXT NOT NULL,
  "url" TEXT,
  "title" TEXT,
  "observed_at" TEXT,
  "gone_at" TEXT,
  "project_id" TEXT,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  "author_account_id" TEXT,
  "first_not_found_at" TEXT,
  CONSTRAINT "sources_pkey" PRIMARY KEY (id),
  CONSTRAINT "sources_kind" CHECK ((kind IN ('slack_message', 'slack_thread', 'jira_issue', 'jira_comment', 'bw_ticket', 'harness_turn', 'archive_turn', 'upload', 'artifact', 'manual', 'git_commit', 'git_blob', 'github_review', 'github_pull_request', 'truth_snapshot'))),
  CONSTRAINT "sources_author_account_id_fkey" FOREIGN KEY (author_account_id) REFERENCES accounts(id),
  CONSTRAINT "sources_project_id_fkey" FOREIGN KEY (project_id) REFERENCES projects(id)
);

CREATE TABLE "spaces" (
  "id" TEXT NOT NULL,
  "slug" TEXT NOT NULL,
  "label" TEXT NOT NULL,
  "mark" TEXT NOT NULL,
  "domain" TEXT NOT NULL,
  "tint" TEXT NOT NULL,
  "position" INTEGER NOT NULL DEFAULT 0,
  "deleted_at" TEXT,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  "domain_id" TEXT GENERATED ALWAYS AS ((CASE domain WHEN 'personal' THEN 'ca333599-15bd-0405-ee87-bf9c75046a11' WHEN 'work' THEN '2cc43414-8be6-700b-8d7f-d6688887c3dd' END)) STORED,
  CONSTRAINT "spaces_pkey" PRIMARY KEY (id),
  CONSTRAINT "spaces_domain" CHECK ((domain IN ('work', 'personal'))),
  CONSTRAINT "spaces_label_length" CHECK (((length(label) >= 1) AND (length(label) <= 40))),
  CONSTRAINT "spaces_mark_length" CHECK (((length(mark) >= 1) AND (length(mark) <= 2))),
  CONSTRAINT "spaces_slug" CHECK (((length(slug) <= 40 AND slug GLOB '[a-z0-9]*' AND slug NOT GLOB '*[^a-z0-9-]*') AND (slug NOT IN ('all', 'work', 'personal')))),
  CONSTRAINT "spaces_tint" CHECK ((tint IN ('space-1', 'space-2', 'space-3', 'space-4'))),
  CONSTRAINT "spaces_domain_id_fkey" FOREIGN KEY (domain_id) REFERENCES domains(id)
);

CREATE TABLE "thread_group_members" (
  "id" TEXT NOT NULL,
  "group_id" TEXT NOT NULL,
  "agent_id" TEXT,
  "thread_id" TEXT,
  "ticket_ref" TEXT,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  "peer" TEXT,
  "peer_key" TEXT,
  CONSTRAINT "thread_group_members_pkey" PRIMARY KEY (id),
  CONSTRAINT "thread_group_members_one_target" CHECK ((((((agent_id IS NOT NULL) + (thread_id IS NOT NULL) + (ticket_ref IS NOT NULL)) = 1) AND (peer IS NULL) AND (peer_key IS NULL)) OR ((((agent_id IS NOT NULL) + (thread_id IS NOT NULL) + (ticket_ref IS NOT NULL)) = 0) AND (peer IS NOT NULL) AND (peer_key IS NOT NULL)))),
  CONSTRAINT "thread_group_members_agent_id_fkey" FOREIGN KEY (agent_id) REFERENCES agents(id) ON DELETE CASCADE,
  CONSTRAINT "thread_group_members_group_id_fkey" FOREIGN KEY (group_id) REFERENCES thread_groups(id) ON DELETE CASCADE,
  CONSTRAINT "thread_group_members_thread_id_fkey" FOREIGN KEY (thread_id) REFERENCES threads(id) ON DELETE CASCADE
);

CREATE TABLE "thread_groups" (
  "id" TEXT NOT NULL,
  "name" TEXT NOT NULL,
  "collapsed" BOOL NOT NULL DEFAULT 0,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  CONSTRAINT "thread_groups_pkey" PRIMARY KEY (id),
  CONSTRAINT "thread_groups_name_length" CHECK (((length(name) >= 1) AND (length(name) <= 80)))
);

CREATE TABLE "threads" (
  "id" TEXT NOT NULL,
  "project_id" TEXT,
  "agent_id" TEXT NOT NULL,
  "title" TEXT,
  "harness" TEXT NOT NULL,
  "profile" TEXT NOT NULL,
  "model" TEXT,
  "effort" TEXT,
  "permission" TEXT NOT NULL,
  "archived_at" TEXT,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  "worktree" TEXT,
  "worktree_branch" TEXT,
  "worktree_state" TEXT,
  "worktree_error" TEXT,
  "settled_at" TEXT,
  "snoozed_until" TEXT,
  "pinned_at" TEXT,
  "service_tier" TEXT CONSTRAINT "threads_service_tier_limit" CHECK (length("service_tier") <= 255),
  "description" TEXT,
  "description_source" TEXT,
  "title_source" TEXT,
  "described_turn" INTEGER,
  "substantive_turns" INTEGER NOT NULL DEFAULT 0,
  "pm_topic" TEXT,
  CONSTRAINT "threads_pkey" PRIMARY KEY (id),
  CONSTRAINT "threads_description_length" CHECK ((length(description) <= 160)),
  CONSTRAINT "threads_description_source" CHECK ((description_source IN ('manual', 'agent', 'ontic'))),
  CONSTRAINT "threads_effort" CHECK ((effort IN ('low', 'medium', 'high', 'xhigh', 'max', 'ultra', 'persistent'))),
  CONSTRAINT "threads_harness" CHECK ((harness IN ('claude', 'codex', 'antigravity', 'grok'))),
  CONSTRAINT "threads_permission" CHECK ((permission IN ('run_free', 'ask'))),
  CONSTRAINT "threads_title_source" CHECK ((title_source IN ('manual', 'agent', 'first_message', 'ontic'))),
  CONSTRAINT "threads_worktree_state" CHECK ((worktree_state IN ('pending', 'ready', 'failed'))),
  CONSTRAINT "threads_agent_id_fkey" FOREIGN KEY (agent_id) REFERENCES agents(id),
  CONSTRAINT "threads_project_id_fkey" FOREIGN KEY (project_id) REFERENCES projects(id)
);

CREATE TABLE "truth_checks" (
  "id" TEXT NOT NULL,
  "session_id" TEXT NOT NULL,
  "agent_id" TEXT NOT NULL,
  "worktree" TEXT NOT NULL,
  "base" TEXT NOT NULL,
  "tree" TEXT NOT NULL,
  "patch_digest" TEXT NOT NULL,
  "rule_version" TEXT NOT NULL,
  "refs" JSON_TEXT NOT NULL,
  "mode" TEXT NOT NULL,
  "hold_id" TEXT,
  "expires_at" TEXT,
  "published_at" TEXT,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  CONSTRAINT "truth_checks_pkey" PRIMARY KEY (id),
  CONSTRAINT "truth_checks_hold_id_fkey" FOREIGN KEY (hold_id) REFERENCES holds(id),
  CONSTRAINT "truth_checks_session_id_fkey" FOREIGN KEY (session_id) REFERENCES sessions(id)
);

CREATE TABLE "truth_import_receipts" (
  "id" TEXT NOT NULL,
  "project_id" TEXT NOT NULL,
  "publisher" TEXT NOT NULL,
  "ref" TEXT NOT NULL,
  "fact_id" TEXT,
  "source_id" TEXT,
  "created" BOOL NOT NULL DEFAULT 0,
  "proposal_retired_at" TEXT,
  "withdrawn" BOOL NOT NULL DEFAULT 0,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  CONSTRAINT "truth_import_receipts_pkey" PRIMARY KEY (id),
  CONSTRAINT "truth_import_receipts_fact_id_fkey" FOREIGN KEY (fact_id) REFERENCES facts(id),
  CONSTRAINT "truth_import_receipts_project_id_fkey" FOREIGN KEY (project_id) REFERENCES projects(id),
  CONSTRAINT "truth_import_receipts_source_id_fkey" FOREIGN KEY (source_id) REFERENCES sources(id)
);

CREATE TABLE "truth_revisions" (
  "id" TEXT NOT NULL,
  "project_id" TEXT NOT NULL,
  "channel" TEXT NOT NULL,
  "revision" INTEGER NOT NULL,
  "digest" TEXT NOT NULL,
  "acknowledged" BOOL NOT NULL DEFAULT 0,
  CONSTRAINT "truth_revisions_pkey" PRIMARY KEY (id),
  CONSTRAINT "truth_revisions_project_id_fkey" FOREIGN KEY (project_id) REFERENCES projects(id) ON DELETE CASCADE
);

CREATE TABLE "turn_tools" (
  "id" TEXT NOT NULL,
  "session_id" TEXT NOT NULL,
  "turn_seq" INTEGER NOT NULL,
  "tools" JSON_TEXT NOT NULL DEFAULT '[]',
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  CONSTRAINT "turn_tools_pkey" PRIMARY KEY (id),
  CONSTRAINT "turn_tools_session_id_fkey" FOREIGN KEY (session_id) REFERENCES sessions(id)
);

CREATE TABLE "turn_truth_refs" (
  "id" TEXT NOT NULL,
  "session_id" TEXT NOT NULL,
  "turn_seq" INTEGER NOT NULL,
  "channel" TEXT NOT NULL,
  "ref" TEXT NOT NULL,
  "digest" TEXT NOT NULL,
  "decision" BOOL NOT NULL,
  "retained" BOOL NOT NULL DEFAULT 0,
  CONSTRAINT "turn_truth_refs_pkey" PRIMARY KEY (id),
  CONSTRAINT "truth_delivery" CHECK ((channel IN ('brief', 'tool'))),
  CONSTRAINT "turn_truth_refs_session_id_fkey" FOREIGN KEY (session_id) REFERENCES sessions(id)
);

CREATE TABLE "turns" (
  "id" TEXT NOT NULL,
  "session_id" TEXT NOT NULL,
  "project_id" TEXT,
  "seq" INTEGER NOT NULL,
  "by" TEXT NOT NULL,
  "started_at" TEXT NOT NULL,
  "ended_at" TEXT,
  "stop_reason" TEXT,
  "usage" JSON_TEXT NOT NULL DEFAULT '{}',
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  "cited_refs" JSON_TEXT NOT NULL DEFAULT '[]',
  "uncited" BOOL NOT NULL DEFAULT 0,
  "sender_session_id" TEXT,
  "via" TEXT CONSTRAINT "turns_via_limit" CHECK (length("via") <= 255),
  "sender_instance" TEXT CONSTRAINT "turns_sender_instance_limit" CHECK (length("sender_instance") <= 255),
  "sender_name" TEXT CONSTRAINT "turns_sender_name_limit" CHECK (length("sender_name") <= 255),
  "watch_id" TEXT,
  "watch_run" INTEGER,
  CONSTRAINT "turns_pkey" PRIMARY KEY (id),
  CONSTRAINT "turns_by" CHECK ((by IN ('owner', '{old:owner}', 'agent', 'system', 'peer'))),
  CONSTRAINT "turns_project_id_fkey" FOREIGN KEY (project_id) REFERENCES projects(id),
  CONSTRAINT "turns_session_id_fkey" FOREIGN KEY (session_id) REFERENCES sessions(id),
  CONSTRAINT "turns_watch_id_fkey" FOREIGN KEY (watch_id) REFERENCES watches(id) ON DELETE SET NULL
);

CREATE TABLE "uploads" (
  "id" TEXT NOT NULL,
  "project_id" TEXT NOT NULL,
  "source_id" TEXT NOT NULL,
  "name" TEXT NOT NULL,
  "path" TEXT NOT NULL,
  "sha256" TEXT NOT NULL,
  "size" INTEGER NOT NULL,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  CONSTRAINT "uploads_pkey" PRIMARY KEY (id),
  CONSTRAINT "uploads_project_id_fkey" FOREIGN KEY (project_id) REFERENCES projects(id),
  CONSTRAINT "uploads_source_id_fkey" FOREIGN KEY (source_id) REFERENCES sources(id)
);

CREATE TABLE "users" (
  "id" TEXT NOT NULL,
  "email" TEXT NOT NULL,
  "hashed_password" TEXT NOT NULL,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  CONSTRAINT "users_pkey" PRIMARY KEY (id)
);

CREATE TABLE "users_tokens" (
  "id" TEXT NOT NULL,
  "user_id" TEXT NOT NULL,
  "token" BLOB NOT NULL,
  "context" TEXT NOT NULL,
  "inserted_at" TEXT NOT NULL,
  CONSTRAINT "users_tokens_pkey" PRIMARY KEY (id),
  CONSTRAINT "users_tokens_context" CHECK ((context = 'session')),
  CONSTRAINT "users_tokens_user_id_fkey" FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
);

CREATE TABLE "watches" (
  "id" TEXT NOT NULL,
  "project_id" TEXT,
  "domain" TEXT NOT NULL,
  "kind" TEXT NOT NULL,
  "status" TEXT NOT NULL DEFAULT 'active',
  "target_type" TEXT NOT NULL,
  "target_id" TEXT NOT NULL,
  "created_by_agent_id" TEXT,
  "created_by_session_id" TEXT,
  "dedupe_key" TEXT,
  "max_runs" INTEGER,
  "runs_count" INTEGER NOT NULL DEFAULT 0,
  "interval_seconds" INTEGER,
  "backoff" TEXT NOT NULL DEFAULT 'none',
  "max_interval_seconds" INTEGER NOT NULL DEFAULT 3600,
  "expires_at" TEXT,
  "next_run_at" TEXT NOT NULL,
  "last_run_at" TEXT,
  "ended_at" TEXT,
  "end_reason" TEXT,
  "consecutive_errors" INTEGER NOT NULL DEFAULT 0,
  "label" TEXT NOT NULL,
  "stop_condition" TEXT,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  "domain_id" TEXT GENERATED ALWAYS AS ((CASE domain WHEN 'personal' THEN 'ca333599-15bd-0405-ee87-bf9c75046a11' WHEN 'work' THEN '2cc43414-8be6-700b-8d7f-d6688887c3dd' END)) STORED,
  "quiet_since" TEXT,
  "quiet_streak" INTEGER NOT NULL DEFAULT 0,
  "changed_run" INTEGER NOT NULL DEFAULT 0,
  "held" TEXT,
  "budget_until" TEXT,
  "budget_count" INTEGER NOT NULL DEFAULT 0,
  "reserved" BOOL NOT NULL DEFAULT 0,
  "prompt" TEXT,
  CONSTRAINT "watches_pkey" PRIMARY KEY (id),
  CONSTRAINT "watches_backoff" CHECK ((backoff IN ('none', '1.5x', '2x'))),
  CONSTRAINT "watches_consecutive_errors" CHECK (((consecutive_errors >= 0) AND (consecutive_errors <= 3))),
  CONSTRAINT "watches_dedupe_key_length" CHECK ((length(dedupe_key) <= 120)),
  CONSTRAINT "watches_domain" CHECK ((domain IN ('work', 'personal'))),
  CONSTRAINT "watches_end_reason" CHECK ((end_reason IN ('max_runs', 'expired', 'cancelled', 'replaced', 'ended_by_owner', '{old:ended_by_owner}', 'worker_stopped', 'worker_merged', 'worktree_removed', 'thread_archived', 'errors'))),
  CONSTRAINT "watches_interval_seconds" CHECK ((((kind <> 'interval') AND (interval_seconds IS NULL)) OR ((kind = 'interval') AND (interval_seconds IS NOT NULL) AND (interval_seconds >= 15)))),
  CONSTRAINT "watches_kind" CHECK ((kind IN ('timer', 'interval'))),
  CONSTRAINT "watches_label_present" CHECK ((length(label) > 0)),
  CONSTRAINT "watches_lifecycle" CHECK ((status IN ('active', 'paused', 'done', 'cancelled', 'expired', 'failed'))),
  CONSTRAINT "watches_max_interval_seconds" CHECK ((max_interval_seconds >= 15)),
  CONSTRAINT "watches_positive_runs" CHECK ((max_runs > 0)),
  CONSTRAINT "watches_runs_count" CHECK (((runs_count >= 0) AND (runs_count <= max_runs))),
  CONSTRAINT "watches_target_type" CHECK ((target_type IN ('agent', 'worker', 'thread'))),
  CONSTRAINT "watches_created_by_agent_id_fkey" FOREIGN KEY (created_by_agent_id) REFERENCES agents(id) ON DELETE SET NULL,
  CONSTRAINT "watches_domain_id_fkey" FOREIGN KEY (domain_id) REFERENCES domains(id),
  CONSTRAINT "watches_project_id_fkey" FOREIGN KEY (project_id) REFERENCES projects(id) ON DELETE SET NULL
);

CREATE TABLE "workers" (
  "id" TEXT NOT NULL,
  "ticket_ref" TEXT NOT NULL,
  "title" TEXT,
  "project_id" TEXT,
  "board" TEXT,
  "repo" TEXT NOT NULL,
  "harness" TEXT,
  "model" TEXT,
  "profile" TEXT,
  "status" TEXT NOT NULL,
  "queued_at" TEXT,
  "started_by_agent_id" TEXT,
  "started_by_session_id" TEXT,
  "started_at" TEXT,
  "session_id" TEXT,
  "session_ids" JSON_TEXT NOT NULL DEFAULT '[]',
  "worktree" TEXT,
  "stage" TEXT,
  "pr_number" INTEGER,
  "merged_at" TEXT,
  "stopped_at" TEXT,
  "stopped_by_agent_id" TEXT,
  "worktree_removed_at" TEXT,
  "branch_deleted_at" TEXT,
  "error" TEXT,
  "inserted_at" TEXT NOT NULL,
  "updated_at" TEXT NOT NULL,
  "icon_shape" TEXT,
  "icon_hue" TEXT,
  "stack" BOOL NOT NULL DEFAULT 1,
  "mode" TEXT NOT NULL DEFAULT 'ticket',
  "domain" TEXT,
  "target" TEXT NOT NULL DEFAULT 'local',
  "notify_starter" BOOL NOT NULL DEFAULT 0,
  "started_by_remote" JSON_TEXT,
  "stopped_by_remote" JSON_TEXT,
  "domain_id" TEXT GENERATED ALWAYS AS ((CASE domain WHEN 'personal' THEN 'ca333599-15bd-0405-ee87-bf9c75046a11' WHEN 'work' THEN '2cc43414-8be6-700b-8d7f-d6688887c3dd' END)) STORED,
  "ticket_id" TEXT,
  "ticket_key_id" TEXT,
  "policy_peer" TEXT,
  "pm_instruction_id" TEXT,
  "setup_degraded" TEXT CONSTRAINT "workers_setup_degraded_limit" CHECK (length("setup_degraded") <= 255),
  "setup_log" TEXT,
  CONSTRAINT "workers_pkey" PRIMARY KEY (id),
  CONSTRAINT "workers_domain_check" CHECK (((domain IS NULL) OR (domain IN ('work', 'personal')))),
  CONSTRAINT "workers_harness" CHECK (((harness IS NULL) OR (harness IN ('claude', 'codex', 'antigravity', 'grok')))),
  CONSTRAINT "workers_mode_check" CHECK ((mode IN ('ticket', 'prompt'))),
  CONSTRAINT "workers_stage" CHECK (((stage IS NULL) OR (stage IN ('started', 'working', 'checks', 'pr_open', 'merged')))),
  CONSTRAINT "workers_status" CHECK ((status IN ('queued', 'starting', 'started', 'dequeued', 'failed'))),
  CONSTRAINT "workers_target_check" CHECK ((target IN ('local', 'devbox'))),
  CONSTRAINT "workers_domain_id_fkey" FOREIGN KEY (domain_id) REFERENCES domains(id),
  CONSTRAINT "workers_project_id_fkey" FOREIGN KEY (project_id) REFERENCES projects(id),
  CONSTRAINT "workers_session_id_fkey" FOREIGN KEY (session_id) REFERENCES sessions(id),
  CONSTRAINT "workers_started_by_agent_id_fkey" FOREIGN KEY (started_by_agent_id) REFERENCES agents(id),
  CONSTRAINT "workers_started_by_session_id_fkey" FOREIGN KEY (started_by_session_id) REFERENCES sessions(id),
  CONSTRAINT "workers_stopped_by_agent_id_fkey" FOREIGN KEY (stopped_by_agent_id) REFERENCES agents(id),
  CONSTRAINT "workers_ticket_key_id_fkey" FOREIGN KEY (ticket_key_id, ticket_ref, ticket_id) REFERENCES bw_ticket_keys(id, worker_ref, ticket_id)
);

CREATE UNIQUE INDEX accounts_system_workspace_external_id_index ON accounts (system, COALESCE(workspace, ''), external_id);

CREATE INDEX agent_promises_agent_id_status_index ON agent_promises (agent_id, status);

CREATE INDEX agent_promises_due_unreminded_idx ON agent_promises (due_at) WHERE ((status IN ('open', 'blocked')) AND (due_at IS NOT NULL) AND (reminded_at IS NULL));

CREATE INDEX agent_promises_project_id_status_index ON agent_promises (project_id, status);

CREATE INDEX agent_promises_session_id_status_index ON agent_promises (session_id, status);

CREATE INDEX agent_promises_thread_id_status_index ON agent_promises (thread_id, status);

CREATE UNIQUE INDEX agent_versions_agent_id_n_index ON agent_versions (agent_id, n);

CREATE INDEX agents_archived_at_index ON agents (archived_at);

CREATE INDEX agents_project_id_index ON agents (project_id);

CREATE UNIQUE INDEX agents_slug_index ON agents (slug);

CREATE INDEX archive_files_archive_id_index ON archive_files (archive_id);

CREATE UNIQUE INDEX archive_files_sha256_index ON archive_files (sha256);

CREATE INDEX archives_project_id_index ON archives (project_id);

CREATE INDEX artifact_memberships_agent_id_index ON artifact_memberships (agent_id);

CREATE UNIQUE INDEX artifact_memberships_artifact_id_session_id_index ON artifact_memberships (artifact_id, session_id);

CREATE INDEX artifact_memberships_project_id_index ON artifact_memberships (project_id);

CREATE INDEX artifact_memberships_session_id_index ON artifact_memberships (session_id);

CREATE UNIQUE INDEX attention_acks_kind_key_index ON attention_acks (kind, key);

CREATE UNIQUE INDEX backfill_chunks_run_id_source_n_index ON backfill_chunks (run_id, source, n);

CREATE INDEX backfill_chunks_session_id_index ON backfill_chunks (session_id);

CREATE UNIQUE INDEX backfill_runs_one_per_project ON backfill_runs (project_id);

CREATE UNIQUE INDEX board_identities_instance_id_common_dir_fingerprint_index ON board_identities (instance_id, common_dir, fingerprint);

CREATE UNIQUE INDEX board_identities_instance_id_id_index ON board_identities (instance_id, id);

CREATE UNIQUE INDEX bw_boards_path_index ON bw_boards (path);

CREATE UNIQUE INDEX bw_bridge_intents_link_id_index ON bw_bridge_intents (link_id);

CREATE UNIQUE INDEX bw_bridge_issue ON bw_bridge_links (board_uuid, tracker, external_id);

CREATE UNIQUE INDEX bw_bridge_links_mapping_id_index ON bw_bridge_links (mapping_id);

CREATE UNIQUE INDEX bw_bridge_mappings_ticket_key_id_tracker_index ON bw_bridge_mappings (ticket_key_id, tracker);

CREATE UNIQUE INDEX bw_ticket_keys_id_worker_ref_ticket_id_index ON bw_ticket_keys (id, worker_ref, ticket_id);

CREATE UNIQUE INDEX bw_ticket_keys_instance_id_board_uuid_ticket_id_index ON bw_ticket_keys (instance_id, board_uuid, ticket_id);

CREATE UNIQUE INDEX bw_ticket_keys_worker_ref_index ON bw_ticket_keys (worker_ref);

CREATE INDEX change_rows_change_id_index ON change_rows (change_id);

CREATE INDEX change_rows_project_id_index ON change_rows (project_id) WHERE (project_id IS NOT NULL);

CREATE INDEX change_rows_project_table_at_idx ON change_rows (project_id, table_name, at DESC) WHERE (project_id IS NOT NULL);

CREATE INDEX change_rows_table_name_row_id_index ON change_rows (table_name, row_id);

CREATE INDEX change_rows_table_row_at_idx ON change_rows (table_name, row_id, at, id);

CREATE INDEX changes_at_index ON changes (at);

CREATE INDEX conflicts_fact_a_id_index ON conflicts (fact_a_id);

CREATE INDEX conflicts_fact_b_id_index ON conflicts (fact_b_id);

CREATE UNIQUE INDEX delivery_intents_hold_id_index ON delivery_intents (hold_id);

CREATE UNIQUE INDEX domains_slug_index ON domains (slug);

CREATE INDEX eval_answers_question_id_index ON eval_answers (question_id);

CREATE UNIQUE INDEX eval_answers_run_id_position_index ON eval_answers (run_id, "position");

CREATE UNIQUE INDEX eval_questions_one_per_n ON eval_questions (project_id, n) WHERE (NOT missed);

CREATE UNIQUE INDEX eval_rehearsal_questions_project_id_n_index ON eval_rehearsal_questions (project_id, n);

CREATE UNIQUE INDEX eval_runs_one_running ON eval_runs (project_id, "set", harness) WHERE (status = 'running');

CREATE INDEX eval_runs_project_id_set_harness_started_at_index ON eval_runs (project_id, "set", harness, started_at);

CREATE INDEX eval_runs_status_index ON eval_runs (status);

CREATE UNIQUE INDEX eval_slides_project_id_harness_index ON eval_slides (project_id, harness);

CREATE INDEX fact_candidates_chunk_id_attempt_index ON fact_candidates (chunk_id, attempt);

CREATE INDEX fact_candidates_run_id_status_index ON fact_candidates (run_id, status);

CREATE UNIQUE INDEX fact_derivations_derived_fact_id_premise_fact_id_index ON fact_derivations (derived_fact_id, premise_fact_id);

CREATE INDEX fact_derivations_premise_fact_id_index ON fact_derivations (premise_fact_id);

CREATE UNIQUE INDEX fact_sources_fact_id_source_id_index ON fact_sources (fact_id, source_id);

CREATE INDEX fact_sources_source_id_index ON fact_sources (source_id);

CREATE INDEX facts_corrected_from_id_index ON facts (corrected_from_id);

CREATE INDEX facts_object_node_id_index ON facts (object_node_id);

CREATE UNIQUE INDEX facts_one_standing ON facts (subject_id, predicate, object_key) WHERE ((retired_at IS NULL) AND (status <> 'replaced'));

CREATE INDEX facts_project_id_index ON facts (project_id);

CREATE INDEX facts_project_standing_idx ON facts (project_id, inserted_at DESC, ref DESC) WHERE ((retired_at IS NULL) AND (status <> 'replaced'));

CREATE UNIQUE INDEX facts_ref_index ON facts (ref);

CREATE INDEX facts_standing_recent_idx ON facts (inserted_at DESC, ref) WHERE ((retired_at IS NULL) AND (status <> 'replaced'));

CREATE INDEX facts_subject_predicate_idx ON facts (subject_id, predicate);

CREATE INDEX facts_subject_standing_recent_idx ON facts (subject_id, inserted_at DESC, ref) WHERE ((retired_at IS NULL) AND (status <> 'replaced'));

CREATE INDEX flow_runs_active_idx ON flow_runs (status, inserted_at DESC) WHERE ((status) IN ('queued', 'running'));

CREATE INDEX flow_runs_inserted_at_index ON flow_runs (inserted_at);

CREATE INDEX flow_runs_parent_thread_id_index ON flow_runs (parent_thread_id);

CREATE INDEX flow_runs_parent_thread_recent_idx ON flow_runs (parent_thread_id, inserted_at DESC);

CREATE INDEX flow_runs_project_id_index ON flow_runs (project_id);

CREATE INDEX flow_runs_status_index ON flow_runs (status);

CREATE INDEX flow_steps_flow_run_id_index ON flow_steps (flow_run_id);

CREATE INDEX flow_steps_flow_run_id_stage_index_index ON flow_steps (flow_run_id, stage_index);

CREATE INDEX flow_steps_session_id_index ON flow_steps (session_id);

CREATE INDEX flow_steps_status_index ON flow_steps (status);

CREATE UNIQUE INDEX holds_n_index ON holds (n);

CREATE INDEX holds_pending_agent_idx ON holds (agent_id, inserted_at) WHERE (status = 'pending');

CREATE INDEX holds_project_id_index ON holds (project_id);

CREATE UNIQUE INDEX holds_ref_index ON holds (ref);

CREATE INDEX holds_unspent_allowances ON holds (digest) WHERE ((kind = 'tool') AND (status = 'approved') AND (used_at IS NULL));

CREATE INDEX holds_waiting_session_idx ON holds (session_id, kind) WHERE ((status = 'pending') OR ((kind = 'draft') AND (backend <> 'mcpd') AND (status = 'withdrawn') AND (result IS NULL)));

CREATE INDEX house_runs_inserted_at_index ON house_runs (inserted_at);

CREATE UNIQUE INDEX instances_name_index ON instances (name);

CREATE UNIQUE INDEX instances_one_self ON instances (self) WHERE self;

CREATE UNIQUE INDEX kinds_key_index ON kinds (key);

CREATE UNIQUE INDEX link_kinds_key_index ON link_kinds (key);

CREATE UNIQUE INDEX look_preset_revisions_change_id_index ON look_preset_revisions (change_id);

CREATE UNIQUE INDEX look_preset_revisions_n_revision_index ON look_preset_revisions (n, revision);

CREATE UNIQUE INDEX look_versions_change_id_index ON look_versions (change_id);

CREATE UNIQUE INDEX look_versions_n_index ON look_versions (n);

CREATE INDEX mcp_tokens_session_id_index ON mcp_tokens (session_id);

CREATE UNIQUE INDEX mcp_tokens_token_hash_index ON mcp_tokens (token_hash);

CREATE UNIQUE INDEX node_merge_rejections_node_a_id_node_b_id_index ON node_merge_rejections (node_a_id, node_b_id);

CREATE INDEX node_merge_rejections_node_b_id_index ON node_merge_rejections (node_b_id);

CREATE INDEX nodes_active_kind_domain_name_idx ON nodes (kind_key, domain, name) WHERE (retired_at IS NULL);

CREATE UNIQUE INDEX nodes_decision_name_key ON nodes (project_id, domain, name_key) WHERE ((retired_at IS NULL) AND (kind_key = 'decision') AND (project_id IS NOT NULL));

CREATE INDEX nodes_merged_into_id_index ON nodes (merged_into_id);

CREATE INDEX nodes_project_id_index ON nodes (project_id);

CREATE UNIQUE INDEX nodes_unscoped_name_key ON nodes (kind_key, domain, name_key) WHERE ((retired_at IS NULL) AND ((kind_key <> 'decision') OR (project_id IS NULL)));

CREATE INDEX peer_outbox_sender_session_id_inserted_at_index ON peer_outbox (sender_session_id, inserted_at);

CREATE UNIQUE INDEX peer_outbox_target_instance_message_id_index ON peer_outbox (target_instance, message_id);

CREATE INDEX peer_outbox_target_instance_status_next_attempt_at_index ON peer_outbox (target_instance, status, next_attempt_at);

CREATE INDEX pending_items_open_kind_idx ON pending_items (kind, inserted_at) WHERE (status = 'open');

CREATE INDEX pending_items_open_thread_move_idx ON pending_items (((refs ->> 'thread_id'))) WHERE ((kind = 'thread_move') AND (status = 'open'));

CREATE INDEX pending_items_project_id_index ON pending_items (project_id);

CREATE INDEX pending_items_status_inserted_at_index ON pending_items (status, inserted_at);

CREATE UNIQUE INDEX pm_commitments_dispatch_session_id_index ON pm_commitments (dispatch_session_id);

CREATE INDEX pm_commitments_failed_idx ON pm_commitments (project_id) WHERE ((cancelled_at IS NULL) AND (instruction <> 'verify') AND (failure IS NOT NULL) AND (failure <> ''));

CREATE UNIQUE INDEX pm_commitments_project_id_request_id_index ON pm_commitments (project_id, request_id);

CREATE UNIQUE INDEX pm_commitments_project_id_ticket_revision_index ON pm_commitments (project_id, ticket, revision);

CREATE UNIQUE INDEX pm_proposals_project_id_lead_id_ticket_index ON pm_proposals (project_id, lead_id, ticket) WHERE (resolved_at IS NULL);

CREATE UNIQUE INDEX pm_wakes_key_index ON pm_wakes (key);

CREATE UNIQUE INDEX pr_watches_active_key ON pr_watches (repo_slug, pr_number, target_kind, target_ref) WHERE (status = 'active');

CREATE INDEX pr_watches_active_target_idx ON pr_watches (target_kind, target_ref) WHERE (status = 'active');

CREATE INDEX pr_watches_errored_idx ON pr_watches (status, updated_at) WHERE ((status = 'errored') OR ((status = 'active') AND (error IS NOT NULL) AND (error <> '')));

CREATE INDEX pr_watches_live_recent_idx ON pr_watches (inserted_at DESC) WHERE (status IN ('active', 'paused', 'errored'));

CREATE INDEX pr_watches_merge_reconcile_pending_idx ON pr_watches (updated_at) WHERE (merge_reconcile_pending = true);

CREATE INDEX pr_watches_status_domain_index ON pr_watches (status, domain);

CREATE INDEX pr_watches_target_kind_target_ref_index ON pr_watches (target_kind, target_ref);

CREATE UNIQUE INDEX profile_domains_harness_profile_index ON profile_domains (harness, profile);

CREATE UNIQUE INDEX profile_grants_profile_domain_id_domain_id_index ON profile_grants (profile_domain_id, domain_id);

CREATE UNIQUE INDEX project_boards_project_id_board_path_index ON project_boards (project_id, board_path);

CREATE INDEX project_boards_project_id_index ON project_boards (project_id);

CREATE INDEX projects_archived_at_index ON projects (archived_at);

CREATE UNIQUE INDEX projects_repo_key_index ON projects (repo_key) WHERE (repo_key IS NOT NULL);

CREATE INDEX projects_repo_node_id_index ON projects (repo_node_id) WHERE (repo_node_id IS NOT NULL);

CREATE UNIQUE INDEX projects_slug_index ON projects (slug);

CREATE INDEX projects_space_id_index ON projects (space_id);

CREATE INDEX projects_workdir_index ON projects (workdir) WHERE (workdir IS NOT NULL);

CREATE UNIQUE INDEX quota_acks_key_index ON quota_acks (key);

CREATE INDEX remote_worker_watches_peer_status_index ON remote_worker_watches (peer, status);

CREATE INDEX remote_worker_watches_starter_session_id_status_index ON remote_worker_watches (starter_session_id, status);

CREATE INDEX runtime_bindings_harness_profile_index ON runtime_bindings (harness, profile);

CREATE UNIQUE INDEX runtime_bindings_operation_operation_id_index ON runtime_bindings (operation, operation_id);

CREATE INDEX runtime_bindings_project_id_index ON runtime_bindings (project_id);

CREATE UNIQUE INDEX schedule_runs_message_id_index ON schedule_runs (message_id);

CREATE UNIQUE INDEX schedule_runs_one_per_slot ON schedule_runs (schedule_id, scheduled_for) WHERE (trigger = 'scheduled');

CREATE INDEX "schedule_runs_schedule_id_started_at_DESC_index" ON schedule_runs (schedule_id, started_at DESC);

CREATE INDEX schedules_active_thread_idx ON schedules (thread_id) WHERE ((deleted_at IS NULL) AND (enabled = true));

CREATE INDEX schedules_agent_id_index ON schedules (agent_id);

CREATE INDEX schedules_deleted_at_index ON schedules (deleted_at);

CREATE INDEX schedules_domain_index ON schedules (domain);

CREATE INDEX schedules_enabled_index ON schedules (enabled);

CREATE UNIQUE INDEX scribe_events_project_id_kind_locator_digest_index ON scribe_events (project_id, kind, locator, digest);

CREATE UNIQUE INDEX scribe_proposals_event_id_index ON scribe_proposals (event_id);

CREATE UNIQUE INDEX scribe_proposals_item_id_index ON scribe_proposals (item_id);

CREATE UNIQUE INDEX served_refs_session_id_turn_seq_ref_index ON served_refs (session_id, turn_seq, ref);

CREATE INDEX session_checkpoints_inserted_at_index ON session_checkpoints (inserted_at);

CREATE INDEX session_checkpoints_project_id_inserted_at_index ON session_checkpoints (project_id, inserted_at);

CREATE INDEX session_checkpoints_session_id_index ON session_checkpoints (session_id);

CREATE INDEX session_checkpoints_thread_id_index ON session_checkpoints (thread_id);

CREATE INDEX session_inbox_sender_instance_message_id_index ON session_inbox (sender_instance, message_id) WHERE (sender_instance IS NOT NULL);

CREATE INDEX session_inbox_sender_session_id_inserted_at_index ON session_inbox (sender_session_id, inserted_at);

CREATE INDEX session_inbox_session_id_inserted_at_index ON session_inbox (session_id, inserted_at);

CREATE UNIQUE INDEX session_inbox_session_id_message_id_index ON session_inbox (session_id, message_id);

CREATE UNIQUE INDEX session_setting_refs_session_id_revision_id_index ON session_setting_refs (session_id, revision_id);

CREATE INDEX sessions_agent_id_index ON sessions (agent_id);

CREATE INDEX sessions_chat_agent_thread_inserted_idx ON sessions (agent_id, thread_id, inserted_at DESC) WHERE (kind = 'chat');

CREATE INDEX sessions_chat_last_visit_idx ON sessions (last_visit_at DESC, inserted_at DESC) WHERE (kind = 'chat');

CREATE INDEX sessions_chat_quota_ended_idx ON sessions (ended_at) WHERE ((kind = 'chat') AND (status = 'ended') AND (end_reason IN ('quota', 'login_expired')));

CREATE INDEX sessions_council_idx ON sessions (council_id, council_position) WHERE (council_id IS NOT NULL);

CREATE INDEX sessions_external_path_idx ON sessions (external_path) WHERE (external_path IS NOT NULL);

CREATE INDEX sessions_handoff_idx ON sessions (handoff_from_id) WHERE (handoff_from_id IS NOT NULL);

CREATE INDEX sessions_harness_session_id_idx ON sessions (harness, harness_session_id) WHERE (harness_session_id IS NOT NULL);

CREATE INDEX sessions_live_kind_status_idx ON sessions (kind, status) WHERE (status <> 'ended');

CREATE INDEX sessions_live_thread_id_index ON sessions (thread_id) WHERE ((thread_id IS NOT NULL) AND (status <> 'ended'));

CREATE INDEX sessions_parent_idx ON sessions (parent_session_id) WHERE (parent_session_id IS NOT NULL);

CREATE INDEX sessions_project_id_index ON sessions (project_id);

CREATE INDEX sessions_project_last_visit_idx ON sessions (project_id, last_visit_at DESC) WHERE (project_id IS NOT NULL);

CREATE INDEX sessions_quota_ended_desc_idx ON sessions (ended_at DESC) WHERE (end_reason = 'quota');

CREATE INDEX sessions_started_inserted_desc_idx ON sessions (started_at DESC, inserted_at DESC);

CREATE INDEX sessions_thread_id_inserted_at_index ON sessions (thread_id, inserted_at DESC) WHERE (thread_id IS NOT NULL);

CREATE INDEX sessions_ticket_ref_index ON sessions (lower(ticket_ref)) WHERE (ticket_ref IS NOT NULL);

CREATE INDEX sessions_worker_active_or_stuck_idx ON sessions (ticket_ref) WHERE ((kind = 'worker') AND (ticket_ref IS NOT NULL) AND ((status <> 'ended') OR (end_reason IN ('crashed', 'hung', 'host_restarted', 'quota', 'login_expired'))));

CREATE INDEX sessions_worker_ended_at_idx ON sessions (ended_at) WHERE ((kind = 'worker') AND (status = 'ended'));

CREATE INDEX sessions_worker_ticket_inserted_idx ON sessions (ticket_ref, inserted_at DESC) WHERE ((kind = 'worker') AND (ticket_ref IS NOT NULL));

CREATE UNIQUE INDEX setting_heads_scope_index ON setting_heads (scope);

CREATE UNIQUE INDEX setting_revisions_id_scope_index ON setting_revisions (id, scope);

CREATE UNIQUE INDEX setting_revisions_scope_version_index ON setting_revisions (scope, version);

CREATE INDEX setup_claims_consumed_at_expires_at_index ON setup_claims (consumed_at, expires_at);

CREATE UNIQUE INDEX setup_claims_token_digest_index ON setup_claims (token_digest);

CREATE UNIQUE INDEX shared_docs_project_id_name_index ON shared_docs (project_id, name);

CREATE INDEX source_lists_project_id_index ON source_lists (project_id);

CREATE UNIQUE INDEX source_marks_project_id_key_index ON source_marks (project_id, key);

CREATE INDEX sources_gone_non_turn_idx ON sources (id) WHERE ((kind <> 'harness_turn') AND (gone_at IS NOT NULL));

CREATE UNIQUE INDEX sources_kind_locator_key_index ON sources (kind, locator_key);

CREATE INDEX sources_project_id_index ON sources (project_id);

CREATE INDEX sources_project_non_turn_idx ON sources (project_id, inserted_at, kind, locator_key) WHERE (kind <> 'harness_turn');

CREATE UNIQUE INDEX spaces_id_domain_index ON spaces (id, domain);

CREATE UNIQUE INDEX spaces_slug_index ON spaces (slug) WHERE (deleted_at IS NULL);

CREATE UNIQUE INDEX spaces_tint_index ON spaces (tint) WHERE (deleted_at IS NULL);

CREATE UNIQUE INDEX thread_group_members_agent_id_index ON thread_group_members (agent_id) WHERE (agent_id IS NOT NULL);

CREATE INDEX thread_group_members_group_id_inserted_at_index ON thread_group_members (group_id, inserted_at);

CREATE UNIQUE INDEX thread_group_members_peer_peer_key_index ON thread_group_members (peer, peer_key) WHERE (peer IS NOT NULL);

CREATE UNIQUE INDEX thread_group_members_thread_id_index ON thread_group_members (thread_id) WHERE (thread_id IS NOT NULL);

CREATE UNIQUE INDEX thread_group_members_ticket_ref_index ON thread_group_members (ticket_ref) WHERE (ticket_ref IS NOT NULL);

CREATE INDEX threads_agent_id_archived_at_index ON threads (agent_id, archived_at);

CREATE INDEX threads_open_agent_order_idx ON threads (agent_id, inserted_at, title) WHERE (archived_at IS NULL);

CREATE UNIQUE INDEX threads_project_id_agent_id_pm_topic_index ON threads (project_id, agent_id, pm_topic) WHERE (pm_topic IS NOT NULL);

CREATE INDEX "threads_project_id_archived_at_inserted_at_DESC_index" ON threads (project_id, archived_at, inserted_at DESC);

CREATE INDEX threads_standalone_index ON threads (archived_at, inserted_at DESC) WHERE (project_id IS NULL);

CREATE INDEX threads_worktree_index ON threads (worktree) WHERE (worktree IS NOT NULL);

CREATE UNIQUE INDEX truth_checks_hold_id_index ON truth_checks (hold_id);

CREATE INDEX truth_checks_session_id_index ON truth_checks (session_id);

CREATE INDEX truth_import_receipts_fact_id_index ON truth_import_receipts (fact_id);

CREATE UNIQUE INDEX truth_import_receipts_project_id_publisher_ref_index ON truth_import_receipts (project_id, publisher, ref);

CREATE UNIQUE INDEX truth_revisions_project_id_channel_index ON truth_revisions (project_id, channel);

CREATE UNIQUE INDEX turn_tools_session_id_index ON turn_tools (session_id);

CREATE UNIQUE INDEX turn_truth_refs_session_id_turn_seq_ref_channel_digest_index ON turn_truth_refs (session_id, turn_seq, ref, channel, digest);

CREATE INDEX turns_quota_ended_idx ON turns (ended_at) WHERE (stop_reason = 'quota');

CREATE INDEX turns_session_activity_idx ON turns (session_id, ended_at DESC, started_at DESC);

CREATE UNIQUE INDEX turns_session_id_seq_index ON turns (session_id, seq);

CREATE INDEX turns_started_at_session_idx ON turns (started_at, session_id);

CREATE INDEX turns_uncited_idx ON turns (session_id, inserted_at) WHERE (uncited = true);

CREATE INDEX uploads_project_id_index ON uploads (project_id);

CREATE UNIQUE INDEX uploads_source_id_index ON uploads (source_id);

CREATE UNIQUE INDEX users_single_owner_index ON users ((id IS NOT NULL));

CREATE UNIQUE INDEX users_tokens_context_token_index ON users_tokens (context, token);

CREATE INDEX users_tokens_user_id_index ON users_tokens (user_id);

CREATE UNIQUE INDEX watches_active_dedupe_index ON watches (target_type, target_id, dedupe_key) WHERE ((status = 'active') AND (dedupe_key IS NOT NULL));

CREATE INDEX watches_active_target_index ON watches (target_type, target_id) WHERE (status = 'active');

CREATE INDEX watches_budget_until_index ON watches (budget_until);

CREATE INDEX watches_live_order_idx ON watches (status, next_run_at, inserted_at) WHERE (status IN ('active', 'paused'));

CREATE INDEX watches_live_target_idx ON watches (target_type, target_id) WHERE (status IN ('active', 'paused'));

CREATE INDEX workers_active_project_idx ON workers (project_id, status) WHERE ((stopped_at IS NULL) AND (merged_at IS NULL));

CREATE INDEX workers_active_starter_idx ON workers (started_by_agent_id, status) WHERE ((stopped_at IS NULL) AND (merged_at IS NULL));

CREATE INDEX workers_session_id_index ON workers (session_id);

CREATE INDEX workers_status_queued_at_index ON workers (status, queued_at);

CREATE UNIQUE INDEX workers_ticket_key_id_index ON workers (ticket_key_id);

CREATE UNIQUE INDEX workers_ticket_ref_index ON workers (ticket_ref);

CREATE INDEX workers_worktree_index ON workers (worktree) WHERE (worktree IS NOT NULL);

-- The one row holds the change a transaction is writing, for the triggers.
CREATE TABLE "current_change" (
  "one" INTEGER PRIMARY KEY CHECK ("one" = 1),
  "change_id" TEXT
);

-- Starting rows.
INSERT INTO "current_change" VALUES (1, NULL);

INSERT INTO "changes" ("id", "actor_kind", "actor_id", "session_id", "turn_seq", "reason", "evidence_source_id", "undoes_change_id", "restores_ref", "redacted_fields", "unscreened_fields", "at") VALUES ('ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'system', 'look_seed', NULL, NULL, 'The seed look, from tokens.json v5', NULL, NULL, NULL, '[]', '[]', strftime('%Y-%m-%dT%H:%M:%f', 'now') || '001Z');

INSERT INTO "changes" ("id", "actor_kind", "actor_id", "session_id", "turn_seq", "reason", "evidence_source_id", "undoes_change_id", "restores_ref", "redacted_fields", "unscreened_fields", "at") VALUES ('b0db5402-7752-7a51-841d-e13dbaa18528', 'system', 'migrations', NULL, NULL, 'Recorded why replaced facts ended and indexed node aliases', NULL, NULL, NULL, '[]', '[]', strftime('%Y-%m-%dT%H:%M:%f', 'now') || '002Z');

INSERT INTO "changes" ("id", "actor_kind", "actor_id", "session_id", "turn_seq", "reason", "evidence_source_id", "undoes_change_id", "restores_ref", "redacted_fields", "unscreened_fields", "at") VALUES ('f3686323-1955-db7d-8a7c-303712711ec8', 'system', 'migrations', NULL, NULL, 'Marked blocked_by and part_of as never looping back', NULL, NULL, NULL, '[]', '[]', strftime('%Y-%m-%dT%H:%M:%f', 'now') || '003Z');

INSERT INTO "changes" ("id", "actor_kind", "actor_id", "session_id", "turn_seq", "reason", "evidence_source_id", "undoes_change_id", "restores_ref", "redacted_fields", "unscreened_fields", "at") VALUES ('c59d413e-f862-8430-2875-5aeeb35ca396', 'system', 'migrations', NULL, NULL, 'Backfilled domains and profile grants', NULL, NULL, NULL, '[]', '[]', strftime('%Y-%m-%dT%H:%M:%f', 'now') || '004Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('8cebdc11-e279-ad8b-3fba-f0650c6057cb', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'agent-1', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '005Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('b3398a41-264b-4717-b967-eb913e13d3d6', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'agent-2', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '006Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('6610df43-ede5-1b40-c02f-3ecb9e293376', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'agent-3', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '007Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('7e4ac285-1b30-9867-0427-251c86377d75', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'agent-4', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '008Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('bbe50de1-763e-6515-863c-13d0fa900807', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'agent-5', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '009Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('bbdbdb7f-6eea-53d8-7376-c36c1a63c86c', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'agent-6', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '010Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('4691d1ac-b9a9-53e4-b6b1-22a82fb5271b', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'agent-7', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '011Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('f6637994-24f6-1b91-6fe0-b2ca5a72f8c9', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'agent-8', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '012Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('325c2754-3eee-c3d1-175e-34e47d8ebb1a', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'agent-edge', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '013Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('5a20ca9b-ea22-fdfe-7864-1a98a6f709b4', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'agent-mark', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '014Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('3dfb5900-986f-cd87-4ec0-3635e081de4e', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'annotate', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '015Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('eedf9369-8a82-3b6a-15a5-f78a5431dc43', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'av-20', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '016Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('811ee236-544b-b774-eab5-d18bb3c51d0b', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'av-24', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '017Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('7114700d-2ecc-5cd1-a149-2a0754cabd1f', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'av-32', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '018Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('9b85758d-d635-29cd-ae28-9b771997ed60', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'av-40', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '019Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('82b42451-19d9-e72c-0e51-684df59540ab', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'av-56', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '020Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('d106a3b4-7779-0e61-bc8a-48b64dc4e00d', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'bubble', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '021Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('5d72e82b-2cb8-38fd-6ccc-c9960774c5c7', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'canvas', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '022Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('460d68c4-6f6b-acd0-3e6a-1f1046a3e124', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'chart-series-1', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '023Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('c8dc9e7d-2d8f-1215-7b28-a11a26342f11', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'chart-series-2', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '024Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('1ae849af-1208-dd94-1f36-0f70e649a058', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'chart-series-3', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '025Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('ea6ec1bd-3000-ec8a-d72e-e075da2021a2', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'chart-series-4', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '026Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('104cb705-0c4f-1b45-dff2-fa607b301d37', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'control', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '027Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('dcd7c392-cd8e-833e-4a03-9ad83b0ba249', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'control-sm', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '028Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('11a89725-2dc7-79a8-cf98-9690c7cf81e5', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'control-xs', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '029Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('dedd44fe-d423-aada-d438-1d88e3ca58ad', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'diff-add', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '030Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('987effa0-6d40-20bf-4360-7c850d8cbc87', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'diff-add-ink', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '031Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('51adeb7a-8e91-f0a4-6065-2f7d1cd5e4ea', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'diff-del', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '032Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('64a19ece-2ad2-1f5c-3195-e0906f0cf561', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'diff-del-ink', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '033Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('29c759db-ebe0-9904-a680-e6c72cac2a04', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'domain-personal', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '034Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('3791189b-b9fc-6c46-5e31-b7ec2e403c50', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'domain-work', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '035Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('fe89325c-b73f-cd0a-2277-5360296a7490', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'dur-blink', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '036Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('133464f8-48de-df05-6d97-2f96da7db388', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'dur-block-in', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '037Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('f39ffa8a-6731-ac88-43c2-25e36866efe0', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'dur-enter', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '038Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('22d3ee53-f704-3058-e754-e8e051a233a8', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'dur-fast', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '039Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('91de7823-1a47-1c9b-a75d-b0e6d2ee4f01', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'dur-flash', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '040Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('17497f40-2bab-ba93-7e04-989248084cef', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'dur-look', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '041Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('9faa75f0-59d7-6a6c-8e4f-8d6b1afbabbc', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'dur-press', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '042Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('6643b9fa-019e-36b2-af8d-a744abbe135b', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'dur-pulse', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '043Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('97c6988a-f46e-6156-51b9-ea381a546978', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'dur-quick', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '044Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('651bf1dd-912b-8858-c767-4bd3056baa33', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'dur-settle', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '045Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('b10825c8-ea2c-c27f-9826-249f77a73b94', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'dur-spin', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '046Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('f423e107-3bb0-1929-305a-c799bcd48bfa', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'ease-in', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '047Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('0d2a490d-0e88-d23c-3706-f1ecf1c547d8', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'ease-in-out', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '048Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('0f5e0ab4-61e3-3eff-af34-bb8d90483c6f', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'ease-out', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '049Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('2e526ed5-69c3-beca-45c3-8ca9928dc1b3', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'edge', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '050Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('92fc64da-cf7a-f75a-8bee-b687a90a9ec0', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'focus', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '051Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('dc0b0add-c4cd-dcdd-ddd0-bc3ca4bb0a34', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'font-mono', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '052Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('517804a0-b36d-7c55-1464-e1c1c35fd0af', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'font-sans', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '053Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('c79ced2d-d111-7167-bf1f-1e440ce9523f', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'fs-body', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '054Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('c5242072-17c8-5e9d-51ff-30cde8d3c97e', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'fs-caption', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '055Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('9da2c17f-18e0-b140-538b-a6f6e7f7bc3f', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'fs-code', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '056Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('af911ebe-5a77-8f0b-9af0-bbd95e5aa80a', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'fs-code-block', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '057Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('44158748-8b27-5ce1-8e07-a8d078d44630', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'fs-large', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '058Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('cb0ffafb-e02e-0998-24b7-2c85070b7203', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'fs-lead', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '059Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('b1b123ac-7540-f55b-863b-cb00dcd20da4', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'fs-meta', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '060Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('4d5f6822-6c0a-7092-8c75-cf706af09856', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'fs-prose', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '061Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('1c0cff3b-77ad-d2e6-1c1b-0e7f352a2fd4', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'fs-title', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '062Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('f4dfdfee-3861-61f3-4169-1cc4224b935a', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'gap-block', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '063Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('27b1ed92-ca5e-65ef-c860-3e68e2f8512b', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'gap-block-phone', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '064Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('d4507dc7-b539-76c2-dbf3-b76af035b78c', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'gap-head', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '065Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('d363ab74-871f-f7de-7409-00890759ac28', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'gap-head-after', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '066Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('6c901295-91e9-a3a2-e973-44cad7842b2b', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'gap-item', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '067Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('3897479b-c32a-ddd3-1d22-6dac2fac6a9e', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'gap-para', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '068Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('6e58573a-11b5-4289-7dd4-4bf3cb4a873f', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'gap-para-phone', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '069Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('a86fd9dd-af0d-d33c-f240-492edad2563e', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'gap-turn', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '070Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('4cc1ea26-90f7-3eca-6c13-72b4e7cf0ef7', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'gap-turn-phone', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '071Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('adeea9f3-82db-8c6e-870b-caae6040498e', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'glow-live', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '072Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('009721de-eb53-4713-cf04-ec4acd37a42f', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'glow-turn', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '073Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('8c7e8a6f-0b5d-911f-01d4-beffe6104996', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'graphite', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '074Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('4215ae89-0269-f9bc-6191-7734f91c31ea', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'harness-antigravity', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '075Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('ab394947-75a3-ca92-890f-01b5bd8af1b2', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'harness-claude', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '076Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('e03cd1a2-4821-a054-1d13-f98d584faaf5', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'harness-codex', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '077Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('f88ccdb4-04fc-eacb-1315-caba79906a39', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'harness-grok', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '078Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('f8617219-8499-fbac-928d-611ff9f1921e', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'hit', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '079Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('f8066d0c-a637-d63c-65d0-60e2b5a9a8b2', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'hover', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '080Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('0b8f4caf-a27a-27ae-200c-440d3000ad01', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'icon', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '081Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('77938e2d-7651-fc5f-ed90-b7dbe840cb9d', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'ink', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '082Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('153701ef-25dc-ce05-19fb-71552506a18c', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'ink-2', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '083Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('32c3e520-a79e-2e7d-c4c1-725d58ba0640', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'kind-artifact', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '084Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('a1a6d2d7-3717-8175-92dd-eb2a61beea1d', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'kind-decision', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '085Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('6aae38fe-4688-384c-404a-76c9c2419b63', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'kind-note', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '086Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('84841b0a-4770-5fc9-db83-9dc7555f1847', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'kind-person', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '087Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('decc4cc2-6f25-97b0-c112-e74b946f1881', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'kind-source', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '088Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('e690f5cd-caec-34a4-dfb0-ae4293ed882a', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'kind-ticket', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '089Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('88cdb8bf-48c7-6e00-483f-1eea133f3d4a', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'knob', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '090Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('56dcb238-0a2c-b210-3765-b243527e7a42', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'layout-bubble', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '091Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('de364a43-dfa3-3a4f-0620-986dca0431b7', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'layout-column', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '092Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('02403a9f-1a63-fd47-3ba3-06688958c0b0', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'layout-combobox', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '093Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('1f790386-aabf-94a6-4bf3-9e5cd0e72c99', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'layout-dialog', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '094Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('65614a07-7c32-0f88-7601-d2e0effd185f', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'layout-drawer', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '095Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('90dd393b-5977-7c4a-81b1-bc94ca58eb8d', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'layout-look-side', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '096Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('3508a6bf-69fc-639c-7586-b2436614422e', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'layout-narrow', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '097Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('a344db41-1194-aeeb-9c4f-5a150fea4035', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'layout-object', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '098Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('34b5c5bb-9cdf-0eb8-07e4-02545711b2d8', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'layout-page', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '099Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('915c4c34-67df-80c2-bad2-300860f27f42', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'layout-panel', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '100Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('c36e0e20-66db-ab3a-5dd4-df5464ace520', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'layout-phone', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '101Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('619e5752-f5ca-f3d8-e222-2d2146f46339', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'layout-pop', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '102Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('f6a9eb8d-14c0-3e48-41e5-1b65f56ddda2', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'layout-side', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '103Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('d11e55fd-2077-46bd-762c-6c3eece972b4', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'layout-side-compact', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '104Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('e0d42151-2e4e-6add-1476-fa719ae58e36', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'layout-timeline', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '105Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('b9fbefc8-7728-d2b1-fc43-f60afeb6b438', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'layout-tip', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '106Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('2989a86d-21be-276c-db31-ecb3ac453771', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'layout-toast', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '107Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('df850962-6f9e-b289-8f15-5692a0abd932', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'layout-wide', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '108Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('484c414c-f587-f772-9783-87adfef73843', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'lh-body', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '109Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('dc34fb98-a152-c393-3c56-99c2344a32ce', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'lh-body-sm', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '110Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('c4a8afa5-c8a8-415c-7b23-b670b42e3671', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'lh-caption', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '111Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('22d5a428-08ed-b854-ff15-524909d3e96d', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'lh-code-block', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '112Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('87cc370a-ac66-ff41-d9ec-fa0672f3f966', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'lh-flat', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '113Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('01f107af-0afe-61ad-86a6-307260db0f4b', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'lh-large', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '114Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('1d3cd438-d798-04fc-166e-0050a0cff502', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'lh-lead', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '115Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('784d026d-447a-53ad-7857-85ddde21fe70', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'lh-meta', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '116Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('7c2be73b-0fd6-33fb-78f6-74f552a4e263', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'lh-prose', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '117Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('6e1f4a54-f268-5b57-dc4a-731b6775b8fd', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'lh-prose-phone', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '118Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('5fffcd66-2594-9623-d4db-abde6de473e0', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'lh-text', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '119Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('9a4c9eea-ec0c-d98e-ccda-aa569e79b177', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'lh-title', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '120Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('72181f72-bb4b-058c-0c5a-b82a0cf97361', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'line', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '121Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('4807443e-4196-506b-1996-abe989ec5269', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'line-strong', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '122Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('cb7f4dc1-a24e-9fe6-f985-2b9d5192cca9', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'live', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '123Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('9247f58c-0b7a-ea09-8fc3-95a68a02e29a', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'live-ink', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '124Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('23512155-4de4-fcf3-d42e-4d1714fc04a3', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'live-wash', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '125Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('56768d03-90d7-566c-5322-06640b1e05e5', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'mark', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '126Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('e830b9b0-7dcb-e337-4c3c-3f905c076cdc', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'measure', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '127Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('da0d5d3a-54f1-6905-63e1-f190bfbbd361', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'mix-glass', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '128Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('b73771b4-4850-c32a-009f-8f4ff469c613', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'mix-person-fill', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '129Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('8119ed1e-cc60-8538-6df0-54528d785b3b', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'mix-person-ring', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '130Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('63bd1140-dc4c-73b4-2578-2a40f7771fda', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'mix-press', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '131Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('679cc314-713b-9040-cded-d5b8e1ac4a2b', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'mix-track', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '132Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('0d59a92d-ffd4-e97c-0ea4-324f3c287ea7', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'mix-trail', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '133Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('32e02587-7f7e-0b06-bb76-70c302f9bd08', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'on-bubble', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '134Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('ca9266be-a3fa-c10d-59d6-65fadba95f12', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'on-turn', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '135Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('a602ebd9-bbc5-a955-cb1f-56fe275b7cfc', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'radius-2xs', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '136Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('df35f73c-3828-e68b-61fa-6e9a02df3c21', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'radius-bubble', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '137Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('84f7e865-2b08-f78a-cbcf-3fef3a091679', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'radius-full', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '138Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('91951ab8-0345-1a5f-37de-23ea2b15e16c', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'radius-lg', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '139Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('f6027403-eaaf-c910-f548-bb8657e79c5a', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'radius-md', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '140Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('c525c37d-5171-021f-74a9-aad2cebe295b', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'radius-round', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '141Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('c40d36b5-a444-7caf-e669-387eb1d7a02e', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'radius-sheet', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '142Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('596570e3-174c-82f6-5e7d-87c32a75b1ca', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'radius-sm', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '143Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('d9b21ffd-9954-1698-efcb-6c5c9f54eb65', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'radius-tail', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '144Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('4f14993e-9910-8527-d7b0-0516f6ba5f21', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'radius-xl', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '145Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('115c4f77-776d-e11c-7f78-82355d2619f8', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'radius-xs', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '146Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('6b05292f-11c4-3038-48ae-63eb85208edb', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'raised', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '147Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('0f836fcd-2f88-22eb-902d-7d9a71f99b79', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'ref-fill', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '148Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('77fc939f-9423-842d-39d9-3767eb2a09b4', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'row', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '149Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('d93a8b29-7360-b468-b10e-a3a809a992b2', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'row-lg', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '150Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('160b4222-649b-d2b0-24b9-ac3f8872fd0a', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'safe-canvas', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '151Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('5d19e2a4-83f8-3a53-a832-7b8ed7acb340', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'safe-ink', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '152Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('3accde7b-e076-ed06-7df0-9f272648af6b', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'safe-on-turn', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '153Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('c74a7542-8e84-62d7-fe06-8beafcffca9b', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'safe-turn', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '154Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('056758e8-42d7-ee2e-925a-e8242a95e21a', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'safe-wash', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '155Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('ef073555-d748-e059-a9e7-43cc7c9756c2', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'safe-wash-hover', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '156Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('054e2ad6-1d8e-9383-c2f2-4ae582bb0e80', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'scrim', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '157Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('a884eff1-8273-a321-da0a-a77c9a5feda7', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'shadow-hairline', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '158Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('7701c19c-505a-d058-19db-8ee4faafa1b5', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'shadow-knob', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '159Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('4727aaf2-356d-d3d5-a8b0-1258dcfea46c', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'shadow-pop', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '160Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('c5861888-183f-3ecb-3caf-0b51ede6d035', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'shadow-raise', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '161Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('cbf42d6c-0544-d926-82a4-5c95d6640e8c', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'shadow-sheet', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '162Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('a0ab9948-6c65-ca4b-a06d-d0ef736ecc48', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'shadow-tip', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '163Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('61f0e638-a707-fc1c-0a63-05aa3a8e9b39', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'shadow-xs', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '164Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('73b4d843-d34b-0a0d-263e-f98fbd9230da', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'shelf', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '165Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('d52f718e-8249-a43c-3828-952fe290b034', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'sp-0_5', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '166Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('6334eb0a-f08d-5238-c7b0-14399746d9cc', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'sp-1', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '167Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('014ba847-cc6d-599c-8bfd-30d909f3db36', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'sp-10', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '168Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('30e5377b-f88a-8682-1e46-fa3699fe92ee', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'sp-11', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '169Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('6db134fa-3c90-7b27-c5fc-6144aefe215c', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'sp-12', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '170Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('65b42829-cb28-5248-e64f-f95c81b5f378', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'sp-14', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '171Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('4af92e51-1e99-56da-16bb-568e69a65948', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'sp-18', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '172Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('9bfff9e7-a81a-4f05-974d-1c15fc8f1ff3', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'sp-1_5', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '173Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('e46e1060-a250-af4e-6674-47f85f53cdd5', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'sp-2', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '174Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('32bb83a0-ce7b-083f-0f15-0b6006f774fd', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'sp-2_5', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '175Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('13733b16-8b24-70d6-9512-7f508df47842', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'sp-3', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '176Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('355ccb47-2813-fe7c-271a-d6c6012bae7d', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'sp-3_5', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '177Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('8049f4ca-08a0-71f6-abe2-b2c5bea7f1fe', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'sp-4', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '178Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('49abb360-088d-7c3c-eae1-d1f7f21cef77', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'sp-4_5', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '179Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('7f100a10-ae65-a4f4-ebd1-92b3751fda4f', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'sp-5', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '180Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('5c4fa2ed-d8b8-635f-63e2-d8efff6b3cf7', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'sp-6', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '181Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('85674d77-60ef-cf72-13c3-d087c4c7c637', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'sp-7', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '182Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('71eeabbe-b029-b2ee-8504-123d22a0b4ac', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'sp-8', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '183Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('637e6d3c-5121-6e6b-8736-f9f2675a616d', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'sp-9', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '184Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('25770b58-2ead-b506-739c-1eda29478ae1', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'space-1', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '185Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('79d72ccb-fcba-c374-3db7-bc3d34d8c349', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'space-2', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '186Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('24f1923f-d2a8-b2c6-0898-f0b402f193d3', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'space-3', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '187Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('b14a13c3-d56b-738a-f835-af6cf437c3e6', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'space-4', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '188Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('5b478931-ae9b-2f99-cff9-c87a7916e864', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'spacing', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '189Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('edad6456-eaa7-4945-ea43-fe9e3f4eea10', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'stuck', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '190Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('5232e248-f4cb-b5ff-6a84-e99dc4a55e3e', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'stuck-ink', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '191Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('7568e342-9ffa-0cbd-4542-a6651265800d', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'stuck-wash', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '192Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('6371773f-7007-dd59-a36e-1fca0b59e2bc', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'switch-edge', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '193Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('ba49a5e7-068a-3291-af38-0d182531a0df', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'switch-on', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '194Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('c3df3f15-bbf3-b61d-920c-ac25a123ae26', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'syn-comment', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '195Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('864f429e-9adf-24de-bc57-9e4b87053534', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'syn-func', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '196Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('f08161d2-6702-c74b-5705-60f28daf8f15', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'syn-keyword', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '197Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('59ec2c85-0f15-30d6-f6af-cbc1efe37113', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'syn-number', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '198Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('5cb00339-a307-fc4b-31bf-5a366df4aaa9', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'syn-string', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '199Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('8f5b305a-b0d1-145e-d9a4-6f7f7bb6c2f8', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'syn-type', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '200Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('91aa0aad-e48d-8506-6253-bd1bf087940e', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'tracking-snug', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '201Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('b56fb32c-9a01-3915-17a3-7a6a828cf681', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'tracking-tight', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '202Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('3b081d09-eb88-52bf-b23e-a88ef4f3fd77', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'tray', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '203Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('975ddbb8-113b-31e9-d3f6-2e11018106a9', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'turn', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '204Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('c975e740-bbfa-f4f0-5fd7-92c2f31c000c', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'turn-flash', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '205Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('a3505717-45f5-74b9-f032-05eb59adb49b', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'turn-ink', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '206Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('7857a5f8-edd5-cb5d-17f1-97b66a53ee53', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'turn-wash', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '207Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('c1b181c3-af88-44f2-a968-cfad1c18b743', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'weight-bold', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '208Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('a3b82613-03b1-dc6f-aab1-14e2ce6d2ab6', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'weight-medium', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '209Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('c9ffd4fb-29ef-5319-d404-7c5cfc386170', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'weight-regular', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '210Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('491105b7-c362-6a1a-8a22-f342733cf5fc', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'weight-semibold', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '211Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('95996818-16a8-1277-5c5b-40e6484aa5a2', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_tokens', 'well', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '212Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('7e30f7e6-2268-0cb2-26a9-1f292e013e20', 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'look_versions', '7a2a06cc-761e-72d1-0357-4a85e971d670', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '213Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('854f43ba-58e7-e5e6-f0db-c146f2eeae49', 'c59d413e-f862-8430-2875-5aeeb35ca396', 'domains', '2cc43414-8be6-700b-8d7f-d6688887c3dd', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '214Z');

INSERT INTO "change_rows" ("id", "change_id", "table_name", "row_id", "op", "old", "project_id", "at") VALUES ('954a451e-a457-7cc2-816c-686526745bbe', 'c59d413e-f862-8430-2875-5aeeb35ca396', 'domains', 'ca333599-15bd-0405-ee87-bf9c75046a11', 'INSERT', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '215Z');

INSERT INTO "domains" ("id", "slug", "name") VALUES ('2cc43414-8be6-700b-8d7f-d6688887c3dd', 'work', 'Work');

INSERT INTO "domains" ("id", "slug", "name") VALUES ('ca333599-15bd-0405-ee87-bf9c75046a11', 'personal', 'Personal');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('tracking-snug', 'type', 'Tracking', 'dimension', 'Headings and titles', NULL, NULL, '-.012em', '-0.1em', '0.1em');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('tracking-tight', 'type', 'Tracking', 'dimension', 'Page titles and big values', NULL, NULL, '-.022em', '-0.1em', '0.1em');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('fs-code', 'type', 'Sizes', 'dimension', 'Code inside a sentence, relative to it', NULL, NULL, '.88em', '0.6em', '1.6em');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('mix-press', 'color', 'Mixes', 'number', 'How far a filled button''s color shifts on hover', NULL, NULL, '88%', '0%', '100%');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('mix-track', 'color', 'Mixes', 'number', 'How much ink tints the theme switch track', NULL, NULL, '6%', '0%', '100%');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('mix-person-ring', 'color', 'Mixes', 'number', 'How much of the person tint colors the ring around a person''s initials', NULL, NULL, '55%', '0%', '100%');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('mix-person-fill', 'color', 'Mixes', 'number', 'How much of the person tint fills the circle behind a person''s initials', NULL, NULL, '16%', '0%', '100%');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('mix-glass', 'color', 'Mixes', 'number', 'How solid the canvas is under sticky bars and the tab bar', NULL, NULL, '92%', '0%', '100%');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('mix-trail', 'color', 'Mixes', 'number', 'How strong the tail of the running ring is', NULL, NULL, '18%', '0%', '100%');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('weight-regular', 'type', 'Weights', 'number', 'Body text', NULL, NULL, '400', '100', '1000');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('weight-bold', 'type', 'Weights', 'number', 'Page titles, counts, big values', NULL, NULL, '740', '100', '1000');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('weight-medium', 'type', 'Weights', 'number', 'Secondary names, roles, quiet labels', NULL, NULL, '520', '100', '1000');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('weight-semibold', 'type', 'Weights', 'number', 'Titles, buttons, labels', NULL, NULL, '640', '100', '1000');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('spacing', 'space', 'Space', 'dimension', 'The base step. Every space step is a multiple of it', NULL, NULL, '4px', '1px', '12px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('layout-phone', 'space', 'Layout', 'dimension', 'A widget''s frame at phone width', NULL, NULL, '390px', '160px', '1600px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('layout-drawer', 'space', 'Layout', 'dimension', 'Context drawer width', NULL, NULL, '360px', '160px', '1600px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('layout-dialog', 'space', 'Layout', 'dimension', 'Dialogs and the palette, max', NULL, NULL, '560px', '160px', '1600px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('layout-object', 'space', 'Layout', 'dimension', 'Live objects and inline panels, max, wider than the measure', NULL, NULL, '768px', '160px', '1600px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('layout-look-side', 'space', 'Layout', 'dimension', 'Look history column', NULL, NULL, '380px', '160px', '1600px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('layout-pop', 'space', 'Layout', 'dimension', 'Menus and popovers', NULL, NULL, '344px', '160px', '1600px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('layout-page', 'space', 'Layout', 'dimension', 'Pages, max', NULL, NULL, '1200px', '160px', '1600px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('layout-panel', 'space', 'Layout', 'dimension', 'Popovers that hold a definition list or a picker, such as Session info', NULL, NULL, '420px', '160px', '1600px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('layout-wide', 'space', 'Layout', 'dimension', 'The Look page, max', NULL, NULL, '1240px', '160px', '1600px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('layout-timeline', 'space', 'Layout', 'dimension', 'The project timeline, max', NULL, NULL, '860px', '160px', '1600px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('layout-combobox', 'space', 'Layout', 'dimension', 'The slash menu and pickers, tallest before they scroll', NULL, NULL, '320px', '160px', '1600px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('layout-column', 'space', 'Layout', 'dimension', 'Thread column, max', NULL, NULL, '960px', '160px', '1600px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('layout-side-compact', 'space', 'Layout', 'dimension', 'Thread list width from 761 to 1023 px', NULL, NULL, '256px', '160px', '1600px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('layout-side', 'space', 'Layout', 'dimension', 'Thread list width', NULL, NULL, '296px', '160px', '1600px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('layout-toast', 'space', 'Layout', 'dimension', 'Toasts, max', NULL, NULL, '540px', '160px', '1600px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('layout-tip', 'space', 'Layout', 'dimension', 'Tooltips, max', NULL, NULL, '280px', '160px', '1600px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('layout-narrow', 'space', 'Layout', 'dimension', 'Workers and Instances, max', NULL, NULL, '840px', '160px', '1600px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('layout-bubble', 'space', 'Layout', 'dimension', 'Your messages, max', NULL, NULL, '520px', '160px', '1600px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('gap-head', 'space', 'Rhythm', 'dimension', 'Above a heading in a reply', NULL, NULL, '28px', '0px', '160px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('gap-turn', 'space', 'Rhythm', 'dimension', 'Above each of your messages on the desk', NULL, NULL, '40px', '0px', '160px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('gap-turn-phone', 'space', 'Rhythm', 'dimension', 'Above each of your messages on the phone', NULL, NULL, '32px', '0px', '160px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('gap-head-after', 'space', 'Rhythm', 'dimension', 'Below a heading, and below an agent''s name', NULL, NULL, '8px', '0px', '160px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('gap-block', 'space', 'Rhythm', 'dimension', 'Between a reply and its work, an object or a divider, and above an agent''s name, on the desk', NULL, NULL, '20px', '0px', '160px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('gap-block-phone', 'space', 'Rhythm', 'dimension', 'Between a reply and its work, an object or a divider, on the phone', NULL, NULL, '16px', '0px', '160px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('gap-item', 'space', 'Rhythm', 'dimension', 'Between list items in a reply', NULL, NULL, '8px', '0px', '160px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('gap-para', 'space', 'Rhythm', 'dimension', 'Between paragraphs on the desk', NULL, NULL, '14px', '0px', '160px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('gap-para-phone', 'space', 'Rhythm', 'dimension', 'Between paragraphs on the phone', NULL, NULL, '12px', '0px', '160px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('sp-2_5', 'space', 'Space', 'dimension', '10px at the base step', NULL, NULL, 'calc(var(--o-spacing) * 2.5)', '0px', '160px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('sp-3', 'space', 'Space', 'dimension', '12px at the base step', NULL, NULL, 'calc(var(--o-spacing) * 3)', '0px', '160px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('sp-3_5', 'space', 'Space', 'dimension', '14px at the base step', NULL, NULL, 'calc(var(--o-spacing) * 3.5)', '0px', '160px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('sp-4', 'space', 'Space', 'dimension', '16px at the base step', NULL, NULL, 'calc(var(--o-spacing) * 4)', '0px', '160px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('sp-4_5', 'space', 'Space', 'dimension', '18px at the base step', NULL, NULL, 'calc(var(--o-spacing) * 4.5)', '0px', '160px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('sp-5', 'space', 'Space', 'dimension', '20px at the base step', NULL, NULL, 'calc(var(--o-spacing) * 5)', '0px', '160px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('sp-6', 'space', 'Space', 'dimension', '24px at the base step', NULL, NULL, 'calc(var(--o-spacing) * 6)', '0px', '160px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('sp-7', 'space', 'Space', 'dimension', '28px at the base step', NULL, NULL, 'calc(var(--o-spacing) * 7)', '0px', '160px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('sp-0_5', 'space', 'Space', 'dimension', '2px at the base step', NULL, NULL, 'calc(var(--o-spacing) * 0.5)', '0px', '160px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('sp-8', 'space', 'Space', 'dimension', '32px at the base step', NULL, NULL, 'calc(var(--o-spacing) * 8)', '0px', '160px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('sp-9', 'space', 'Space', 'dimension', '36px at the base step', NULL, NULL, 'calc(var(--o-spacing) * 9)', '0px', '160px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('sp-10', 'space', 'Space', 'dimension', '40px at the base step', NULL, NULL, 'calc(var(--o-spacing) * 10)', '0px', '160px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('sp-11', 'space', 'Space', 'dimension', '44px at the base step', NULL, NULL, 'calc(var(--o-spacing) * 11)', '0px', '160px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('sp-12', 'space', 'Space', 'dimension', '48px at the base step', NULL, NULL, 'calc(var(--o-spacing) * 12)', '0px', '160px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('sp-1', 'space', 'Space', 'dimension', '4px at the base step', NULL, NULL, 'calc(var(--o-spacing) * 1)', '0px', '160px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('sp-14', 'space', 'Space', 'dimension', '56px at the base step', NULL, NULL, 'calc(var(--o-spacing) * 14)', '0px', '160px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('sp-1_5', 'space', 'Space', 'dimension', '6px at the base step', NULL, NULL, 'calc(var(--o-spacing) * 1.5)', '0px', '160px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('sp-18', 'space', 'Space', 'dimension', '72px at the base step', NULL, NULL, 'calc(var(--o-spacing) * 18)', '0px', '160px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('sp-2', 'space', 'Space', 'dimension', '8px at the base step', NULL, NULL, 'calc(var(--o-spacing) * 2)', '0px', '160px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('lh-text', 'type', 'Line heights', 'number', 'Default reading rhythm', NULL, NULL, '1.5625', '0.8', '3');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('lh-flat', 'type', 'Line heights', 'number', 'Pills and buttons', NULL, NULL, '1', '0.8', '3');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('fs-prose', 'type', 'Sizes', 'dimension', 'An agent''s replies and your messages in a thread', NULL, NULL, '17px', '9px', '48px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('fs-code-block', 'type', 'Sizes', 'dimension', 'Code blocks in a thread', NULL, NULL, '14px', '9px', '48px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('fs-lead', 'type', 'Sizes', 'dimension', 'Fact statements, section headings', NULL, NULL, '20px', '9px', '48px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('fs-caption', 'type', 'Sizes', 'dimension', 'Lamps, times, chips, tab labels', NULL, NULL, '12px', '9px', '48px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('fs-meta', 'type', 'Sizes', 'dimension', 'Meta lines, section labels, secondary rows, buttons', NULL, NULL, '14px', '9px', '48px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('fs-large', 'type', 'Sizes', 'dimension', 'Page titles', NULL, NULL, '32px', '9px', '48px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('fs-body', 'type', 'Sizes', 'dimension', 'Row titles, object titles, fields, the phone body', NULL, NULL, '16px', '9px', '48px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('fs-title', 'type', 'Sizes', 'dimension', 'The two dates in a conflict', NULL, NULL, '24px', '9px', '48px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('radius-round', 'space', 'Radius', 'dimension', 'Circles', NULL, NULL, '50%', '0%', '50%');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('measure', 'space', 'Layout', 'dimension', 'Longest line of text, about 100 characters', NULL, NULL, '44em', '20em', '60em');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('lh-prose', 'type', 'Line heights', 'dimension', 'An agent''s replies on the desk', NULL, NULL, '27px', '10px', '64px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('lh-prose-phone', 'type', 'Line heights', 'dimension', 'An agent''s replies on the phone, and your messages', NULL, NULL, '26px', '10px', '64px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('lh-caption', 'type', 'Line heights', 'dimension', 'Captions and tab labels', NULL, NULL, '16px', '10px', '64px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('lh-code-block', 'type', 'Line heights', 'dimension', 'Code blocks in a thread', NULL, NULL, '21px', '10px', '64px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('lh-title', 'type', 'Line heights', 'dimension', 'Conflict dates', NULL, NULL, '30px', '10px', '64px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('lh-lead', 'type', 'Line heights', 'dimension', 'Lead statements, the phone body', NULL, NULL, '26px', '10px', '64px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('lh-body', 'type', 'Line heights', 'dimension', 'Messages', NULL, NULL, '24px', '10px', '64px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('lh-meta', 'type', 'Line heights', 'dimension', 'Meta lines', NULL, NULL, '19px', '10px', '64px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('lh-large', 'type', 'Line heights', 'dimension', 'Page titles', NULL, NULL, '38px', '10px', '64px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('lh-body-sm', 'type', 'Line heights', 'dimension', 'Rows and excerpts', NULL, NULL, '22px', '10px', '64px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('av-32', 'space', 'Sizes', 'dimension', 'Agent icon beside messages', NULL, NULL, '32px', '12px', '96px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('av-24', 'space', 'Sizes', 'dimension', 'Agent icon in quoted reports and tabs', NULL, NULL, '24px', '12px', '96px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('av-20', 'space', 'Sizes', 'dimension', 'Agent icon in rows and chips', NULL, NULL, '20px', '12px', '96px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('av-40', 'space', 'Sizes', 'dimension', 'Agent icon in thread rows and headers', NULL, NULL, '40px', '12px', '96px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('av-56', 'space', 'Sizes', 'dimension', 'Agent icon on its definition page', NULL, NULL, '56px', '12px', '96px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('control', 'space', 'Sizes', 'dimension', 'Buttons and icon buttons', NULL, NULL, '36px', '16px', '96px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('control-xs', 'space', 'Sizes', 'dimension', 'Extra small buttons', NULL, NULL, '28px', '16px', '96px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('row', 'space', 'Sizes', 'dimension', 'Rows: receipts, toggles, drawer sections', NULL, NULL, '46px', '16px', '96px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('control-sm', 'space', 'Sizes', 'dimension', 'Small buttons, fact chips', NULL, NULL, '32px', '16px', '96px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('hit', 'space', 'Sizes', 'dimension', 'The smallest tap target on the phone', NULL, NULL, '44px', '16px', '96px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('row-lg', 'space', 'Sizes', 'dimension', 'Thread rows and palette inputs', NULL, NULL, '58px', '16px', '96px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('radius-md', 'space', 'Radius', 'dimension', 'Buttons and rows', NULL, NULL, '10px', '0px', '999px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('radius-xl', 'space', 'Radius', 'dimension', 'Cards, popovers, dialogs', NULL, NULL, '16px', '0px', '999px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('radius-sm', 'space', 'Radius', 'dimension', 'Chips, slots, lamps, small buttons', NULL, NULL, '8px', '0px', '999px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('radius-xs', 'space', 'Radius', 'dimension', 'Code, tags, kbd', NULL, NULL, '5px', '0px', '999px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('radius-lg', 'space', 'Radius', 'dimension', 'Objects, panels, fields', NULL, NULL, '14px', '0px', '999px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('radius-sheet', 'space', 'Radius', 'dimension', 'Phone sheets', NULL, NULL, '22px', '0px', '999px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('radius-full', 'space', 'Radius', 'dimension', 'Pills', NULL, NULL, '999px', '0px', '999px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('radius-tail', 'space', 'Radius', 'dimension', 'The tail corner of your messages', NULL, NULL, '6px', '0px', '999px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('radius-2xs', 'space', 'Radius', 'dimension', 'Tiny glyph corners', NULL, NULL, '2px', '0px', '999px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('radius-bubble', 'space', 'Radius', 'dimension', 'Your messages', NULL, NULL, '19px', '0px', '999px');

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('chart-series-1', 'color', 'Charts', 'color', 'Chart series 1', 'oklch(0.47 0.13 245)', 'oklch(0.66 0.12 245)', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('chart-series-2', 'color', 'Charts', 'color', 'Chart series 2', 'oklch(0.47 0.09 195)', 'oklch(0.66 0.10 195)', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('chart-series-3', 'color', 'Charts', 'color', 'Chart series 3', 'oklch(0.47 0.13 305)', 'oklch(0.66 0.13 305)', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('chart-series-4', 'color', 'Charts', 'color', 'Chart series 4', 'oklch(0.47 0.10 90)', 'oklch(0.66 0.12 90)', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('diff-add', 'color', 'Diff', 'color', 'Added lines in a diff', '#E3F2F1', 'rgba(94, 200, 196, .14)', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('diff-del', 'color', 'Diff', 'color', 'Removed lines in a diff', '#F8EAF2', 'rgba(222, 120, 176, .15)', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('diff-add-ink', 'color', 'Diff', 'color', 'The + and added counts in a diff', '#0E615C', '#8ED9D3', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('diff-del-ink', 'color', 'Diff', 'color', 'The - and removed counts in a diff', '#963B6C', '#EDA9CC', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('space-1', 'color', 'Domains', 'color', 'The first space tint, a space''s monogram in the focus strip and its tag', 'oklch(0.42 0.08 165)', 'oklch(0.86 0.08 165)', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('space-4', 'color', 'Domains', 'color', 'The fourth space tint, a space''s monogram in the focus strip and its tag', 'oklch(0.42 0.08 115)', 'oklch(0.86 0.09 115)', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('domain-personal', 'color', 'Domains', 'color', 'The personal domain''s tint on profile and domain tags', 'oklch(0.42 0.1 300)', 'oklch(0.86 0.07 300)', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('space-2', 'color', 'Domains', 'color', 'The second space tint, a space''s monogram in the focus strip and its tag', 'oklch(0.42 0.09 55)', 'oklch(0.86 0.08 60)', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('space-3', 'color', 'Domains', 'color', 'The third space tint, a space''s monogram in the focus strip and its tag', 'oklch(0.42 0.11 355)', 'oklch(0.86 0.07 355)', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('domain-work', 'color', 'Domains', 'color', 'The work domain''s tint on profile and domain tags', 'oklch(0.42 0.07 230)', 'oklch(0.86 0.06 230)', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('font-mono', 'type', 'Families', 'font_family', 'Paths, the prompt and token names only', NULL, NULL, 'ui-monospace, "SF Mono", Menlo, Consolas, monospace', NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('font-sans', 'type', 'Families', 'font_family', 'The one family. Hierarchy comes from size and weight', NULL, NULL, 'system-ui, -apple-system, "SF Pro Text", "Segoe UI", Roboto, "Helvetica Neue", sans-serif', NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('harness-antigravity', 'color', 'Harnesses', 'color', 'Antigravity''s mark and name', 'oklch(0.39 0.12 262)', 'oklch(0.88 0.06 255)', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('harness-claude', 'color', 'Harnesses', 'color', 'Claude''s mark and name', 'oklch(0.39 0.08 80)', 'oklch(0.89 0.09 85)', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('harness-codex', 'color', 'Harnesses', 'color', 'Codex''s mark and name', 'oklch(0.39 0.07 180)', 'oklch(0.9 0.075 180)', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('harness-grok', 'color', 'Harnesses', 'color', 'Grok''s mark and name', 'oklch(0.39 0.11 338)', 'oklch(0.88 0.07 340)', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('switch-edge', 'color', 'Ink', 'color', 'A switch''s outline, and its knob when off', '#7A7A80', '#8C857E', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('switch-on', 'color', 'Ink', 'color', 'A switch''s track when on', 'oklch(0.52 0.15 255)', 'oklch(0.58 0.13 255)', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('ink-2', 'color', 'Ink', 'color', 'Body text one step down', '#34343A', '#DCD6CE', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('mark', 'color', 'Ink', 'color', 'Drawn marks on kind glyphs and unreviewed dashes', '#5C5C63', '#A8A29B', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('focus', 'color', 'Ink', 'color', 'Keyboard focus ring. Neutral, so orange stays your turn.', '#141416', '#F3EFEA', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('icon', 'color', 'Ink', 'color', 'Line icons', '#6B6B72', '#A49E97', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('annotate', 'color', 'Ink', 'color', 'Pen marks you draw on a widget snapshot, on a canvas halo', '#D1127A', '#FF5CAE', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('graphite', 'color', 'Ink', 'color', 'Secondary text and meta', '#5C5C63', '#A8A29B', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('knob', 'color', 'Ink', 'color', 'Switch knob', '#FFFFFF', '#EDE8E2', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('ink', 'color', 'Ink', 'color', 'Text and primary icons', '#141416', '#F3EFEA', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('on-bubble', 'color', 'Ink', 'color', 'Text on your messages', '#141416', '#F3EFEA', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('bubble', 'color', 'Ink', 'color', 'Your own messages', '#ECEAE6', '#3D3833', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('safe-canvas', 'color', 'Safe', 'color', 'Text on safe-ink, and the face of Undo and Restore', '#FFFFFF', '#1D1C1B', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('safe-on-turn', 'color', 'Safe', 'color', 'Text on safe-turn', '#1B0E05', '#1C1008', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('safe-wash', 'color', 'Safe', 'color', 'The Undo button inside a toast', 'rgba(255, 255, 255, .16)', 'rgba(29, 28, 27, .14)', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('safe-wash-hover', 'color', 'Safe', 'color', 'The Undo button inside a toast, on hover', 'rgba(255, 255, 255, .26)', 'rgba(29, 28, 27, .24)', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('safe-turn', 'color', 'Safe', 'color', 'The fill of an irreversible call: Allow once, Approve, Thumbs up', '#FF6A13', '#FF8A3D', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('safe-ink', 'color', 'Safe', 'color', 'Toasts, the Undo and Restore buttons, and the recovery banner', '#141416', '#F3EFEA', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('shadow-raise', 'color', 'Shadows', 'shadow', 'Irreversible sign-offs, the only raised objects', '0 1px 2px rgba(20, 20, 22, .05), 0 8px 22px -12px rgba(20, 20, 22, .22)', 'inset 0 1px 0 rgba(255, 246, 236, .06), 0 12px 28px -14px rgba(0, 0, 0, .8)', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('shadow-pop', 'color', 'Shadows', 'shadow', 'Menus, the palette, popovers', '0 14px 36px -10px rgba(20, 20, 22, .24), 0 2px 6px rgba(20, 20, 22, .07)', '0 18px 44px -10px rgba(0, 0, 0, .62), 0 0 0 1px rgba(255, 246, 236, .05)', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('shadow-sheet', 'color', 'Shadows', 'shadow', 'Phone sheets', '0 -10px 40px rgba(20, 20, 22, .16)', '0 -12px 44px rgba(0, 0, 0, .55)', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('glow-live', 'color', 'Shadows', 'shadow', 'Running dots glow at night', 'none', '0 0 8px rgba(61, 214, 140, .9)', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('shadow-xs', 'color', 'Shadows', 'shadow', 'Selected rows, segments, fields', '0 1px 2px rgba(20, 20, 22, .05)', '0 1px 2px rgba(0, 0, 0, .35)', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('shadow-knob', 'color', 'Shadows', 'shadow', 'Switch knob', '0 1px 3px rgba(0, 0, 0, .25)', '0 1px 3px rgba(0, 0, 0, .5)', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('shadow-tip', 'color', 'Shadows', 'shadow', 'Tooltips and toasts', '0 4px 14px rgba(20, 20, 22, .18)', '0 4px 14px rgba(0, 0, 0, .5)', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('shadow-hairline', 'color', 'Shadows', 'shadow', 'Top light on raised surfaces at night', 'none', 'inset 0 1px 0 rgba(255, 246, 236, .045)', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('glow-turn', 'color', 'Shadows', 'shadow', 'Your-turn lamps glow at night', 'none', '0 0 16px -3px rgba(255, 138, 61, .6)', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('live-ink', 'color', 'Signals', 'color', 'Running as text', '#0E7A3D', '#63E3A5', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('live-wash', 'color', 'Signals', 'color', 'Running lamp fill', '#E6F5EC', 'rgba(61, 214, 140, .13)', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('live', 'color', 'Signals', 'color', 'Running', '#12A150', '#3DD68C', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('stuck-ink', 'color', 'Signals', 'color', 'Stuck as text', '#C21F2A', '#FF8F86', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('stuck-wash', 'color', 'Signals', 'color', 'Stuck lamp fill', '#FDECEC', 'rgba(255, 107, 97, .14)', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('stuck', 'color', 'Signals', 'color', 'Stuck or crashed', '#E5383B', '#FF6B61', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('on-turn', 'color', 'Signals', 'color', 'Text on your-turn fills', '#1B0E05', '#1C1008', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('turn-flash', 'color', 'Signals', 'color', 'The glow on a line that just changed', '#FFD9BF', 'rgba(255, 138, 61, .32)', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('turn-ink', 'color', 'Signals', 'color', 'Your turn as text', '#B54200', '#FFA466', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('turn', 'color', 'Signals', 'color', 'Your turn. Only for what waits on you', '#FF6A13', '#FF8A3D', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('turn-wash', 'color', 'Signals', 'color', 'Your-turn tint behind notices', '#FFF0E6', 'rgba(255, 138, 61, .13)', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('ref-fill', 'color', 'Surfaces', 'color', 'Behind a file or an id an agent names in its reply, which you can tap', 'rgba(20, 20, 22, .05)', 'rgba(255, 246, 236, .07)', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('scrim', 'color', 'Surfaces', 'color', 'Behind sheets and dialogs', 'rgba(20, 20, 22, .34)', 'rgba(0, 0, 0, .52)', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('edge', 'color', 'Surfaces', 'color', 'Borders on fields, selects, checkboxes and quiet buttons', '#84848A', '#827D77', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('line-strong', 'color', 'Surfaces', 'color', 'Dividers, dashed empty states, radio cards and the border of raised objects', '#D2D2CD', '#4C4742', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('well', 'color', 'Surfaces', 'color', 'Drafts, code, quiet fills', '#F0F0ED', '#33302C', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('line', 'color', 'Surfaces', 'color', 'Hairlines between rows', '#E3E3DF', '#3A3632', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('hover', 'color', 'Surfaces', 'color', 'Hover wash on rows and buttons', 'rgba(20, 20, 22, .05)', 'rgba(255, 246, 236, .06)', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('raised', 'color', 'Surfaces', 'color', 'Objects and cards that come forward', '#FFFFFF', '#282522', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('tray', 'color', 'Surfaces', 'color', 'The strip along the top of an object', '#F7F7F5', '#2E2A27', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('canvas', 'color', 'Surfaces', 'color', 'The thread, pages and object bodies', '#FFFFFF', '#1F1D1B', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('shelf', 'color', 'Surfaces', 'color', 'Thread list, drawer, insets. One step behind the canvas', '#F4F4F2', '#171615', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('syn-comment', 'color', 'Syntax', 'color', 'Comments in code', '#5D5C64', '#B1AAB5', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('syn-func', 'color', 'Syntax', 'color', 'Function names and deleted lines in code', '#853454', '#F0ABC9', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('syn-keyword', 'color', 'Syntax', 'color', 'Keywords and operators in code', '#653194', '#DAB3FA', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('syn-number', 'color', 'Syntax', 'color', 'Numbers and literals in code', '#8A4218', '#F1B189', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('syn-string', 'color', 'Syntax', 'color', 'Strings and added lines in code', '#17603D', '#A3DBA9', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('syn-type', 'color', 'Syntax', 'color', 'Types, tag names and attributes in code', '#155471', '#96CFEA', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('agent-edge', 'agents', NULL, 'color', 'A hairline that keeps light icons crisp', 'rgba(20, 20, 22, .10)', 'rgba(0, 0, 0, .25)', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('dur-look', 'motion', NULL, 'duration', 'A look change easing over every page', NULL, NULL, '700ms', NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('dur-press', 'motion', NULL, 'duration', 'A pressed button scaling down', NULL, NULL, '100ms', NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('dur-block-in', 'motion', NULL, 'duration', 'A reply''s new paragraphs and list items fading in as they arrive', NULL, NULL, '600ms', NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('kind-artifact', 'kinds', NULL, 'color', 'Artifact. Hexagon', 'oklch(0.64 0.11 88)', 'oklch(0.81 0.10 88)', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('ease-in-out', 'motion', NULL, 'cubic_bezier', 'Breathing and blinking', NULL, NULL, 'cubic-bezier(.45, 0, .55, 1)', NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('dur-quick', 'motion', NULL, 'duration', 'Chevrons, switches, popovers and toasts leaving', NULL, NULL, '200ms', NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('dur-settle', 'motion', NULL, 'duration', 'Counts rolling and lamps popping', NULL, NULL, '480ms', NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('kind-decision', 'kinds', NULL, 'color', 'Decision. Diamond', 'oklch(0.57 0.09 190)', 'oklch(0.77 0.08 190)', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('agent-2', 'agents', NULL, 'color', 'Deep cyan', 'oklch(0.47 0.082 212)', 'oklch(0.64 0.11 212)', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('agent-6', 'agents', NULL, 'color', 'Deep navy', 'oklch(0.47 0.12 262)', 'oklch(0.66 0.1 262)', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('agent-1', 'agents', NULL, 'color', 'Deep ochre', 'oklch(0.47 0.098 80)', 'oklch(0.64 0.11 80)', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('agent-5', 'agents', NULL, 'color', 'Deep rose', 'oklch(0.47 0.12 350)', 'oklch(0.64 0.11 350)', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('dur-fast', 'motion', NULL, 'duration', 'Hover colors and borders', NULL, NULL, '150ms', NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('agent-3', 'agents', NULL, 'color', 'Light olive', 'oklch(0.66 0.12 118)', 'oklch(0.84 0.135 118)', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('agent-8', 'agents', NULL, 'color', 'Light steel', 'oklch(0.66 0.12 235)', 'oklch(0.82 0.106 235)', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('agent-4', 'agents', NULL, 'color', 'Light teal', 'oklch(0.66 0.114 190)', 'oklch(0.83 0.12 190)', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('agent-7', 'agents', NULL, 'color', 'Light violet', 'oklch(0.66 0.12 305)', 'oklch(0.82 0.11 305)', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('dur-pulse', 'motion', NULL, 'duration', 'Live dots breathing and running bars', NULL, NULL, '1800ms', NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('kind-note', 'kinds', NULL, 'color', 'Note. Capsule', 'oklch(0.56 0.09 340)', 'oklch(0.75 0.08 340)', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('kind-person', 'kinds', NULL, 'color', 'Person. Circle', 'oklch(0.56 0.12 295)', 'oklch(0.75 0.10 295)', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('dur-enter', 'motion', NULL, 'duration', 'Sheets, toasts and rows arriving, the theme switch', NULL, NULL, '320ms', NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('kind-source', 'kinds', NULL, 'color', 'Source: meeting, Slack, Jira, bw, archive, upload. Triangle', 'oklch(0.58 0.10 118)', 'oklch(0.77 0.09 118)', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('dur-flash', 'motion', NULL, 'duration', 'The glow on a line that just changed', NULL, NULL, '1500ms', NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('agent-mark', 'agents', NULL, 'color', 'The inner facet that repeats the silhouette, light by day and dark at night', 'rgba(255, 255, 255, .34)', 'rgba(20, 18, 16, .30)', NULL, NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('dur-spin', 'motion', NULL, 'duration', 'The running ring', NULL, NULL, '2400ms', NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('dur-blink', 'motion', NULL, 'duration', 'The typing dots and the caret', NULL, NULL, '1100ms', NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('ease-out', 'motion', NULL, 'cubic_bezier', 'Things arriving and moving into place', NULL, NULL, 'cubic-bezier(.2, .7, .2, 1)', NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('ease-in', 'motion', NULL, 'cubic_bezier', 'Things leaving', NULL, NULL, 'cubic-bezier(.4, 0, 1, 1)', NULL, NULL);

INSERT INTO "look_tokens" ("name", "group", "sub", "type", "use", "light", "dark", "value", "min", "max") VALUES ('kind-ticket', 'kinds', NULL, 'color', 'Ticket, bw or Jira. Square', 'oklch(0.55 0.11 255)', 'oklch(0.73 0.10 255)', NULL, NULL, NULL);

INSERT INTO "look_versions" ("id", "n", "change_id", "who", "what", "ask", "via", "diff", "undoes", "restores", "inserted_at", "revision") VALUES ('7a2a06cc-761e-72d1-0357-4a85e971d670', 1, 'ca7a879a-3bc0-8012-d42e-6f9ffd87f006', 'system:look_seed', 'The seed look, from tokens.json v5', NULL, 'seed', '[]', NULL, NULL, strftime('%Y-%m-%dT%H:%M:%f', 'now') || '426Z', 0);
