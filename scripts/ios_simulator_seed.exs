# Idempotent rich QA fixture seeder for an isolated ONTIC_LANE dev database.
#
# Run through scripts/ios_simulator.sh server-start --seed (or server-seed).
# Never run against production; refuses to run without ONTIC_LANE set.

lane = System.get_env("ONTIC_LANE")
root = System.get_env("ONTIC_LANE_ROOT")

unless is_binary(lane) and lane != "" and is_binary(root) and root != "" do
  raise "ios_simulator_seed.exs requires ONTIC_LANE and ONTIC_LANE_ROOT (use bin/ontic-lane)"
end

Logger.configure(level: :warning)
import Ecto.Query

alias Ontic.{
  Accounts,
  Agents,
  Attachments,
  Domains,
  Holds,
  Ledger,
  Ontology,
  Paths,
  Projects,
  Repo,
  Threads
}

alias Ontic.Harness.History.Claude, as: ClaudeHistory
alias Ontic.Runtime.Gate.Call
alias Ontic.Sessions.{Session, Turn}
alias Ontic.Workers.Worker

Ontic.Ontology.Seeds.run!()

# Ensure sample work and personal profiles exist so Settings, pickers, and agents work cleanly.
for {pair, domain} <- [
      {{:claude, "personal"}, :personal},
      {{:claude, "work"}, :work},
      {{:codex, "personal"}, :personal},
      {{:codex, "work"}, :work}
    ] do
  {:ok, _} = Domains.ensure_profile_domain({:system, :seeds}, pair, domain)
end

# Owner account for local Safari sign-in (generated per lane unless provided in env).
email = System.get_env("ONTIC_QA_EMAIL") || "owner@example.com"

unless Accounts.owner() do
  pass =
    System.get_env("ONTIC_QA_PASS") ||
      Base.url_encode64(:crypto.strong_rand_bytes(15), padding: false)

  {:ok, _owner} = Accounts.create_owner(%{email: email, password: pass})
  login_file = Path.join(root, "qa-login.txt")
  File.write!(login_file, "email=#{email}\npass=#{pass}\n")
  File.chmod!(login_file, 0o600)
end

# Extra projects across Work and Personal domains so lists, pickers, and filters are realistic.
ensure_project = fn slug, attrs ->
  case Repo.get_by(Ontic.Projects.Project, slug: slug) do
    nil ->
      {:ok, project} = Projects.create(:owner, Map.put(attrs, :slug, slug))
      project

    project ->
      project
  end
end

triage = ensure_project.("triage", %{name: "Triage", domain: :work, kind: :unit})
_harbor = ensure_project.("harbor-ops", %{name: "Harbor Ops", domain: :work, kind: :unit})
_garden = ensure_project.("home-garden", %{name: "Home Garden", domain: :personal, kind: :unit})

# Seed a simple valid colored PNG (320x200) for real image tap/pinch/double-tap/drag/close testing.
make_png = fn width, height ->
  raw =
    for y <- 0..(height - 1), into: <<>> do
      row =
        for x <- 0..(width - 1), into: <<>> do
          band = div(y, 40)
          stripe = rem(div(x, 40) + band, 2)

          case {band, stripe} do
            {0, _} -> <<34, 92, 138>>
            {1, 0} -> <<230, 118, 42>>
            {1, 1} -> <<245, 166, 91>>
            {2, 0} -> <<39, 135, 102>>
            {2, 1} -> <<72, 174, 136>>
            {3, 0} -> <<116, 86, 168>>
            {3, 1} -> <<154, 126, 201>>
            _ -> <<46, 52, 64>>
          end
        end

      <<0, row::binary>>
    end

  chunk = fn type, data ->
    crc = :erlang.crc32([type, data])
    <<byte_size(data)::32, type::binary-size(4), data::binary, crc::32>>
  end

  ihdr = <<width::32, height::32, 8, 2, 0, 0, 0>>

  <<137, 80, 78, 71, 13, 10, 26, 10>> <>
    chunk.("IHDR", ihdr) <>
    chunk.("IDAT", :zlib.compress(raw)) <>
    chunk.("IEND", <<>>)
end

# Create lane-local sample files and artifacts.
sample_dir = Path.join(root, "qa-fixtures")
File.mkdir_p!(sample_dir)

