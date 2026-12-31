defmodule Ontic.Attention.Row do
  @moduledoc """
  One row of the Waiting on you index: one waiting thing, whichever
  sources it shows in. A draft hold, its hold pending item and the mcpd
  card raised for it are one row (ontic.attention.six_sources).

    * `id` - its DOM-safe id: `#waiting-row-<id>` in the index and
      `#object-<id>` for its object.
    * `group` - the verb it waits under: `:sign_off`, `:allow`,
      `:thumbs_up`, `:decide`, `:write`, `:import`, `:grade`
      or `:retry`.
    * `kind` - what it is: `:draft`, `:tool_hold`, `:ask`,
      `:field_change`, `:cross_domain`, `:question`, `:decision_ask`,
      `:routine_proposal`, `:pm_proposal`, `:failed_commitment`,
      `:paused_watch`, `:failed_routine`, `:failed_command`,
      `:command_result`, `:errored_pr_watch`, `:failed_login`,
      `:stuck_session`, `:card`, `:report`, `:digest`, `:conflict`,
      `:proposal`, `:agent_changed`, `:eval_change`, `:note`, `:handover`, `:bw`,
      `:quota`, `:update_approval` or `:update_failed`.
    * `source` - where it comes from: `:ontic` (pending items and holds),
      `:mcpd`, `:bw` or `:sessions`. A failing source disables
      its rows' buttons (ontic.attention.failing_source_lamp).
    * `action` - the one-tap action its index row carries, or nil
      (ontic.attention.index_primary_actions): `:approve`, `:thumbs_up`,
      `:retry`, `:skip`, `:dismiss` or `:got_it`. A row with one starts
      folded, except a note with `:got_it`.
    * `who` - the agent it comes from (`%{name:, pick:}`), or a neutral
      tile (`%{tile: :ticket | :person | :mention | :quota | :mcpd | :command | :update | :login}`).
    * `at` - when it started waiting; rows sort by it within a group.
    * `shelf` - `:agents` on a row that holds up an agent, which stands before all
      groups (ontic.attention.held_up_first), else nil. Home sets `:new` on a row that
      came while the owner uses the list, which waits at its end.
    * `data` - what its object needs: the hold and card, the item, the
      ticket or the ended session.
  """
  @enforce_keys [:id, :group, :kind, :source, :title]
  defstruct [:id, :group, :kind, :source, :title, :action, :at, :shelf, who: %{}, data: %{}]

  @type t :: %__MODULE__{
          id: String.t(),
          group: atom(),
          kind: atom(),
          source: :ontic | :mcpd | :bw | :sessions,
          title: String.t(),
          action: :approve | :thumbs_up | :retry | :skip | :dismiss | :got_it | nil,
          at: DateTime.t() | nil,
          shelf: :agents | :new | nil,
          who: map(),
          data: map()
        }

  @groups [
    sign_off: "Sign off",
    allow: "Allow",
    thumbs_up: "Thumbs up",
    decide: "Decide",
    write: "Write",
    import: "Import",
    grade: "Grade",
    retry: "Retry"
  ]

  @doc "The groups in index order, each with its verb."
  @spec groups() :: [{atom(), String.t()}]
  def groups, do: @groups

  @doc "The id of the row that a hold stands in."
  @spec hold_id(Ontic.Holds.Hold.t()) :: String.t()
  def hold_id(%{kind: kind, ref: ref}) do
    prefix =
      case kind do
        :ask -> "ask"
        :question -> "question"
        :decision_ask -> "decision"
        :routine_proposal -> "routine-prop"
        :cross_domain -> "cross"
        _draft_or_call -> "hold"
      end

    dom_id([prefix, ref])
  end

  @doc "A DOM-safe id from parts: letters, digits, dashes and underscores only."
  @spec dom_id([String.t() | atom()]) :: String.t()
  def dom_id(parts) do
    parts
    |> Enum.map_join("-", &to_string/1)
    |> String.replace(~r/[^A-Za-z0-9_-]+/, "-")
  end
end
