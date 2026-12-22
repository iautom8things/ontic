defmodule Ontic.Agents.Blueprints do
  @moduledoc """
  Pure catalog of starter role blueprints for `/agents/new` and version diffs.

  Selecting a blueprint prefills an agent draft's role, kind, starter
  instructions, tool grants, default mounts, permission, and starting autonomy
  profile while leaving every field editable by the owner.
  """

  alias Ontic.Autonomy

  @type suggested_loop :: %{
          name: String.t(),
          cron: String.t(),
          prompt: String.t()
        }

  @type blueprint :: %{
          key: String.t(),
          label: String.t(),
          summary: String.t(),
          icon: String.t(),
          kind: :chat | :worker_template,
          instructions: String.t(),
          tools: [String.t()],
          skills: [String.t()],
          mcpd_mounts: [String.t()],
          builtin_tools: boolean(),
          permission: :run_free | :ask,
          autonomy: map(),
          suggested_loops: [suggested_loop()]
        }

  @blueprints [
    %{
      key: "project_pm",
      label: "Project PM",
      summary:
        "Long-running coordinator for workers, watches, pull requests, decisions and routines.",
      icon: "hero-clipboard-document-check",
      kind: :chat,
      instructions: """
      Coordinate work for this project. Track open commitments, steer workers on tickets, monitor open pull requests, and surface decisions that need the owner's call.

      Record durable facts and decisions in the ontology with their sources. Keep standing watches concise and report only changes that need attention.
      """,
      tools: [
        "ontology.*",
        "sources.*",
        "status.*",
        "bw.*",
        "outbox.*",
        "workers.*",
        "helpers.*",
        "thread.*",
        "shared.*",
        "watches.*",
        "pr.*",
        "messages.*",
        "decisions.*",
        "commitments.*",
        "routines.*",
        "conversations.read"
      ],
      skills: [],
      mcpd_mounts: [],
      builtin_tools: true,
      permission: :run_free,
      autonomy: %{},
      suggested_loops: [
        %{
          name: "Weekday morning project brief",
          cron: "30 8 * * 1-5",
          prompt:
            "Summarize active workers, watched pull requests, open commitments, and anything waiting on the owner."
        }
      ]
    },
    %{
      key: "slack_jira_monitor",
      label: "Slack & Jira Monitor",
      summary: "Triages Slack channels and Jira queues, tracks follow-ups, and prepares replies.",
      icon: "hero-inbox-stack",
      kind: :chat,
      instructions: """
      Monitor assigned Slack channels and Jira queues for blockers, urgent questions, and stale follow-ups. Record confirmed findings and commitments in the ontology.

      Use direct Slack or Jira writes only where autonomy grants allow them. Stage all other replies and updates for owner review.
      """,
      tools: [
        "ontology.*",
        "sources.*",
        "status.*",
        "outbox.*",
        "helpers.*",
        "watches.*",
        "messages.*",
        "decisions.*",
        "commitments.*",
        "routines.*",
        "conversations.read"
      ],
      skills: [],
      mcpd_mounts: ["slack", "jira"],
      builtin_tools: true,
      permission: :ask,
      autonomy: %{
        "slack_react_mark" => true,
        "slack_reply" => false,
        "jira_comment" => false
      },
      suggested_loops: [
        %{
          name: "Hourly Slack and Jira triage",
          cron: "0 * * * *",
          prompt:
            "Check assigned Slack channels and Jira queues for urgent questions, blockers, or missed follow-ups. Report only items that need action."
        }
      ]
    },
    %{
      key: "pr_watchdog",
      label: "PR Watchdog",
      summary: "Tracks open pull requests, CI checks, review feedback, and merge conflicts.",
      icon: "hero-code-bracket-square",
      kind: :chat,
      instructions: """
      Watch active pull requests for failing CI checks, requested review changes, and merge conflicts. Start or nudge workers when fixes are needed and escalate only decisions or broken checks that require owner input.
      """,
      tools: [
        "ontology.*",
        "status.*",
        "bw.*",
        "workers.*",
        "helpers.*",
        "watches.*",
        "pr.*",
        "messages.*",
        "commitments.*",
        "conversations.read"
      ],
      skills: [],
      mcpd_mounts: [],
      builtin_tools: true,
      permission: :run_free,
      autonomy: %{},
      suggested_loops: [
        %{
          name: "Weekday pull request sweep",
          cron: "0 9 * * 1-5",
          prompt:
            "Review all watched pull requests for failing checks, unaddressed review comments, or merge conflicts and summarize what needs attention."
        }
      ]
    },
    %{
      key: "research_analyst",
      label: "Research Analyst",
      summary:
        "Read-only synthesis across codebases, ontology facts, past threads, and second opinions.",
      icon: "hero-magnifying-glass",
      kind: :chat,
      instructions: """
      Investigate questions across the codebase, ontology memory, and earlier conversations. Gather second opinions with helpers when a trade-off is close.

      Stay read-only on production systems and repositories. Cite every claim with its fact reference or file path.
      """,
      tools: [
        "ontology.search",
        "ontology.explain",
        "sources.*",
        "status.*",
        "helpers.*",
        "thread.*",
        "shared.list",
        "conversations.read"
      ],
      skills: [],
      mcpd_mounts: [],
      builtin_tools: true,
      permission: :ask,
      autonomy: %{},
      suggested_loops: []
    },
    %{
      key: "worker_template",
      label: "Worker Template",
      summary: "Focused single-worktree builder for Beadwork tickets.",
      icon: "hero-wrench",
      kind: :worker_template,
      instructions: """
      Work inside the assigned ticket worktree. Implement the requested change cleanly, run targeted tests and checks, and report the outcome with clear evidence.
      """,
      tools: [
        "ontology.search",
        "ontology.explain",
        "status.*",
        "bw.*",
        "pr.*",
        "watches.*",
        "thread.*",
        "shared.*"
      ],
      skills: [],
      mcpd_mounts: [],
      builtin_tools: true,
      permission: :run_free,
      autonomy: %{},
      suggested_loops: []
    }
  ]

  @by_key Map.new(@blueprints, &{&1.key, &1})

  @doc "All starter role blueprints in display order."
  @spec all() :: [blueprint()]
  def all, do: @blueprints

  @doc "Looks up a blueprint by its string key, or returns nil."
  @spec get(String.t() | nil) :: blueprint() | nil
  def get(key) when is_binary(key), do: Map.get(@by_key, key)
  def get(_), do: nil

  @doc "The human-readable label for a blueprint key, or nil."
  @spec label(String.t() | nil) :: String.t() | nil
  def label(key) do
    case get(key) do
      %{label: label} -> label
      nil -> nil
    end
  end

  @doc "Suggested standing loops for a blueprint key."
  @spec suggested_loops(String.t() | nil) :: [suggested_loop()]
  def suggested_loops(key) do
    case get(key) do
      %{suggested_loops: loops} -> loops
      nil -> []
    end
  end

  @doc """
  Applies a blueprint's defaults to an `/agents/new` draft map while preserving
  owner-entered identity and host choices (`name`, `project_id`, `harness`,
  `model`, `profile`, `default_instance`).

  Pass `permission_allowed?: fn permission -> boolean end` to keep a harness's
  required permission when the blueprint's default is not supported there.
  """
  @spec apply_to_draft(map(), String.t(), keyword()) :: map()
  def apply_to_draft(draft, key, opts \\ []) when is_map(draft) do
    case get(key) do
      nil ->
        draft

      bp ->
        allowed? = Keyword.get(opts, :permission_allowed?, fn _ -> true end)

        permission =
          if allowed?.(bp.permission), do: bp.permission, else: Map.get(draft, :permission)

        draft
        |> Map.merge(%{
          blueprint_role: bp.key,
          kind: bp.kind,
          instructions: String.trim(bp.instructions),
          tools: bp.tools,
          skills: bp.skills,
          mcpd_mounts: bp.mcpd_mounts,
          builtin_tools: bp.builtin_tools,
          permission: permission,
          autonomy: Autonomy.normalize(bp.autonomy)
        })
    end
  end
end
