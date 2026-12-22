defmodule OnticWeb.WorktreeComponents do
  @moduledoc """
  Marks for a git worktree (ontic.worktrees.badge): `badge/1`, the branch
  glyph and the worktree's branch or folder name in mono, so a thread,
  worker or search row says where it works. It draws on existing tokens
  only, ink-2 on any surface, which the text pairs already hold to 4.5:1.
  """
  use OnticWeb, :html

  @doc """
  A worktree's name after the branch glyph: its branch, else its folder,
  else its short sha. Wraps after a slash on the phone, never sideways.
  """
  attr :name, :string, required: true
  attr :id, :string, default: nil
  attr :size, :string, default: "meta", values: ~w(meta body), doc: "body for a row's own name"
  attr :class, :any, default: nil, doc: "layout only, such as a margin"

  def badge(assigns) do
    ~H"""
    <span
      id={@id}
      data-worktree={@name}
      class={[
        "inline-flex min-w-0 items-center gap-1",
        if(@size == "body", do: "text-body-sm font-semibold text-ink", else: "text-meta text-ink-2"),
        @class
      ]}
    >
      <.icon name="hero-share-mini" class="size-3.5 shrink-0 rotate-90 text-icon" />
      <span class="min-w-0 font-mono wrap-anywhere">{@name}</span>
    </span>
    """
  end
end
