defmodule Ontic.Repo.Migrations.AllowUltraAndPersistentEffort do
  use Ecto.Migration

  @constraints [
    {:sessions, :sessions_effort},
    {:threads, :threads_effort},
    {:agent_versions, :agent_versions_effort}
  ]
  @old "effort IN ('low', 'medium', 'high', 'xhigh', 'max')"
  @expanded "effort IN ('low', 'medium', 'high', 'xhigh', 'max', 'ultra', 'persistent')"

  def up, do: replace_effort_checks(@expanded)
  def down, do: replace_effort_checks(@old)

  defp replace_effort_checks(check) do
    for {table, name} <- @constraints do
      drop constraint(table, name)
      create constraint(table, name, check: check)
    end
  end
end
