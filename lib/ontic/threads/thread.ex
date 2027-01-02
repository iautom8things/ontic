defmodule Ontic.Threads.Thread do
  @moduledoc """
  A thread: one more chat with an agent beside its canonical chat, with its
  own harness, profile, model, effort, service tier and permission picks. A project
  thread talks to its project's PM (ontic.runtime.session.req.project_threads);
  a standalone thread has no project until the owner attaches one
  (ontic.runtime.session.req.standalone_threads). Its sessions carry its id
  in `sessions.thread_id`.

  A thread made from a project's Worktrees tab is bound to one git worktree
  for life (ontic.worktrees.thread_binding): `worktree` is its path,
  `worktree_branch` its branch (nil for a detached checkout), and
  `worktree_state` follows the setup, pending while `Ontic.Jobs.WorktreeCreate`
  makes a new one, then ready or failed with `worktree_error` in words. A
  ready one keeps there what its setup said went wrong, which the thread's
  first message tells the agent.
  These are set by `Ontic.Threads.create_in_worktree/3` and the job, never cast.

  `domain` is the domain it had when it was made or last changed its project or its login
  (`Ontic.Threads.domain/1`), and is not cast.

  `folder` is the plain folder a thread was moved to, never beside a
  `worktree`, and `carry_from_id` the session whose conversation the move
  takes along (`Ontic.Threads.Place`). `away` says where a thread moved to another
  machine goes on (`Ontic.Threads.Away`). None is cast.

  `settled_at` marks a thread the owner is done with for now, and
  `snoozed_until` one they put away until a time (`Ontic.Threads.settle/1`,
  `Ontic.Threads.snooze/2`). Neither ends a session or a watch, and neither
  is cast. `pinned_at` holds the thread at the top of its rail section
  (`Ontic.Threads.pin/1`), and is not cast either.

  `title_source` and `description_source` say who wrote the title and the
  description (ontic.house.req.sources): the owner (`manual`), an agent,
  the first message (title only) or Ontic's own model (`ontic`). Ontic's
  model rewrites only what it or the first message wrote.
  `substantive_turns` counts the owner's messages that say something
  (`Ontic.House.substantive?/1`), and `described_turn` is that count when
  Ontic last described the thread. None of the four is cast.

  `started_by` says who started the thread, `starter_name` the agent's name when one
  did, as a work session may read it, and `parent_thread_id` the thread it did it from,
  which can be archived or gone. `opener` stands for it where no thread here can: an agent's
  own chat, a worker or a conversation on another machine (`Ontic.Threads.Starter`). `owner_last_wrote_at` is
  when the owner last wrote in the thread, which starting it counts as, and nil when
  they never did. None is cast. `parent_news` is the start of the message the owner opened it with
  (`Ontic.Threads.Child`), gone once the conversation it came from has read it, and not cast either.
  """
  use Ontic, :schema

  import Ecto.Changeset

  @type t :: %__MODULE__{}

  @title_max 120
  @description_max 160

  schema "threads" do
    field :project_id, Ecto.UUID
    field :domain, Ecto.Enum, values: [:work, :personal]
    field :pm_topic, :string
    field :agent_id, Ecto.UUID
    field :title, :string
    field :harness, Ecto.Enum, values: [:claude, :codex, :antigravity, :grok]
    field :profile, :string
    field :model, :string
    field :effort, Ecto.Enum, values: [:low, :medium, :high, :xhigh, :max, :ultra, :persistent]
    field :permission, Ecto.Enum, values: [:run_free, :ask]
    field :service_tier, :string
    field :access_program, :string
    field :archived_at, :utc_datetime_usec
    field :worktree, :string
    field :worktree_branch, :string
    field :worktree_state, Ecto.Enum, values: [:pending, :ready, :failed]
    field :worktree_error, :string
    field :worktree_repo, :string
    field :folder, :string
    field :carry_from_id, Ecto.UUID
    field :away, :map
    field :settled_at, :utc_datetime_usec
    field :snoozed_until, :utc_datetime_usec
    field :pinned_at, :utc_datetime_usec
    field :description, :string
    field :description_source, Ecto.Enum, values: [:manual, :agent, :ontic]
    field :title_source, Ecto.Enum, values: [:manual, :agent, :first_message, :ontic]
    field :described_turn, :integer
    field :substantive_turns, :integer, default: 0
    # How far the lead of a project has read what its other threads did.
    field :siblings_read_at, :utc_datetime_usec
    field :started_by, Ecto.Enum, values: [:owner, :agent, :routine], default: :owner
    field :parent_thread_id, Ecto.UUID
    field :opener, :string
    field :starter_name, :string
    field :owner_last_wrote_at, :utc_datetime_usec
    # What it was asked, until the conversation the owner opened it from has read it.
    field :parent_news, :string
    timestamps()
  end

  @doc """
  In a query, the domain of a thread in no project from its row and the mark of its login, as
  `Ontic.Threads.domain/3` has it. Nil counts as work.
  """
  defmacro own_domain(thread, login) do
    quote do
      type(
        fragment(
          "CASE WHEN ? = 'personal' THEN 'personal' ELSE ? END",
          unquote(thread).domain,
          unquote(login).domain
        ),
        unquote(login).domain
      )
    end
  end

  @doc "The longest thread title shown in lists."
  def title_max, do: @title_max

  @doc "Shorten a title for display without changing the stored text."
  @spec display_title(String.t() | nil) :: String.t() | nil
  def display_title(nil), do: nil

  def display_title(text),
    do:
      text
      |> String.byte_slice(0, @title_max * 4)
      |> String.codepoints()
      |> Enum.take(@title_max)
      |> Enum.join()
      |> String.trim_trailing()

  @doc "The longest description a thread keeps."
  def description_max, do: @description_max

  @doc false
  def changeset(thread, attrs) do
    thread
    |> cast(attrs, [
      :title,
      :description,
      :harness,
      :profile,
      :model,
      :effort,
      :permission,
      :service_tier,
      :access_program
    ])
    |> Ontic.Domains.put_name_here()
    |> update_change(:title, &trim/1)
    |> update_change(:description, &trim/1)
    |> validate_required([:agent_id, :harness, :profile, :permission])
    |> validate_length(:description, max: @description_max)
    |> check_constraint(:description, name: :threads_description_length)
  end

  defp trim(nil), do: nil

  defp trim(text) do
    case String.trim(text) do
      "" -> nil
      text -> text
    end
  end
end