sample_png_path = Path.join(sample_dir, "harbor-chart.png")
sample_png = make_png.(320, 200)
File.write!(sample_png_path, sample_png)

sample_md_path = Path.join(sample_dir, "release-notes.md")

File.write!(
  sample_md_path,
  """
  # Harbor Release Notes

  Summary of changes tested on mobile Safari:

  - Fixed bottom safe-area inset handling on landscape viewports.
  - Added full-width horizontal scroll containers for wide Markdown tables.
  - Kept long code blocks folded by default with Show all and Copy controls.
  """
)

sample_html_path = Path.join(sample_dir, "latency-report.html")

File.write!(
  sample_html_path,
  """
  <!doctype html>
  <html lang="en">
  <head>
    <meta charset="utf-8" />
    <meta name="viewport" content="width=device-width, initial-scale=1" />
    <title>Poller Latency Report</title>
    <style>
      :root { color-scheme: light dark; }
      body { margin: 0; padding: 24px; font: 16px/1.5 -apple-system, system-ui, sans-serif; background: light-dark(#fff, #14161b); color: light-dark(#1a1d24, #eef1f6); }
      .grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(140px, 1fr)); gap: 12px; margin: 16px 0; }
      .card { border: 1px solid light-dark(#d8dce5, #2f3542); border-radius: 10px; padding: 14px; }
      .card b { display: block; font-size: 26px; }
      .row { padding: 10px 0; border-bottom: 1px solid light-dark(#e6e9f0, #262b36); }
    </style>
  </head>
  <body>
    <h1>Poller Latency Report</h1>
    <div class="grid">
      <div class="card"><span>p50</span><b>18 ms</b></div>
      <div class="card"><span>p95</span><b>64 ms</b></div>
      <div class="card"><span>p99</span><b>142 ms</b></div>
    </div>
    #{Enum.map_join(1..30, "\n", &"<div class=\"row\">Checkpoint #{&1}: worker queue drained cleanly in #{12 + rem(&1 * 7, 45)} ms.</div>")}
  </body>
  </html>
  """
)

ensure_artifact = fn name, props, domain ->
  existing =
    Repo.one(
      from n in Ontology.Node,
        where: n.kind_key == "artifact" and n.name == ^name and is_nil(n.retired_at),
        limit: 1
    )

  unless existing do
    {:ok, _} =
      Ontology.create_node(:owner, %{
        kind: "artifact",
        name: name,
        props: props,
        domain: domain,
        project_id: triage.id
      })
  end
end

ensure_artifact.(
  "Poller Latency Report",
  %{
    "path" => sample_html_path,
    "summary" => "Interactive latency breakdown across 30 checkpoints."
  },
  :work
)

ensure_artifact.(
  "Harbor Release Notes",
  %{"path" => sample_md_path, "summary" => "Markdown notes for the mobile Safari checklist."},
  :work
)

ensure_artifact.(
  "Harbor Chart Preview",
  %{
    "path" => sample_png_path,
    "summary" => "Sample striped chart image for lightbox zoom tests."
  },
  :personal
)

# Seed a decision fact on triage so the project Memory tab has content.
existing_fact_node =
  Repo.one(
    from n in Ontology.Node,
      where:
        n.kind_key == "decision" and n.name == "Mobile Safari QA schedule" and
          n.project_id == ^triage.id,
      limit: 1
  )

unless existing_fact_node do
  {:ok, node} =
    Ontology.create_node(:owner, %{
      kind: :decision,
      name: "Mobile Safari QA schedule",
      project_id: triage.id
    })

  {:ok, _} =
    Ontology.assert(:owner, %{
      subject_id: node.id,
      predicate: "status",
      value: "Run full portrait and landscape walkthrough before every mobile UI release",
      project_id: triage.id,
      valid_from: DateTime.utc_now()
    })
end

# Ensure starter chat agents (chief-of-staff + triage-pm) exist on an isolated dev lane.
ensure_agent = fn slug, attrs ->
  case Agents.get(slug) do
    nil ->
      {:ok, %{agent: agent}} = Agents.create(:owner, Map.put(attrs, :slug, slug))
      agent

    agent ->
      agent
  end
end

_chief =
  ensure_agent.("chief-of-staff", %{
    name: "Chief of Staff",
    kind: :chat,
    harness: :claude,
    profile: "personal",
    model: "sonnet",
    permission: :ask,
    instructions: "Help coordinate projects, decisions, and daily reviews."
  })

