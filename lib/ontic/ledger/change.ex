defmodule Ontic.Ledger.Change do
  @moduledoc """
  One row of `changes`: who or what made a write, when, why and from which
  source. Postgres keeps the table insert-only.

  `redacted_fields` and `unscreened_fields` name the screened fields (as
  "table.field") whose text held a secret, stored as [redacted], or that
  secret-scan could not screen. They never hold the text. `texts` is virtual:
  the screened texts `Ontic.Ledger.transact/4` hands to the caller's function.

  A `remote_agent` change was made by an agent on another of the owner's
  machines through its peer key: `actor_id` reads `<peer>/<agent>` and
  `session_id` holds that machine's session id, which no local row has.
  """
  use Ontic, :schema

  use Ontic.Ledger.Schema,
    audited: false,
    agent_writable: [:reason],
    system_only: [:actor_kind, :actor_id, :restores_ref, :redacted_fields, :unscreened_fields]

  alias Ontic.Compat.LegacyOwner

  @type t :: %__MODULE__{}

  schema "changes" do
    field :actor_kind, Ontic.Compat.LegacyOwner,
      values: [:owner, :agent, :system, :backfill, :remote_agent]

    field :actor_id, :string
    field :session_id, Ecto.UUID
    field :turn_seq, :integer
    field :reason, :string
    field :evidence_source_id, Ecto.UUID
    field :undoes_change_id, Ecto.UUID
    field :restores_ref, :string
    field :redacted_fields, {:array, :string}, default: []
    field :unscreened_fields, {:array, :string}, default: []
    field :texts, :map, virtual: true, default: %{}

    timestamps(inserted_at: :at, updated_at: false)
  end

  @doc """
  A change, not yet inserted, by `actor` (an `Ontic.Ledger.actor()`) for
  `reason`. `attrs` sets the other columns. Raises on an unknown actor.
  """
  @spec new(Ontic.Ledger.actor(), String.t() | nil, map() | keyword()) :: t()
  def new(actor, reason, attrs \\ %{}) do
    struct!(
      __MODULE__,
      actor
      |> owner_actor()
      |> actor_attrs()
      |> Map.merge(Map.new(attrs))
      |> Map.put(:reason, reason)
    )
  end

  @doc "How the change's actor reads in history and on a change card."
  @spec who(t()) :: String.t()
  def who(%__MODULE__{actor_kind: :owner}), do: "owner"
  def who(%__MODULE__{actor_kind: kind, actor_id: id}), do: "#{kind}:#{id}"

  @doc """
  An agent on another of the owner's machines in words, by the `actor_id` of its change:
  "harbor-pm on annex", and "An agent on annex" when that machine named none.
  """
  @spec remote_agent(String.t() | nil) :: String.t()
  def remote_agent(id) do
    case String.split(id || "", "/", parts: 2) do
      ["" | _agent] -> "An agent on another machine"
      [peer, agent] when agent in ["", "agent"] -> "An agent on #{peer}"
      [peer, agent] -> "#{agent} on #{peer}"
      _none -> "An agent on another machine"
    end
  end

  # A caller can name the owner with either spelling, as an atom or a string.
  defp owner_actor({kind, id}) when is_binary(id), do: {LegacyOwner.sender(kind), id}
  defp owner_actor(actor), do: LegacyOwner.sender(actor)

  defp actor_attrs(:owner), do: actor_attrs({:owner, "owner"})

  defp actor_attrs({:owner, id}) when is_binary(id), do: %{actor_kind: :owner, actor_id: id}

  defp actor_attrs({:agent, agent_id, session_id, turn})
       when is_binary(agent_id) and is_binary(session_id) and is_integer(turn) and turn > 0,
       do: %{actor_kind: :agent, actor_id: agent_id, session_id: session_id, turn_seq: turn}

  defp actor_attrs({:remote_agent, peer, agent_ref, session_id, domain})
       when is_binary(peer) and is_binary(agent_ref) and is_binary(session_id) and
              domain in [:work, :personal] do
    %{
      actor_kind: :remote_agent,
      actor_id: "#{peer}/#{agent_ref}",
      session_id: uuid(session_id)
    }
  end

  defp actor_attrs({:system, name}) when is_atom(name) or is_binary(name),
    do: %{actor_kind: :system, actor_id: to_string(name)}

  defp actor_attrs({:backfill, run_id}) when is_binary(run_id),
    do: %{actor_kind: :backfill, actor_id: run_id}

  defp actor_attrs(other), do: raise(ArgumentError, "not a ledger actor: #{inspect(other)}")

  defp uuid(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> id
      :error -> nil
    end
  end
end
