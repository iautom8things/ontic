defmodule Ontic.Operator do
  @moduledoc """
  The Ontic Operator: the one agent of this machine that sees and does everything
  on it (ontic.agents.seed_diagnose). `Ontic.Agents.Seeds` makes it, and the
  Diagnose agent of an earlier release becomes it on the same row, with its
  threads and history.

  Its slug is `operator`. The old address `diagnose` still finds it. Where the
  owner had made an agent of their own under `operator`, that agent keeps the
  slug and the Operator stays at `diagnose`. So who the Operator is comes from
  its versions: only the seeds write a text that starts with `opening/0`.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.Agents.{Agent, Version}
  alias Ontic.Repo

  @slug "operator"
  @old_slug "diagnose"
  @opening "You operate Ontic on this machine."

  @doc "The words that every seeded Operator text starts with."
  @spec opening() :: String.t()
  def opening, do: @opening

  @doc "The slugs the Operator can have, today's first."
  @spec slugs() :: [String.t()]
  def slugs, do: [@slug, @old_slug]

  @doc "The Operator, or nil before the first agents are made."
  @spec agent() :: Agent.t() | nil
  def agent, do: renamed() || Repo.get_by(Agent, slug: @old_slug, kind: :chat)

  @doc "The Operator when it has its own slug: what the old address `diagnose` now names."
  @spec renamed() :: Agent.t() | nil
  def renamed do
    agent = Repo.get_by(Agent, slug: @slug, kind: :chat)
    if agent && seeded?(agent), do: agent
  end

  @doc "Whether the seeds wrote one of `agent`'s versions as the Operator's."
  @spec seeded?(Agent.t()) :: boolean()
  def seeded?(%Agent{id: id}) do
    from(v in Version, where: v.agent_id == ^id, select: v.instructions)
    |> Repo.all()
    |> Enum.any?(&String.starts_with?(&1 || "", @opening))
  end

  @doc "Whether `agent` is the Operator. Any other slug answers without a query."
  @spec operator?(Agent.t() | nil) :: boolean()
  def operator?(%Agent{id: id, slug: slug}) when slug in [@slug, @old_slug],
    do: match?(%Agent{id: ^id}, agent())

  def operator?(_agent), do: false

  @doc "The Operator's slug."
  @spec slug() :: String.t()
  def slug, do: if(agent = agent(), do: agent.slug, else: @slug)

  @doc "Where the Operator's thread lives."
  @spec path() :: String.t()
  def path, do: "/chat/" <> slug()
end
