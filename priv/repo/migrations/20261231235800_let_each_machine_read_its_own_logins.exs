defmodule Ontic.Repo.Migrations.LetEachMachineReadItsOwnLogins do
  @moduledoc """
  No machine keeps or reads a login for another one any more (ontic.events.own_login). A login
  that was given away is read by its own machine again, and one that was kept here for another
  machine is off. The columns `home`, `given`, `reader`, `preferred` and `asked_at` and the tables
  `event_readers` and `event_moves` are unused from here on.
  """
  use Ecto.Migration

  # The cursor is another machine's, so the subscriptions begin silently.
  @statements [
    # Kept here for another machine, or read by one: its places start anew.
    """
    UPDATE event_subscriptions SET status = 'starting'
    WHERE status = 'active' AND source_id IN
      (SELECT id FROM event_sources WHERE machine = '' AND reader <> '')
    """,
    """
    UPDATE event_wishes SET status = 'starting'
    WHERE status = 'active' AND source_id IN
      (SELECT id FROM event_sources WHERE machine = '' AND (reader <> '' OR given = true))
    """,
    # This machine has that login too, and reads it.
    """
    UPDATE event_sources
    SET reader = '', preferred = '', home = '', given = false, cursor = '{}', error = NULL,
      version = version + 1
    WHERE machine = '' AND reader <> '' AND EXISTS
      (SELECT 1 FROM event_readers r WHERE r.source_id = event_sources.id AND r.machine = '')
    """,
    # It has not, so the login is off here, and nobody hears of it from here.
    """
    DELETE FROM peer_event_outbox WHERE source_id IN
      (SELECT id FROM event_sources WHERE machine = '' AND reader <> '')
    """,
    """
    DELETE FROM event_wishes WHERE source_id IN
      (SELECT id FROM event_sources WHERE machine = '' AND reader <> '')
    """,
    """
    UPDATE event_sources
    SET reader = '', preferred = '', home = '', given = false, cursor = '{}', error = NULL,
      connected = false, principal_id = NULL, version = version + 1
    WHERE machine = '' AND reader <> ''
    """,
    # A login that was given away: the places that heard it there hear it here again.
    """
    UPDATE event_subscriptions
    SET status = CASE WHEN status = 'active' THEN 'starting' ELSE status END,
      source_id =
        (SELECT own.id FROM event_sources own
          JOIN event_sources there ON there.machine = own.home AND there.provider = own.provider
            AND there.workspace = own.workspace AND there.domain = own.domain
          WHERE there.id = event_subscriptions.source_id AND own.machine = '' AND own.given = true
          ORDER BY own.updated_at DESC LIMIT 1)
    WHERE status <> 'ended' AND source_id IN
      (SELECT there.id FROM event_sources own
        JOIN event_sources there ON there.machine = own.home AND there.provider = own.provider
          AND there.workspace = own.workspace AND there.domain = own.domain
        WHERE own.machine = '' AND own.given = true)
    """,
    """
    UPDATE event_sources
    SET home = '', given = false, cursor = '{}', error = NULL, version = version + 1
    WHERE machine = '' AND given = true
    """,
    # An offer that had not arrived. The login was read here all the time.
    "UPDATE event_sources SET home = '', error = NULL WHERE machine = '' AND home <> ''",
    "DELETE FROM oban_jobs WHERE worker = 'Ontic.Jobs.EventLead'"
  ]

  # Each finds nothing the second time.
  def statements, do: @statements

  def up, do: Enum.each(@statements, &execute/1)

  def down, do: :ok
end
