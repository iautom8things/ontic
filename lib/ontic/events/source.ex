defmodule Ontic.Events.Source do
  @moduledoc """
  One login of one service that Ontic reads (ontic.events.source). `cursor` is the adapter's own
  map. `version` counts its moves: a page is saved only while the count is still the one the read
  started from. The service wants no request before `wait_until`. Nothing is read while it is not
  `connected`, which only the owner sets. `machine` is the linked machine that has the login and
  reads it (`Ontic.Events.Linked`), "" for this one. Its `cursor` then names the events that
  came last, and its `login` ends in that machine's name. With `outside_text` the agents here also
  get what authors from outside wrote, which only the owner turns on.
  With `include_direct` a watch the owner made may follow all direct messages. Between `gap_since`
  and `gap_until` it may have missed something, until now without the second.

  `failed_reads` counts the reads that failed in a row, and `failing_since` is when the first of
  them did (ontic.events.failing_login).

  Three fields are for states alone (ontic.events.states). `obs` counts those it gave out.
  `principal_id` is whose login it was when the first watch of a project began. `places` names
  for each project the machine that watches it, with the number of its ownership.

  Three more are for a login that another machine keeps (ontic.events.home). Where the login is,
  `home` names that machine and `given` says that it has it, so nothing is read here by itself. On
  that machine `reader` names the one it asks for each read, "" for this one, and `principal_id`
  says whose login it has to be. `preferred` is the machine that should read it, and `asked_at`
  when all that have it were asked last (ontic.events.lead).
  """
  use Ontic, :schema

  @type t :: %__MODULE__{}

  schema "event_sources" do
    field :provider, :string
    field :workspace, :string
    field :login, :string
    field :machine, :string, default: ""
    field :domain, Ecto.Enum, values: [:work, :personal]
    field :cursor, :map, default: %{}
    field :version, :integer, default: 0
    field :read_at, :utc_datetime_usec
    field :error, :string
    field :failed_reads, :integer, default: 0
    field :failing_since, :utc_datetime_usec
    field :wait_until, :utc_datetime_usec
    field :connected, :boolean, default: false
    field :outside_text, :boolean, default: false
    field :include_direct, :boolean, default: false
    field :gap_since, :utc_datetime_usec
    field :gap_until, :utc_datetime_usec
    field :obs, :integer, default: 0
    field :principal_id, :string
    field :places, :map, default: %{}
    field :days, :map, default: %{}
    field :home, :string, default: ""
    field :given, :boolean, default: false
    field :reader, :string, default: ""
    field :preferred, :string, default: ""
    field :asked_at, :utc_datetime_usec
    timestamps()
  end
end
