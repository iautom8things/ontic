defmodule OnticWeb.UxqTurn do
  @moduledoc """
  The ux-quiet repro's three Triage PM turns as test data
  (ontic.web.threads.req.runs): turn 1 asks where the poller incident
  stands and runs 14 tool calls across four messages (MCP calls with JSON
  results, Bash with long commands and a failed kubectl, Read, Grep,
  WebFetch, Glob) before a markdown reply with a heading, a list, a
  7-column table, a JSON fence, long URLs, opaque tokens and fact markers;
  turn 2 drafts a Slack message (a draft hold) and records a fact; turn 3
  asks to push a branch and waits on the owner.

  `messages/2` is what Claude's storage gives (`history/1`'s shape, with
  each call's start and end), `raw_events/3` what Claude's module hands
  the session (raw input and output), and `events/3` what the session
  broadcasts after `Ontic.Runtime.Session.Core` turns them into words.
  `codex_messages/1` and `agy_messages/1` are turn 1 as Codex's and
  Antigravity's stores give it.
  """

  alias Ontic.Runtime.Session.Core

  @repo "/Users/example/dev/work/crm-sync"

  @doc "The fact refs the reply cites, in order: bold, list item, table cell."
  def refs, do: ["f-3b8n1rd", "f-7k2q9mx", "f-5h1c3wz"]

  @doc "A ref the reply holds only inside inline code."
  def code_ref, do: "f-9p4r2qq"

  @doc "The ref of the fact turn 2 records."
  def fact_ref, do: "f-8d2v5"

  @doc "Turn `n`'s prompt."
  def prompt(n \\ 1), do: Enum.at(turns(), n - 1).prompt

  @doc "The reply's markdown."
  def reply, do: reply_text()

  @doc "Turn `n`'s tool calls, in order."
  def tools(n \\ 1),
    do: turns() |> Enum.at(n - 1) |> Map.fetch!(:messages) |> Enum.flat_map(& &1.tools)

  @doc "Every call of turns 1 to `upto`."
  def all_tools(upto \\ 3), do: Enum.flat_map(1..upto, &tools/1)

  @doc "Turns 1 to `upto` as Claude's storage holds them, turn 1 starting at `at`."
  def messages(at \\ DateTime.add(DateTime.utc_now(), -1800), upto \\ 1) do
    turns()
    |> Enum.take(upto)
    |> Enum.with_index()
    |> Enum.flat_map(fn {turn, i} ->
      t0 = DateTime.add(at, i * 600)

      stamp = fn s ->
        t0 |> DateTime.add(round(s * 1000), :millisecond) |> DateTime.to_iso8601()
      end

      [%{message_id: "u-uxq-#{i + 1}", role: :user, text: turn.prompt, tools: [], at: stamp.(0)}] ++
        for m <- turn.messages do
          tools =
            for t <- m.tools do
              %{
                call_id: t.id,
                name: t.name,
                input: t.input,
                output: if(t[:pending], do: nil, else: t.output),
                error: Map.get(t, :error, false),
                started_at: stamp.(t.from),
                ended_at: if(t[:pending], do: nil, else: stamp.(t.to))
              }
              |> Map.reject(fn {_k, v} -> is_nil(v) end)
              |> Map.put_new(:output, nil)
            end

          %{message_id: m.id, role: :assistant, text: m.text, tools: tools, at: stamp.(m.at)}
        end
    end)
  end

  @doc """
  Turn `n` as Claude's module hands it to the session: each event with its
  time, tool_started with the raw input and tool_updated with the raw
  output, as `{event, at}`.
  """
  def raw_events(n \\ 1, at \\ DateTime.add(DateTime.utc_now(), -1800)) do
    turn = Enum.at(turns(), n - 1)
    t0 = DateTime.add(at, (n - 1) * 600)
    t = fn s -> DateTime.add(t0, round(s * 1000), :millisecond) end

    timed =
      [{0, 0, {:turn_started, %{turn: n, by: :owner}}}] ++
        Enum.flat_map(turn.messages, fn m ->
          text =
            if m.text != "",
              do: [{m.at, 0, {:text_delta, %{message_id: m.id, text: m.text}}}],
              else: []

          started =
            for {tool, i} <- Enum.with_index(m.tools),
                do:
                  {tool.from, 1 + i * 0.001,
                   {:tool_started,
                    %{
                      call_id: tool.id,
                      name: tool.name,
                      kind: Ontic.Harness.Claude.kind(tool.name),
                      summary: Ontic.Harness.Claude.summary(tool.name, tool.input),
                      input: tool.input
                    }}}

          done = [{m.at, 2, {:message_done, %{message_id: m.id, role: :assistant}}}]

          updated =
            for tool <- m.tools, !tool[:pending] do
              {tool.to, 3,
               {:tool_updated,
                %{
                  call_id: tool.id,
                  status: if(tool[:error], do: :failed, else: :completed),
                  summary: "",
                  output: tool.output
                }}}
            end

          text ++ started ++ done ++ updated
        end) ++
        if(turn[:hang],
          do: [],
          else: [{turn.done_at, 9, {:turn_done, %{turn: n, stop: :end_turn}}}]
        )

    timed
    |> Enum.with_index()
    |> Enum.sort_by(fn {{s, o, _e}, i} -> {s, o, i} end)
    |> Enum.map(fn {{s, _o, event}, _i} -> {event, t.(s)} end)
  end

  @doc """
  Turn `n` as the session broadcasts it: `raw_events/2` through
  `Ontic.Runtime.Session.Core`, stamped from seq `from` on, so each tool
  event carries words and no raw payload.
  """
  def events(n \\ 1, from \\ 1, at \\ DateTime.add(DateTime.utc_now(), -1800)) do
    core = Core.new(last_seq: from - 1, last_turn: n - 1)

    n
    |> raw_events(at)
    |> Enum.reduce({core, []}, fn {event, at}, {core, acc} ->
      {core, effects} = Core.handle(core, {:event, event, at})
      {core, acc ++ for({:broadcast, {:event, stamped}} <- effects, do: stamped)}
    end)
    |> elem(1)
  end

  @doc """
  Turn `n` as lines of the fake harness's protocol, for its `!replay`:
  tool events carry the raw input and output, and nothing ends the turn
  (the fake's own done does).
  """
  def fake_lines(n \\ 1) do
    for {event, _at} <- raw_events(n), line = fake_line(event), into: "" do
      Jason.encode!(line) <> "\n"
    end
  end

  defp fake_line({:text_delta, %{message_id: id, text: text}}),
    do: %{"event" => "text_delta", "message_id" => id, "text" => text}

  defp fake_line({:message_done, %{message_id: id}}),
    do: %{"event" => "message_done", "message_id" => id}

  defp fake_line({:tool_started, t}),
    do: %{
      "event" => "tool_started",
      "call_id" => t.call_id,
      "name" => t.name,
      "summary" => t.summary,
      "input" => t.input
    }

  defp fake_line({:tool_updated, t}),
    do: %{
      "event" => "tool_updated",
      "call_id" => t.call_id,
      "status" => to_string(t.status),
      "summary" => "",
      "output" => t.output
    }

  defp fake_line(_event), do: nil

  @doc "Turn 1 as Codex's rollout gives it: Codex's names and shapes, no stored times."
  def codex_messages(at \\ DateTime.add(DateTime.utc_now(), -1800)) do
    retool(at, fn tool ->
      case tool.name do
        "Read" ->
          %{
            name: "Bash",
            input: %{
              "command" => "sed -n 1,200p " <> tool.input["file_path"],
              "commandActions" => [%{"type" => "read", "path" => tool.input["file_path"]}]
            }
          }

        "Grep" ->
          %{
            name: "Bash",
            input: %{
              "command" => "rg -n '" <> tool.input["pattern"] <> "' lib",
              "commandActions" => [%{"type" => "search", "query" => tool.input["pattern"]}]
            }
          }

        "Glob" ->
          %{
            name: "Bash",
            input: %{
              "command" => "rg --files -g '" <> tool.input["pattern"] <> "' test",
              "commandActions" => [%{"type" => "listFiles", "path" => "test"}]
            }
          }

        "WebFetch" ->
          %{
            name: "web_search",
            input: %{"query" => "Salesforce Enterprise Edition API request limits"}
          }

        "Bash" ->
          %{
            name: "Bash",
            input: %{
              "command" => tool.input["command"],
              "description" => tool.input["description"]
            }
          }

        _mcp ->
          %{name: tool.name, input: tool.input}
      end
    end)
  end

  @doc "Turn 1 as Antigravity's store gives it, its names through Antigravity.tool/2."
  def agy_messages(at \\ DateTime.add(DateTime.utc_now(), -1800)) do
    retool(at, fn tool ->
      raw =
        case tool.name do
          "Read" ->
            %{"name" => "read_file", "args" => %{"AbsolutePath" => tool.input["file_path"]}}

          "Grep" ->
            %{
              "name" => "grep_search",
              "args" => %{"Query" => tool.input["pattern"], "SearchPath" => tool.input["path"]}
            }

          "Glob" ->
            %{
              "name" => "find_by_name",
              "args" => %{
                "Pattern" => tool.input["pattern"],
                "SearchDirectory" => tool.input["path"]
              }
            }

          "WebFetch" ->
            %{"name" => "read_url_content", "args" => %{"Url" => tool.input["url"]}}

          "Bash" ->
            %{
              "name" => "run_command",
              "args" => %{
                "CommandLine" => tool.input["command"],
                "description" => tool.input["description"]
              }
            }

          "mcp__ontic__" <> rest ->
            %{"name" => "mcp_ontic_" <> String.replace(rest, ".", "_"), "args" => tool.input}

          "mcp__mcpd__" <> rest ->
            %{
              "name" => "call_mcp_tool",
              "args" => %{"ServerName" => "mcpd", "ToolName" => rest, "Arguments" => tool.input}
            }
        end

      named =
        Ontic.Harness.Antigravity.tool(
          Map.put(raw, "toolCallId", tool.call_id),
          %{mounts: ["ontic", "mcpd"], foreign: []}
        )

      input =
        case named.name do
          "Bash" -> Map.put(named.gate.input, "description", raw["args"]["description"])
          _ -> named.gate.input
        end

      %{name: named.name, input: input}
    end)
  end

  # Turn 1's storage with each call renamed and reshaped, and no times.
  defp retool(at, fun) do
    for m <- messages(at, 1) do
      tools =
        for tool <- m.tools do
          tool
          |> Map.merge(fun.(tool))
          |> Map.drop([:started_at, :ended_at])
        end

      %{m | tools: tools}
    end
  end

  defp pretty(term), do: Jason.encode!(term, pretty: true)
  defp compact(term), do: Jason.encode!(term)

  defp jira_issue do
    comments =
      for n <- 1..14 do
        %{
          "id" => "1#{40_000 + n}",
          "author" => %{
            "accountId" => "712020:8f3b2c1e-4d5a-4b6c-9e7f-0a1b2c3d4e#{n}",
            "displayName" =>
              Enum.at(["Zuri Marlow", "Priya Natarajan", "Owner Example"], rem(n, 3)),
            "emailAddress" => nil
          },
          "created" => "2026-12-0#{rem(n, 4) + 1}T0#{rem(n, 9)}:1#{rem(n, 6)}:00.000+0000",
          "body" =>
            Enum.at(
              [
                "Seeing 429s again from the 00D5f000004XyZaEAK org right after the 07:30 sync window. Retry-After says 60 but we retry after 2s.",
                "PR 1842 honors Retry-After now. Jitter cap is 30s, which might still be low for Enterprise orgs.",
                "Sandbox refresh is still pending with Salesforce support, case 48213377."
              ],
              rem(n, 3)
            )
        }
      end

    %{
      "id" => "10427",
      "key" => "REM-4127",
      "self" => "https://northwind.cedarsian.net/rest/api/3/issue/10427",
      "fields" => %{
        "summary" => "Poller backs off on 429 with Retry-After and jitter",
        "status" => %{
          "name" => "In Review",
          "statusCategory" => %{"key" => "indeterminate", "colorName" => "yellow"}
        },
        "assignee" => %{
          "displayName" => "Zuri Marlow",
          "accountId" => "712020:8f3b2c1e-4d5a-4b6c-9e7f-0a1b2c3d4e5f"
        },
        "priority" => %{"name" => "High", "id" => "2"},
        "labels" => ["salesforce", "poller", "rate-limit", "needs-owner"],
        "customfield_10020" => [
          %{
            "id" => 117,
            "name" => "REM Sprint 48",
            "state" => "active",
            "startDate" => "2026-11-30T15:00:00.000Z",
            "endDate" => "2026-12-11T15:00:00.000Z"
          }
        ],
        "issuelinks" => [
          %{
            "type" => %{"name" => "Blocks"},
            "outwardIssue" => %{
              "key" => "REM-4131",
              "fields" => %{
                "summary" => "Sandbox refresh for the rate-limit soak test",
                "status" => %{"name" => "Blocked"}
              }
            }
          },
          %{
            "type" => %{"name" => "Relates"},
            "outwardIssue" => %{
              "key" => "REM-4098",
              "fields" => %{
                "summary" => "Case labels for Cedar ingestion pipeline",
                "status" => %{"name" => "To Do"}
              }
            }
          }
        ],
        "comment" => %{"total" => 14, "maxResults" => 50, "comments" => comments}
      },
      "changelog" => %{
        "histories" =>
          for(
            n <- 1..6,
            do: %{
              "id" => "8812#{n}",
              "created" => "2026-12-0#{n}T10:00:00.000+0000",
              "items" => [
                %{"field" => "status", "fromString" => "In Progress", "toString" => "In Review"}
              ]
            }
          )
      }
    }
  end

  defp ontology_hits do
    %{
      "query" => "salesforce poller 429 backoff",
      "total" => 9,
      "results" =>
        for {name, kind, value, ref} <- [
              {"Salesforce poller", "artifact", "The 429 retry fix ships Thursday", "f-7k2q9"},
              {"Zuri Marlow", "person", "Owns the Salesforce poller", "f-3m8x1"},
              {"Poller backoff", "decision", "Honor Retry-After before exponential backoff",
               "f-9p4r2"},
              {"Priya Natarajan", "person", "Escalations go to Priya's queue now", "f-2w6t8"},
              {"Sandbox refresh", "artifact", "Blocked on Salesforce support case 48213377",
               "f-5h1c3"}
            ] do
          %{
            "node" => %{"name" => name, "kind" => kind, "project" => "triage"},
            "fact" => %{
              "ref" => ref,
              "predicate" => "note",
              "value" => value,
              "status" => "confirmed"
            },
            "score" => 0.91,
            "provenance" => [
              %{
                "actor" => %{
                  "agent" => "triage-pm",
                  "session" => "a1f0c9b8-7e6d-4c5b-9a8f-7e6d5c4b3a2f",
                  "turn" => 4
                },
                "at" => "2026-12-04T18:21:07Z"
              }
            ]
          }
        end
    }
  end

  defp dd_logs do
    %{
      "data" =>
        for n <- 1..40 do
          %{
            "id" => "AQAAAZPxcj7JFkpaQAAAAAAAAAYAAAAAAZPxcj7JFkpaQAAAAAAAAA#{n}",
            "type" => "log",
            "attributes" => %{
              "timestamp" =>
                "2026-12-05T07:#{String.pad_leading(Integer.to_string(rem(n, 60)), 2, "0")}:12.481Z",
              "service" => "salesforce-poller",
              "status" => "error",
              "message" =>
                "salesforce request failed status=429 retry_after=60 attempt=#{rem(n, 5) + 1} org=00D5f000004XyZaEAK path=/services/data/v61.0/query",
              "attributes" => %{
                "http" => %{
                  "status_code" => 429,
                  "url_details" => %{"path" => "/services/data/v61.0/query"}
                },
                "retry_after" => 60,
                "duration" => 184_000_000 + n
              }
            }
          }
        end,
      "meta" => %{
        "page" => %{"after" => "eyJhZnRlciI6WyIyMDI2LTEyLTA1VDA3OjQwOjEyLjQ4MVoiXX0"},
        "status" => "done",
        "elapsed" => 412
      }
    }
  end

  defp slack_hits do
    %{
      "ok" => true,
      "messages" => %{
        "total" => 6,
        "matches" =>
          for {who, text, n} <- [
                {"zuri",
                 "The poller should run every 15 minutes, not 5. That alone halves the 429s.", 1},
                {"priya",
                 "Escalations go to my queue now. Can someone confirm the poller won't page us on 429?",
                 2},
                {"zuri", "PR 1842 is up: https://github.com/northwind/crm-sync/pull/1842", 3},
                {"owner", "Let's ship Thursday if the soak test passes in the refreshed sandbox.",
                 4},
                {"priya", "Support case 48213377 still open, no ETA on the sandbox refresh.", 5},
                {"zuri", "CI red on test (1.18, 28), looks like the fake clock again.", 6}
              ] do
            %{
              "user" => who,
              "ts" => "1764920#{n}00.000#{n}00",
              "text" => text,
              "channel" => %{"id" => "C07TRIAGE", "name" => "support-triage"},
              "permalink" =>
                "https://northwind.slack.com/archives/C07TRIAGE/p1764920#{n}00000#{n}00"
            }
          end
      }
    }
  end

  defp read_out do
    lines = ~S"""
    defmodule Northwind.Salesforce.Poller.BackoffStrategy do
      @moduledoc "How long the poller waits after a failed Salesforce request."

      @base_ms 2_000
      @max_ms 120_000
      @jitter_cap_ms 30_000

      @spec delay(pos_integer(), map()) :: non_neg_integer()
      def delay(attempt, %{status: 429, headers: headers}) do
        case retry_after(headers) do
          nil -> exponential(attempt)
          seconds -> seconds * 1_000 + jitter()
        end
      end

      def delay(attempt, _response), do: exponential(attempt)

      defp exponential(attempt) do
        min(@base_ms * Integer.pow(2, attempt - 1), @max_ms) + jitter()
      end

      defp jitter, do: :rand.uniform(@jitter_cap_ms)

      defp retry_after(headers) do
        with [value | _] <- Map.get(headers, "retry-after", []),
             {seconds, ""} <- Integer.parse(value) do
          seconds
        else
          _ -> nil
        end
      end
    end
    """

    lines
    |> String.split("\n")
    |> Enum.with_index(1)
    |> Enum.map_join("\n", fn {l, i} ->
      String.pad_leading(Integer.to_string(i), 6) <> "→" <> l
    end)
  end

  defp gh_out do
    ~S"""
    title:	fix(poller): honor Retry-After and add jitter on 429
    state:	OPEN
    author:	zmoreno
    labels:	poller, rate-limit
    assignees:	zmoreno
    reviewers:	priya (Approved)
    projects:	
    milestone:	REM Sprint 48
    number:	1842
    url:	https://github.com/northwind/crm-sync/pull/1842
    additions:	146
    deletions:	38
    auto-merge:	disabled
    --
    test (1.18, 28)	fail	4m12s
    credo	pass	48s
    dialyzer	pass	3m01s
    format	pass	21s
    """
  end

  defp mix_out do
    ~S"""
    Running ExUnit with seed: 0, max_cases: 1
    Compiling 3 files (.ex)
    Generated northwind app
    Northwind.Salesforce.Poller.BackoffStrategyTest [test/northwind/salesforce/poller/backoff_strategy_test.exs]
      * test honors Retry-After on 429 (2.1ms) [L#12]
      * test caps exponential delay at 120s (0.4ms) [L#24]
      * test falls back to exponential without Retry-After (0.3ms) [L#28]
      * test jitter stays under the cap (0.3ms) [L#31]
      1) test jitter stays under the cap (Northwind.Salesforce.Poller.BackoffStrategyTest)
         test/northwind/salesforce/poller/backoff_strategy_test.exs:31
         Assertion with <= failed
         code:  assert delay - 60_000 <= 30_000
         left:  30_412
         right: 30000
         stacktrace:
           test/northwind/salesforce/poller/backoff_strategy_test.exs:36: (test)
    Finished in 0.05 seconds (0.00s async, 0.05s sync)
    4 tests, 1 failure
    Randomized with seed 0
    The poller suite took 61s of compile and setup.
    """
  end

  defp turns, do: [turn1(), turn2(), turn3()]

  defp turn1 do
    %{
      prompt:
        "Where does the Salesforce poller incident stand? Pull the Jira ticket, the ontology facts, the poller logs and the open PR, and tell me what is blocking Thursday.",
      done_at: 64,
      messages: [
        %{
          id: "msg_01UXQa1",
          at: 2,
          text: "I'll pull the ticket, the facts and the recent commits in parallel.",
          tools: [
            %{
              id: "toolu_01UXQ01",
              from: 3,
              to: 4.9,
              name: "mcp__mcpd__jira_get_issue",
              input: %{
                "issue_key" => "REM-4127",
                "fields" => [
                  "summary",
                  "status",
                  "assignee",
                  "priority",
                  "labels",
                  "comment",
                  "issuelinks",
                  "customfield_10020"
                ],
                "expand" => "renderedFields,changelog",
                "properties" => %{
                  "include_links" => true,
                  "max_comments" => 50,
                  "comment_order" => "-created"
                }
              },
              output: pretty(jira_issue())
            },
            %{
              id: "toolu_01UXQ02",
              from: 3,
              to: 3.2,
              name: "mcp__ontic__ontology.search",
              input: %{
                "query" => "salesforce poller 429 backoff",
                "filters" => %{
                  "project" => "triage",
                  "kinds" => ["artifact", "decision", "person"],
                  "since" => "2026-11-01"
                },
                "limit" => 25,
                "include" => %{"facts" => true, "provenance" => %{"depth" => 2}}
              },
              output: pretty(ontology_hits())
            },
            %{
              id: "toolu_01UXQ03",
              from: 3,
              to: 3.3,
              name: "Bash",
              input: %{
                "command" =>
                  "cd #{@repo} && git log --oneline --since=\"2026-11-20\" -- lib/northwind/salesforce/poller/backoff_strategy.ex lib/northwind/salesforce/poller/rate_limit_window.ex test/northwind/salesforce/poller/backoff_strategy_test.exs | head -40",
                "description" => "Recent commits to the poller backoff code"
              },
              output:
                Enum.map_join(1..12, "\n", fn n ->
                  "#{Base.encode16(:crypto.hash(:sha, "c#{n}"), case: :lower) |> binary_part(0, 7)} #{Enum.at(["fix(poller): honor Retry-After on 429", "test(poller): fake clock for backoff", "chore: bump req to 0.5.10", "feat(poller): per-org rate limit window"], rem(n, 4))}"
                end)
            }
          ]
        },
        %{
          id: "msg_01UXQa2",
          at: 5,
          text: "",
          tools: [
            %{
              id: "toolu_01UXQ04",
              from: 6,
              to: 6.1,
              name: "Read",
              input: %{
                "file_path" => "#{@repo}/lib/northwind/salesforce/poller/backoff_strategy.ex"
              },
              output: read_out()
            },
            %{
              id: "toolu_01UXQ05",
              from: 6,
              to: 6.1,
              name: "Grep",
              input: %{
                "pattern" => "retry_after|Retry-After|:rate_limited",
                "path" => "#{@repo}/lib",
                "output_mode" => "content",
                "-n" => true
              },
              output:
                Enum.map_join(1..9, "\n", fn n ->
                  "#{@repo}/lib/northwind/salesforce/poller/#{Enum.at(["backoff_strategy.ex", "client.ex", "rate_limit_window.ex"], rem(n, 3))}:#{n * 7}:    retry_after(headers) |> case do :rate_limited -> {:snooze, retry_after_ms}"
                end)
            },
            %{
              id: "toolu_01UXQ06",
              from: 6,
              to: 24,
              name: "Bash",
              input: %{
                "command" =>
                  "kubectl --context arn:aws:eks:us-east-1:123456789012:cluster/northwind-prod-use1 -n northwind-sync logs deploy/salesforce-poller --since=6h --timestamps | rg -i '429|rate.?limit|backoff' | tail -n 60",
                "description" => "Poller 429 logs from the last 6 hours"
              },
              output:
                "error: You must be logged in to the server (the server has asked for the client to provide credentials)\nE1205 07:52:11.104221   48213 memcache.go:265] couldn't get current server API group list: the server has asked for the client to provide credentials",
              error: true
            }
          ]
        },
        %{
          id: "msg_01UXQa3",
          at: 26,
          text:
            "The cluster login expired, so I'll read the poller logs from Datadog instead, and check the PR and the Salesforce limits.",
          tools: [
            %{
              id: "toolu_01UXQ07",
              from: 27,
              to: 29.1,
              name: "mcp__mcpd__datadog_search_logs",
              input: %{
                "query" => "service:salesforce-poller status:error @http.status_code:429",
                "from" => "now-6h",
                "to" => "now",
                "indexes" => ["main"],
                "sort" => "-timestamp",
                "page" => %{"limit" => 50},
                "attributes" => [
                  "@http.status_code",
                  "@retry_after",
                  "@salesforce.org_id",
                  "@duration"
                ]
              },
              output: compact(dd_logs())
            },
            %{
              id: "toolu_01UXQ08",
              from: 27,
              to: 28.4,
              name: "Bash",
              input: %{
                "command" =>
                  "gh pr view 1842 --repo northwind/crm-sync && gh pr checks 1842 --repo northwind/crm-sync",
                "description" => "PR 1842 state and checks"
              },
              output: gh_out()
            },
            %{
              id: "toolu_01UXQ09",
              from: 27,
              to: 30.2,
              name: "WebFetch",
              input: %{
                "url" => "https://developer.salesforce.com/docs/platform/limits",
                "prompt" =>
                  "What are the concurrent and daily API request limits for Enterprise Edition orgs, and how should a client treat Retry-After?"
              },
              output:
                "Enterprise Edition orgs get 100,000 API requests per 24 hours plus 1,000 per user license.\nLong-running concurrent requests (20s or more) are capped at 25 in production orgs.\nWhen a limit is hit the API returns 429 or REQUEST_LIMIT_EXCEEDED; clients should wait at least the Retry-After interval before retrying."
            }
          ]
        },
        %{
          id: "msg_01UXQa4",
          at: 31,
          text: "",
          tools: [
            %{
              id: "toolu_01UXQ10",
              from: 32,
              to: 32.1,
              name: "mcp__ontic__ontology.get_facts",
              input: %{
                "subject" => %{
                  "kind" => "artifact",
                  "name" => "Salesforce poller",
                  "project" => "triage"
                },
                "predicates" => ["note", "owner", "ships_on"],
                "with_provenance" => true
              },
              output:
                pretty(%{
                  "subject" => "Salesforce poller",
                  "facts" => [
                    %{
                      "ref" => "f-7k2q9",
                      "predicate" => "note",
                      "value" => "The 429 retry fix ships Thursday",
                      "status" => "confirmed"
                    },
                    %{
                      "ref" => "f-3m8x1",
                      "predicate" => "owner",
                      "value" => "Zuri Marlow",
                      "status" => "confirmed"
                    }
                  ]
                })
            },
            %{
              id: "toolu_01UXQ11",
              from: 32,
              to: 33.8,
              name: "mcp__mcpd__slack_search_messages",
              input: %{
                "query" => "poller 429 in:#support-triage after:2026-11-28",
                "count" => 20,
                "sort" => "timestamp",
                "sort_dir" => "desc",
                "highlight" => false
              },
              output: compact(slack_hits())
            },
            %{
              id: "toolu_01UXQ12",
              from: 32,
              to: 32.4,
              name: "Bash",
              input: %{
                "command" =>
                  "bw list --label triage --status open --json | jq -r '.[] | [.id, .priority, .title] | @tsv'",
                "description" => "Open triage tickets"
              },
              output:
                "bw-7q2\tP1\tPoller backs off on 429\nbw-5t1\tP2\tCase labels for Cedar\nbw-9k1\tP2\tEscalation queue owner\nbw-2r8\tP3\tSandbox refresh follow-up\nbw-6n4\tP3\tPoller dashboards in Datadog"
            },
            %{
              id: "toolu_01UXQ13",
              from: 32,
              to: 32.1,
              name: "Glob",
              input: %{
                "pattern" => "**/salesforce/poller/**/*_test.exs",
                "path" => "#{@repo}/test"
              },
              output:
                Enum.map_join(
                  ~w(backoff_strategy_test client_test rate_limit_window_test poller_test scheduler_test telemetry_test),
                  "\n",
                  &"#{@repo}/test/northwind/salesforce/poller/#{&1}.exs"
                )
            },
            %{
              id: "toolu_01UXQ14",
              from: 32,
              to: 61,
              name: "Bash",
              input: %{
                "command" =>
                  "cd #{@repo} && mix test test/northwind/salesforce/poller/backoff_strategy_test.exs --seed 0 --trace 2>&1 | tail -25",
                "description" => "Run the backoff tests"
              },
              output: mix_out()
            }
          ]
        },
        %{id: "msg_01UXQa5", at: 63, text: reply_text(), tools: []}
      ]
    }
  end

  defp turn2 do
    %{
      prompt:
        "Draft a short status note for Zuri. Put the open items in a table and the config as JSON so they can paste it.",
      done_at: 8,
      messages: [
        %{
          id: "msg_01UXQb1",
          at: 2,
          text: "Drafting it as a held note so you can sign it off.",
          tools: [
            %{
              id: "toolu_01UXQ21",
              from: 3,
              to: 3.4,
              name: "mcp__ontic__outbox.draft",
              input: %{
                "kind" => "slack_message",
                "to" => "D07ZURIMORENO",
                "to_label" => "Zuri Marlow",
                "body" =>
                  "Status on REM-4127: approved, one red check (jitter cap), sandbox refresh still blocked on case 48213377.",
                "cites" => ["f-7k2q9", "f-3m8x1"]
              },
              output:
                pretty(%{
                  "answer" => "Drafted as h-27. It waits for Owner's sign-off.",
                  "hold" => "h-27"
                })
            },
            %{
              id: "toolu_01UXQ22",
              from: 3,
              to: 3.2,
              name: "mcp__ontic__ontology.assert",
              input: %{
                "subject_kind" => "decision",
                "subject_name" => "Status note to Zuri",
                "predicate" => "note",
                "value" => "Drafted as h-27, waiting on sign-off",
                "project" => "triage"
              },
              output:
                pretty(%{
                  "fact" => %{
                    "ref" => "f-8d2v5",
                    "subject" => "Status note to Zuri",
                    "value" => "Drafted as h-27, waiting on sign-off",
                    "review" => "unreviewed"
                  },
                  "outcome" => "created"
                })
            }
          ]
        },
        %{id: "msg_01UXQb2", at: 6, text: reply2(), tools: []}
      ]
    }
  end

  defp turn3 do
    %{
      prompt: "Ship it: push the backoff branch and open the PR against main.",
      hang: true,
      messages: [
        %{
          id: "msg_01UXQc1",
          at: 2,
          text: "Pushing the branch first, then I'll open the PR.",
          tools: [
            %{
              id: "toolu_01UXQ31",
              from: 3,
              to: nil,
              pending: true,
              name: "Bash",
              input: %{
                "command" =>
                  "git -C #{@repo} push --force-with-lease origin app-q02.31/poller-backoff-retry-after-jitter",
                "description" => "Push the backoff branch"
              },
              output: nil
            }
          ]
        }
      ]
    }
  end

  defp reply_text do
    ~S"""
    ## Where the poller incident stands

    Short version: the backoff fix is written and approved, but **Thursday is blocked [[f-3b8n1rd]]** on two things, the Salesforce sandbox refresh and a failing test in `backoff_strategy_test.exs`.

    - **REM-4127** is In Review [[f-7k2q9mx]]. Zuri approved PR #1842, and CI has one red check (`test (1.18, 28)`).
    - The poller hit **1,284** 429s in the last 6 hours, ~~all~~ mostly from org `00D5f000004XyZaEAK`, peaking at 07:40 UTC.
    - The new code honors `Retry-After`, but the jitter adds up to 30s on top, so the test that caps it fails by 412ms.
    - The fact `[[f-9p4r2qq]]` is quoted here as code.

    | Ticket | Title | Owner | Status | Blocker | Next step | ETA |
    |---|---|---|---|---|---|---|
    | REM-4127 | Poller backs off on 429 with Retry-After and jitter | Zuri Marlow [[f-5h1c3wz]] | In Review | Red CI check on test (1.18, 28) | Subtract jitter from the Retry-After branch | Thu Dec 10 |
    | REM-4131 | Sandbox refresh for the rate-limit soak test | Priya Natarajan | Blocked | Salesforce support case 48213377 open since Dec 1 | Ping the CSM on the case | Unknown |
    | REM-4098 | Case labels for Cedar ingestion pipeline | Cedar team | To Do | None | Pick up after the poller ships | Dec 17 |
    | bw-7q2 | Poller backs off on 429 | Triage PM | In progress | REM-4127 | Track the PR to merge | Thu |

    > Zuri: "Let's ship Thursday if the soak test passes."

    Here is the retry config I'd ship with the fix, ready to paste into the PR review:

    ```json
    {
      "salesforce_poller": {
        "interval_ms": 900000,
        "backoff": {"strategy": "exponential", "base_ms": 2000, "max_ms": 120000, "jitter": "full", "honor_retry_after": true},
        "rate_limit": {"window_ms": 60000, "max_requests": 90, "per_org": true},
        "circuit_breaker": {"failure_threshold": 5, "reset_after_ms": 300000}
      }
    }
    ```

    The [REM board](https://northwind.cedarsian.net/jira/software/c/projects/REM/boards/42?selectedIssue=REM-4127&quickFilter=117), the PR https://github.com/northwind/crm-sync/pull/1842 and the board with the filters I used: https://northwind.cedarsian.net/jira/software/c/projects/REM/boards/42?selectedIssue=REM-4127&assignee=712020%3A8f3b2c1e-4d5a-4b6c-9e7f-0a1b2c3d4e5f&quickFilter=117&quickFilter=118&quickFilter=121

    Datadog trace of the worst burst: 6f1c2a9b8e7d4c3b2a1f0e9d8c7b6a5f4e3d2c1b0a9f8e7d6c5b4a3f2e1d0c9b8a7f6e5d4c3b2a1f

    Log cursor if you want to keep reading: eyJhZnRlciI6WyIyMDI2LTEyLTA1VDA3OjQwOjEyLjQ4MVoiLCJBUUFBQVpQeGNqN0pGa3BhUUFBQUFBQUFBQVlBQUFBQUFaUHhjajdKRmtwYVFBQUFBQUFBQUFBQUFBQUEiXSwiZGlyZWN0aW9uIjoiZm9yd2FyZCJ9
    """
    |> String.trim()
  end

  defp reply2 do
    ~S"""
    Drafted as **h-27**, waiting on your sign-off on home.

    | Item | Owner | State | Due |
    |---|---|---|---|
    | Fix the jitter cap test | Zuri Marlow | In Review, red CI | Wed Dec 9 |
    | Sandbox refresh (case 48213377) | Priya Natarajan | Blocked on Salesforce | Unknown |
    | Ship the poller fix | Zuri Marlow | Waiting on both | Thu Dec 10 |

    The config block in the note:

    ```json
    {"interval_ms": 900000, "backoff": {"base_ms": 2000, "max_ms": 120000, "jitter": "full", "honor_retry_after": true}, "rate_limit": {"window_ms": 60000, "max_requests": 90, "per_org": true}}
    ```
    """
    |> String.trim()
  end
end
