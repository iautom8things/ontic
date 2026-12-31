defmodule Ontic.Attention.QuotaAck do
  @moduledoc """
  A thread's quota line the owner hid until it resets
  (ontic.web.threads.req.composer_quota). The key names the harness,
  profile and window (`key/3`), the marker the reset and the level
  (`marker/2`), so a new reset or a higher level shows the line again.
  One row per key, moved forward by each later hide.
  """
  use Ontic, :schema

  use Ontic.Ledger.Schema, system_only: [:key, :marker]

  import Ecto.Query, only: [from: 2]

  alias Ontic.Repo

  @type t :: %__MODULE__{}

  schema "quota_acks" do
    field :key, :string
    field :marker, :string
    timestamps()
  end

  @doc ~s(The key: "claude/personal/7d".)
  @spec key(atom(), String.t(), String.t()) :: String.t()
  def key(harness, profile, window), do: "#{harness}/#{profile}/#{window}"

  @doc """
  The marker: the reset to the nearest minute and the level,
  "2026-12-17T09:00:00Z near". agent-usage reports the same reset a
  fraction of a second either side of the minute from one read to the
  next, so the minute keeps one window's marker steady.
  """
  @spec marker(DateTime.t() | nil, atom()) :: String.t()
  def marker(%DateTime{} = ends_at, level) do
    minute = ends_at |> DateTime.add(30, :second) |> Map.merge(%{second: 0, microsecond: {0, 0}})
    DateTime.to_iso8601(minute) <> " " <> Atom.to_string(level)
  end

  def marker(nil, level), do: "none " <> Atom.to_string(level)

  @doc """
  The key of a quota-ended turn the owner marked handled on Home:
  "turn/<session id>". No quota line's key starts with "turn/", so a
  hidden line never settles a Home row and a handled turn never hides a
  line.
  """
  @spec turn_key(String.t()) :: String.t()
  def turn_key(session_id), do: "turn/" <> session_id

  @doc """
  The key of a failed run of a routine the owner dismissed on Home:
  "routine/<run id>". It names the run, so the routine's next failure shows.
  """
  @spec routine_key(String.t()) :: String.t()
  def routine_key(run_id), do: "routine/" <> run_id

  @doc """
  The key of a login that fails and that the owner put away on Home:
  "login/<source id>/<since>". It names the time of the first failure, so the row
  comes back when the login worked again and then fails anew.
  """
  @spec login_key(Ontic.Events.Source.t()) :: String.t()
  def login_key(%{id: id, failing_since: since}),
    do: "login/#{id}/#{DateTime.to_iso8601(since)}"

  @doc """
  The key of a flagged ticket whose question the owner asked its PM for:
  "question/<board>#<ticket id>". Its marker is the ticket's, so a ticket that is
  flagged again can be asked about again.
  """
  @spec question_key(String.t()) :: String.t()
  def question_key(ticket_key), do: "question/" <> ticket_key

  @doc "Whether they hid the quota line of `key` at `marker`."
  @spec hidden?(String.t(), String.t()) :: boolean()
  def hidden?(key, marker),
    do: Repo.exists?(from a in __MODULE__, where: a.key == ^key and a.marker == ^marker)
end