pm =
  ensure_agent.("triage-pm", %{
    name: "Triage PM",
    kind: :chat,
    project_id: triage.id,
    harness: :claude,
    profile: "work",
    model: "sonnet",
    permission: :ask,
    instructions: "Lead the Triage project for mobile Safari QA."
  })

if is_nil(triage.lead_agent_id) do
  {:ok, _} =
    Ledger.transact(:owner, "Assign triage lead agent", fn _ ->
      triage |> Ecto.Changeset.change(lead_agent_id: pm.id) |> Repo.update()
    end)
end

pm_version = Agents.current_version(pm)

existing_session =
  Repo.one(
    from s in Session,
      where: s.agent_id == ^pm.id and s.title == "Mobile Safari QA Fixture",
      limit: 1
  )

session =
  existing_session ||
    (
      uploads = Paths.project_dir(Paths.roots(), :uploads, triage.slug)
      File.mkdir_p!(uploads)
      review_file = Path.join(uploads, "safari-review.md")
      File.write!(review_file, "# Safari Review\n\nAll safe-area and keyboard checks go here.\n")

      long_code =
        "\n\n```elixir\n" <>
          Enum.map_join(1..75, "\n", fn i ->
            "  def check_step_#{i}(viewport), do: {:ok, %{step: #{i}, width: viewport.width, safe_bottom: viewport.inset_bottom}}"
          end) <>
          "\n```"

      wide_table = """

      | Route | Portrait 402px | Landscape 874px | Keyboard Open | Dark Mode | Notes |
      | --- | --- | --- | --- | --- | --- |
      | `/threads` | Check safe areas | Check rail vs phone-side | Search input | Catppuccin | Verify zero sideways overflow |
      | `/chat/triage-pm` | 52px header | Dynamic Island insets | 3+ lines typing | High contrast | Check return-to-live pill |
      | `/workers` | Flat rows | Filter wrapping | New worker sheet | Status lamps | Check running/waiting/stuck |
      | `/updates` | Update banner | Toolbar clearance | N/A | Badge contrast | Verify mobile update button |
      """

      widget_html = """
      <main style="padding:16px;font-family:-apple-system,system-ui,sans-serif;display:grid;gap:12px">
        <h1 style="margin:0;font-size:20px">Scrollable Mobile Widget</h1>
        <p style="margin:0;opacity:0.8">Scroll all the way down, type into the input, and confirm the full-screen Close button stays reachable.</p>
        <label style="display:grid;gap:6px">
          <span>Widget note</span>
          <input id="widget-note" type="text" placeholder="Type inside widget" style="font-size:16px;padding:10px;border-radius:8px;border:1px solid #888" />
        </label>
        #{Enum.map_join(1..28, "\n", &"<section style=\"padding:12px;border:1px solid rgba(128,128,128,0.3);border-radius:8px\"><strong>Section #{&1}</strong><p style=\"margin:6px 0 0\">Checkpoint row #{&1} to verify inner scrolling inside a full-screen mobile widget without trapping the Close button.</p></section>")}
      </main>
      """

      prompt_rec = fn text, at ->
        %{
          "type" => "user",
          "uuid" => Ecto.UUID.generate(),
          "timestamp" => at,
          "message" => %{"role" => "user", "content" => text}
        }
      end

      said_rec = fn id, text, at ->
        %{
          "type" => "assistant",
          "uuid" => Ecto.UUID.generate(),
          "timestamp" => at,
          "message" => %{
            "id" => id,
            "role" => "assistant",
            "content" => [%{"type" => "text", "text" => text}]
          }
        }
      end

      tool_rec = fn id, call_id, name, input, at ->
        %{
          "type" => "assistant",
          "uuid" => Ecto.UUID.generate(),
          "timestamp" => at,
          "message" => %{
            "id" => id,
            "role" => "assistant",
            "content" => [
              %{"type" => "thinking", "thinking" => "Inspecting layout metrics for #{name}."},
              %{"type" => "tool_use", "id" => call_id, "name" => name, "input" => input}
            ]
          }
        }
      end

      result_rec = fn call_id, output, at ->
        %{
          "type" => "user",
          "uuid" => Ecto.UUID.generate(),
          "timestamp" => at,
          "message" => %{
            "role" => "user",
            "content" => [
              %{"type" => "tool_result", "tool_use_id" => call_id, "content" => output}
            ]
          }
        }
      end

      base_time = DateTime.add(DateTime.utc_now(), -3600, :second)

      records =
        for n <- 1..12 do
          at = DateTime.add(base_time, n * 180, :second) |> DateTime.to_iso8601()

          extra =
            case n do
              4 ->
                long_code

              7 ->
                wide_table

              10 ->
                "\n\nAttached chart image and [Safari review notes](file://#{review_file}). Also check the [Triage project](/projects/triage) and commit `a1b2c3d`."

              12 ->
                "\n\nHere is the latest summary after 12 turns. Tap the widget marker or open the Workbench sheet to inspect the decision cards, command ask, and scrollable HTML widget."

              _ ->
                ""
            end

          turn_records = [
            prompt_rec.(
              "Walkthrough checkpoint #{n}: verify scrolling, typography, and touch targets.",
              at
            ),
            tool_rec.(
              "tool-#{n}",
              "call-#{n}",
              "Read",
              %{"file_path" => "lib/ontic_web/components/surfaces.ex"},
              at
            ),
            result_rec.("call-#{n}", "Read 120 lines cleanly for checkpoint #{n}.", at)
          ]

          widget_records =
            if n == 11 do
              [
                tool_rec.(
                  "widget-msg",
                  "call-widget-1",
                  "mcp__ontic__thread_show_part",
                  %{
                    "kind" => "html",
                    "spec" => %{"title" => "Scrollable Mobile Widget", "html" => widget_html}
                  },
                  at
                ),
                result_rec.(
                  "call-widget-1",
                  Jason.encode!(%{part_ref: "p-0000000000000099", source: nil}),
                  at
                )
              ]
            else
              []
            end

          turn_records ++
            widget_records ++
            [
              said_rec.(
                "msg-#{n}",
                "Checkpoint #{n} complete. The layout stays readable across light and dark looks, and long paragraphs wrap cleanly without pushing past the 402 px viewport edge." <>
                  extra,
                at
              )
            ]
        end
        |> List.flatten()

      transcript_home = Path.join(root, "qa-transcripts")
      harness_session_id = Ecto.UUID.generate()

      transcript_path =
        Path.join([
          transcript_home,
          "projects",
          ClaudeHistory.project_dir("/tmp/ontic-qa"),
          harness_session_id <> ".jsonl"
        ])

      File.mkdir_p!(Path.dirname(transcript_path))
      File.write!(transcript_path, Enum.map_join(records, "", &(Jason.encode!(&1) <> "\n")))

      pointer = %{
        "harness" => "claude",
        "home" => transcript_home,
        "id" => harness_session_id,
        "store" => transcript_path
      }

      {:ok, {_change, inserted}} =
        Ledger.transact(:owner, "Seed mobile Safari QA session", fn _ ->
          Repo.insert(%Session{
            agent_id: pm.id,
            agent_version_id: pm_version.id,
            kind: :chat,
            harness: :claude,
            profile: "work",
            domain: :work,
            project_id: triage.id,
            title: "Mobile Safari QA Fixture",
            model: "sonnet",
            status: :idle,
            last_seq: 12,
            harness_session_id: harness_session_id,
            pointer: pointer,
            cwd: root,
            started_at: base_time
          })
        end)

      inserted
    )

