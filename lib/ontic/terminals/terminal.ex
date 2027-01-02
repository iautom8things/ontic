defmodule Ontic.Terminals.Terminal do
  @moduledoc """
  One terminal of a conversation: a thread, an agent's own chat or a worker. The program, its screen and its scrollback live in the backend
  (`Ontic.Terminals.Backend`), which `backend` names and `backend_ref` finds again. This row says whose terminal it is
  and what an agent may do with it.

  `access` is what an agent may do: nothing (`private`), see it and propose a command (`read`),
  or type (`type`). It starts from `origin`, who opened the terminal, and only one an agent
  opened starts with `type`. `tainted_after_auth` is set once a hidden prompt, such as a
  password, was answered there, and never taken back.

  The table stays out of the history, since a terminal writes its row at every command.
  """
  use Ontic, :schema

  use Ontic.Ledger.Schema,
    audited: false,
    agent_writable: [:title, :cwd, :last_command],
    system_only: [:ticket_ref, :domain, :backend, :backend_ref, :origin, :access]

  import Ecto.Changeset

  @type t :: %__MODULE__{}

  @required [:domain, :backend, :backend_ref, :origin]
  @first_access %{human: :private, run_in_terminal: :read, agent: :type}

  schema "terminals" do
    field :thread_id, Ecto.UUID
    field :agent_id, Ecto.UUID
    field :ticket_ref, :string
    field :project_id, Ecto.UUID
    field :domain, Ecto.Enum, values: [:work, :personal]
    field :backend, :string
    field :backend_ref, :map
    field :origin, Ecto.Enum, values: [:human, :run_in_terminal, :agent]
    field :access, Ecto.Enum, values: [:private, :read, :type]
    field :tainted_after_auth, :boolean, default: false
    field :title, :string
    field :cwd, :string
    field :last_command, :string
    field :last_exit_code, :integer
    field :closed_at, :utc_datetime_usec
    timestamps(updated_at: false)
  end

  @doc """
  A terminal to insert, with one of `thread_id`, `agent_id` and `ticket_ref`. Its `origin` alone
  decides the first `access`. Pass the `:id` that `c:Ontic.Terminals.Backend.create/1` got as its
  `idempotency_key`.
  """
  @spec new(map()) :: Ecto.Changeset.t()
  def new(attrs) do
    changeset =
      %__MODULE__{}
      |> cast(attrs, [
        :id,
        :thread_id,
        :agent_id,
        :ticket_ref,
        :project_id,
        :title,
        :cwd | @required
      ])
      |> validate_required(@required)
      |> check_constraint(:thread_id, name: :terminals_one_conversation)

    put_change(changeset, :access, @first_access[get_field(changeset, :origin)])
  end
end
