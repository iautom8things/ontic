defmodule Ontic.Operator do
  @moduledoc """
  The Ontic Operator: the one agent of this machine that sees and does everything
  on it (ontic.agents.seed_diagnose). `Ontic.Agents.Seeds` makes it, and the
  Diagnose agent of an earlier release becomes it on the same row, with its
  threads and history.

  Its slug is `operator`. The old address `diagnose` still finds it. Where the
  owner had made an agent of their own under `operator`, that agent keeps the
  slug and the Operator stays at `diagnose`. So who the Operator is comes from
  its versions: only the seeds write a text that starts with `opening/0` or with
  what stood there before.

  A conversation that began while the agent was still Diagnose keeps that name and
  role, whatever its instructions say now. So it is not resumed (`before_rename?/1`):
  the next message starts a new one with the handoff.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.Agents.{Agent, Version}
  alias Ontic.Fleet.{Line, Store}
  alias Ontic.Repo
  alias Ontic.Sessions.Session

  @slug "operator"
  @old_slug "diagnose"
  @name "Ontic Operator"
  @opening "You are Ontic Operator on this machine."
  # What the first releases with an Operator said there.
  @earlier_opening "You operate Ontic on this machine."

  @doc "The name the seeds give it."
  @spec name() :: String.t()
  def name, do: @name

  @doc "The words that every seeded Operator text starts with."
  @spec opening() :: String.t()
  def opening, do: @opening

  @doc false
  # For the seeds, which recognise the texts they wrote.
  def earlier_opening, do: @earlier_opening

  @doc "Whether the seeds wrote `text` as the Operator's. The owner's own can follow it."
  @spec seeded_text?(String.t() | nil) :: boolean()
  def seeded_text?(text), do: String.starts_with?(text || "", [@opening, @earlier_opening])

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
    |> Enum.any?(&seeded_text?/1)
  end

  @doc """
  Whether the conversation of `session` began before its agent became the Operator: one of
  the sessions that held it ran on an earlier version.
  """
  @spec before_rename?(Session.t() | nil) :: boolean()
  def before_rename?(
        %Session{kind: :chat, agent_id: agent_id, harness_session_id: "" <> _ = id} = s
      ) do
    {before, seeded} =
      from(v in Version,
        where: v.agent_id == ^agent_id,
        order_by: v.n,
        select: {v.id, v.instructions}
      )
      |> Repo.all()
      |> Enum.split_while(fn {_id, text} -> not seeded_text?(text) end)

    before != [] and seeded != [] and
      Repo.exists?(
        from o in Session,
          where: o.agent_id == ^agent_id and o.harness == ^s.harness,
          where: o.harness_session_id == ^id,
          where: o.agent_version_id in ^Enum.map(before, &elem(&1, 0))
      )
  end

  def before_rename?(_session), do: false

  @doc "What the agent said as Diagnose, with the name it has now."
  @spec in_own_name(String.t()) :: String.t()
  def in_own_name(text), do: String.replace(text, ~r/\bDiagnose\b/, @name)

  @doc "Whether `agent` is the Operator. Any other slug answers without a query."
  @spec operator?(Agent.t() | nil) :: boolean()
  def operator?(%Agent{id: id, slug: slug}) when slug in [@slug, @old_slug],
    do: match?(%Agent{id: ^id}, agent())

  def operator?(_agent), do: false

  @doc "The Operator's slug."
  @spec slug() :: String.t()
  def slug, do: if(agent = agent(), do: agent.slug, else: @slug)

  @doc """
  How `messages.send` takes the Operator, here or on the linked `machine`, or nil where there
  is none. A linked machine says it only when a message over that link gets to it: in its
  snapshot, or on the stream it opened when it only connects here (`Ontic.Fleet.Line`).
  """
  @spec handle(String.t() | nil) :: String.t() | nil
  def handle(machine \\ nil)

  def handle(nil) do
    case agent() do
      %Agent{archived_at: nil, slug: slug} -> slug
      _none -> nil
    end
  end

  def handle(machine) do
    slug =
      case Store.get(machine) do
        %{snapshot: %{"capabilities" => said}} -> said["operator"]
        _no_snapshot -> Line.operator(machine)
      end

    if slug in [@slug, @old_slug], do: machine <> "/" <> slug
  end

  @doc "Whether the Operator of the linked `machine` takes a failure there from here (Ask Operator)."
  @spec asked_from_here?(String.t()) :: boolean()
  def asked_from_here?(machine) do
    match?(
      %{status: :online, snapshot: %{"capabilities" => %{"diagnose" => true}}},
      Store.get(machine)
    ) and handle(machine) != nil
  end

  @doc "Where the Operator's thread lives."
  @spec path() :: String.t()
  def path, do: "/chat/" <> slug()
end