has_inbox = Repo.exists?(from r in Ontic.Runtime.Inbox.Row, where: r.session_id == ^session.id)

unless has_inbox do
  {:ok, image} = Attachments.put(Attachments.scope(session), sample_png, "harbor-chart.png")
  at10 = DateTime.add(session.started_at, 10 * 180, :second)

  Repo.insert!(%Turn{
    session_id: session.id,
    seq: 10,
    by: :owner,
    project_id: triage.id,
    started_at: at10,
    ended_at: at10
  })

  Repo.insert!(%Ontic.Runtime.Inbox.Row{
    session_id: session.id,
    message_id: Ecto.UUID.generate(),
    by: :owner,
    delivered_at: at10,
    attachments: %{"images" => [image]}
  })
end

has_decisions =
  Repo.exists?(
    from h in Ontic.Holds.Hold,
      where: h.session_id == ^session.id and h.kind == :decision_ask
  )

row_ctx = %{agent_id: pm.id, session_id: session.id, project_id: triage.id, turn: 12}

unless has_decisions do
  {:ok, _} =
    Holds.open_decision_ask(row_ctx, %{
      topic: "Ship the mobile safe-area and toolbar fixes today?",
      question: """
      Should we ship the first batch of iPhone 16 Pro Mobile Safari fixes before starting the standalone PWA pass?

      1. Safe areas in portrait and landscape so Dynamic Island never clips fixed headers, sheets, or controls.
      2. Overscroll containment so pulling at the top of a thread never triggers accidental Safari pull-to-refresh or pulls the sticky header down.
      3. Composer keyboard placement so typing three or more lines in portrait and landscape keeps the last thread message readable and leaves zero dead gap on dismiss.

      Look closely at the question area above these buttons on a small phone screen to make sure you can read all three items before scrolling or tapping a choice.
      """,
      impact:
        "Shipping batch 1 immediately removes the highest-pain Safari glitches while keeping each PR focused and easy to review.",
      recommendation: "Ship batch 1 now",
      options: [
        %{
          "label" => "Ship batch 1 now",
          "summary" => "Open focused PRs for shell, keyboard, and sheets first."
        },
        %{
          "label" => "Wait for PWA pass",
          "summary" => "Bundle Safari browser and standalone home-screen fixes together."
        },
        %{
          "label" => "Split shell only",
          "summary" => "Land safe areas and overscroll first, then keyboard separately."
        }
      ]
    })

  {:ok, _} =
    Holds.open_decision_ask(row_ctx, %{
      topic: "Confirm test fixture loaded",
      question:
        "Tap Got it after checking a compact one-button card inside the mobile Workbench sheet.",
      options: [%{"label" => "Got it"}]
    })
