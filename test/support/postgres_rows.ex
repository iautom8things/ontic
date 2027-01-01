defmodule Ontic.PostgresRows do
  @moduledoc """
  Made-up rows for every table of a migrated Postgres, for the import test. Each
  table gets a full row, with a value that is hard to copy in each column, and a
  bare one, with as little as the table takes. The columns, keys and allowed words
  come from the catalog, so a new table needs no edit here unless it has a check
  that `fits/2` must meet.
  """

  @words "Ünï 'q' \"d\" \\ 🙂\n\t123 %_"
  @json %{
    "" => nil,
    "b" => [1, -1.5, 1.0, true, "123", "null", [], %{}],
    "a longer key" => %{"é" => @words, "big" => 9_223_372_036_854_775_807, "over" => 2 ** 70},
    "at" => "2026-12-25T01:02:03.5"
  }

  @doc "Fills every table over `postgres`, a connection of a superuser."
  def fill!(postgres) do
    query!(postgres, "SET session_replication_role = replica")
    tables = tables(postgres)

    for {table, columns} <- tables, n <- 1..2, fits = fits(table, n) do
      row = for c <- columns, into: %{}, do: {c.name, value(c, n)}
      insert!(postgres, table, Map.merge(row, fits))
    end

    query!(postgres, "SET session_replication_role = DEFAULT")
  end

  # What a check, a unique index or a key asks for beyond the catalog's own
  # words, or nil for no such row.
  defp fits("domains", _n), do: nil

  defp fits("bw_ticket_keys", n),
    do: %{"instance_id" => id("instances", n), "ticket_id" => "t#{n}", "worker_ref" => "w#{n}"}

  defp fits(table, 2)
       when table in ["users", "house_model", "image_gen", "node_merge_rejections"], do: nil

  defp fits("devices", _n), do: %{"user_id" => id("users", 1)}
  defp fits("eval_answers", 1), do: %{"graded_by" => "owner"}
  defp fits("fact_derivations", n), do: %{"premise_fact_id" => id("facts", 3 - n)}
  defp fits("facts", 1), do: %{"object_node_id" => nil, "qualifiers" => @json}
  defp fits("facts", 2), do: %{"object_node_id" => id("nodes", 1), "qualifiers" => %{}}

  defp fits("look_preset_revisions", n),
    do: %{"id" => id("look_preset_revisions", n), "n" => 10 + n, "diff" => [@json, %{}]}

  defp fits("look_tokens", _n), do: %{"light" => nil, "dark" => nil, "value" => "4px"}
  defp fits("look_versions", n), do: %{"n" => 10 + n, "diff" => [@json, %{}]}

  defp fits("node_merge_rejections", 1) do
    [a, b] = Enum.sort([id("nodes", 1), id("nodes", 2)])
    %{"node_a_id" => a, "node_b_id" => b}
  end

  defp fits("oban_jobs", 2), do: %{"queue" => "default", "worker" => "W", "max_attempts" => 3}
  defp fits("pr_watches", _n), do: %{"wake_on" => ["checks", "merged"]}
  defp fits("profile_grants", _n), do: %{"domain_id" => domain()}
  defp fits("projects", _n), do: %{"domain" => "work"}
  defp fits("scribe_proposals", 2), do: %{"excerpt" => "é"}

  defp fits(table, 1) when table in ["setting_heads", "setting_revisions"],
    do: %{"scope" => id("projects", 1)}

  defp fits(table, 2) when table in ["setting_heads", "setting_revisions"],
    do: %{"scope" => "workspace"}

  defp fits("setup_claims", _n), do: %{"expires_at" => "2026-12-26T00:00:00.1"}
  defp fits("spaces", 1), do: %{"slug" => "one", "label" => "É", "mark" => "🙂é"}
  defp fits("spaces", 2), do: %{"slug" => "two", "label" => "2", "mark" => "2"}

  defp fits("thread_group_members", 1),
    do: %{"thread_id" => nil, "ticket_ref" => nil, "peer" => nil, "peer_key" => nil}

  defp fits("thread_group_members", 2), do: %{"peer" => "p", "peer_key" => "k"}
  defp fits("thread_groups", 2), do: %{"name" => "2"}
  defp fits("users_tokens", _n), do: %{"user_id" => id("users", 1)}

  defp fits("watches", 2),
    do: %{
      "label" => "2",
      "kind" => "interval",
      "interval_seconds" => 60,
      "max_interval_seconds" => 60
    }

  defp fits("watches", 1), do: %{"interval_seconds" => nil, "max_interval_seconds" => 60}

  defp fits("workers", n),
    do: %{
      "ticket_ref" => "w#{n}",
      "ticket_id" => "t#{n}",
      "ticket_key_id" => id("bw_ticket_keys", n)
    }

  defp fits(_table, _n), do: %{}

  # The work domain, which the migrations make.
  defp domain, do: :md5 |> :crypto.hash("ontic.domain.work") |> Ecto.UUID.load!()

  @doc "The id of row `n` that `fill!/1` gives `table`."
  def id(table, n), do: :md5 |> :crypto.hash("#{table} #{n}") |> Ecto.UUID.load!()

  @doc "Inserts a row given by column, with JSON for each value."
  def insert!(postgres, table, row) do
    names = row |> Map.keys() |> Enum.map_join(", ", &~s("#{&1}"))

    sql =
      ~s|INSERT INTO "#{table}" (#{names}) SELECT #{names} FROM jsonb_populate_record(NULL::"#{table}", $1)|

    Postgrex.query!(postgres, sql, [row])
    :ok
  end

  defp query!(postgres, sql), do: Postgrex.query!(postgres, sql, []).rows

  defp tables(postgres) do
    rows =
      query!(postgres, """
      SELECT c.relname, a.attname, format_type(a.atttypid, NULL), a.attnotnull, a.atthasdef,
        (SELECT k.confrelid::regclass::text FROM pg_constraint k
         WHERE k.conrelid = c.oid AND k.contype = 'f' AND a.attnum = ANY (k.conkey)
         ORDER BY array_length(k.conkey, 1) LIMIT 1),
        (SELECT substring(string_agg(pg_get_constraintdef(k.oid), ' ') FROM '''([^'']+)''') FROM pg_constraint k
         WHERE k.conrelid = c.oid AND k.contype = 'c' AND k.conkey = ARRAY[a.attnum]),
        EXISTS (SELECT 1 FROM pg_index i WHERE i.indrelid = c.oid AND i.indisunique AND a.attnum = ANY (i.indkey))
      FROM pg_class c JOIN pg_attribute a ON a.attrelid = c.oid
      WHERE c.relnamespace = 'public'::regnamespace AND c.relkind = 'r' AND a.attnum > 0
        AND NOT a.attisdropped AND a.attgenerated = '' AND c.relname <> 'schema_migrations'
      ORDER BY c.relname, a.attnum
      """)

    keys = [:table, :name, :type, :required?, :default?, :parent, :word, :unique?]

    rows
    |> Enum.map(&(keys |> Enum.zip(&1) |> Map.new()))
    |> Enum.group_by(& &1.table)
    |> Enum.sort()
  end

  defp value(%{required?: false}, 2), do: nil
  defp value(%{name: "id", type: "uuid"} = c, n), do: id(c.table, n)
  defp value(%{parent: parent, type: "text"}, n) when parent != nil, do: "#{@words} #{n}"
  defp value(%{parent: parent}, n) when parent != nil, do: id(parent, n)
  defp value(%{word: word}, _n) when word != nil, do: word
  defp value(%{type: "uuid"} = c, n), do: id(c.table <> c.name, n)
  defp value(%{type: "boolean"}, n), do: n == 1
  defp value(%{type: "bigint"}, n), do: 9_007_199_254_740_993 + n
  defp value(%{type: "integer"}, n), do: n
  defp value(%{type: "bytea"}, n), do: "\\x" <> String.duplicate("00ff2#{n}0a", 8)
  defp value(%{type: "double precision"}, 1), do: 0.1 + 0.2
  defp value(%{type: "double precision"}, 2), do: 20.0
  defp value(%{type: "date"}, n), do: Date.new!(2027, n, 1)
  defp value(%{type: "timestamp" <> _}, 1), do: "2026-12-25T01:02:03.000040"
  defp value(%{type: "timestamp" <> _}, 2), do: "2026-12-25T00:00:00"
  defp value(%{type: "jsonb"}, 1), do: @json
  defp value(%{type: "jsonb"}, 2), do: %{}
  defp value(%{type: "jsonb[]"}, 1), do: [@json, nil, %{}]
  defp value(%{type: "uuid[]"} = c, 1), do: [id(c.table, 1), id(c.table, 2)]
  defp value(%{type: "text[]"}, 1), do: [@words, "", nil, "{a,b}", "NULL"]

  defp value(%{type: type, unique?: unique?}, n) when type in ["text", "character varying"] do
    cond do
      unique? -> "#{@words} #{n}"
      n == 1 -> @words
      true -> ""
    end
  end

  defp value(%{type: type}, 2) when type in ["jsonb[]", "uuid[]", "text[]"], do: []
  defp value(%{type: "oban_job_state"}, 1), do: "executing"
  defp value(%{type: "oban_job_state"}, 2), do: "scheduled"
end