end

has_ask =
  Repo.exists?(
    from h in Ontic.Holds.Hold,
      where: h.session_id == ^session.id and h.kind == :ask
  )

unless has_ask do
  call = %Call{
    tool: "Bash",
    tool_use_id: "qa-ask-1",
    command: "git status -sb && mix format --check-formatted",
    input: %{
      "command" => "git status -sb && mix format --check-formatted",
      "description" => "Check clean working tree and formatting"
    },
    cwd: root
  }

  {:ok, _} =
    Holds.open_ask(row_ctx, call, "qa-req-1", ["allow_once", "allow_session", "deny"], nil, nil)
end

unless Repo.exists?(from t in Ontic.Threads.Thread, where: t.title == "Standalone Safari Notes") do
  {:ok, _} = Threads.create_standalone(%{title: "Standalone Safari Notes"})
end

worker_specs = [
  {"qa-101", "Audit landscape safe areas", :running, :working, nil},
  {"qa-102", "Verify keyboard dismiss gap", :waiting, :working, nil},
  {"qa-103", "Inspect full-screen widget close", :ended, :working, :crashed}
]

for {ref, title, sess_status, stage, end_reason} <- worker_specs do
  unless Repo.exists?(from w in Worker, where: w.ticket_ref == ^ref) do
    {:ok, {_change, ws}} =
      Ledger.transact(:owner, "Seed QA worker session #{ref}", fn _ ->
        Repo.insert(%Session{
          agent_id: pm.id,
          agent_version_id: pm_version.id,
          kind: :worker,
          harness: :claude,
          profile: "work",
          domain: :work,
          project_id: triage.id,
          ticket_ref: ref,
          title: title,
          model: "sonnet",
          status: sess_status,
          end_reason: end_reason,
          ended_at: if(sess_status == :ended, do: DateTime.utc_now()),
          cwd: root,
          started_at: DateTime.add(DateTime.utc_now(), -600, :second)
        })
      end)

    {:ok, {_change, _w}} =
      Ledger.transact(:owner, "Seed QA worker #{ref}", fn _ ->
        Repo.insert(%Worker{
          ticket_ref: ref,
          title: title,
          project_id: triage.id,
          board: root,
          repo: root,
          harness: :claude,
          model: "sonnet",
          profile: "work",
          permission: :ask,
          status: :started,
          started_by_agent_id: pm.id,
          started_by_session_id: session.id,
          started_at: DateTime.add(DateTime.utc_now(), -600, :second),
          session_id: ws.id,
          stage: stage
        })
      end)
  end
end

IO.puts("SEEDED_OK email=#{email} thread=/chat/#{pm.slug}")
