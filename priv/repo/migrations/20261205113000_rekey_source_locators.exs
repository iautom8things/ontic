defmodule Ontic.Repo.Migrations.RekeySourceLocators do
  # Source locator keys become canonical JSON (Ontic.Ontology.Source.locator_key/1),
  # so a value holding "&" or "=" never collides with another locator and
  # list or map values have a key. One ledgered change by
  # {:system, :migrations} rewrites each stored key that differs; down
  # writes the old key=value form back. Plain queries, not the app's
  # schemas, so a later column never breaks this migration.
  use Ecto.Migration

  def up, do: rekey("Re-keyed source locators as canonical JSON", &json/1)

  def down, do: rekey("Re-keyed source locators as key=value pairs", &pairs/1)

  defp rekey(reason, key) do
    %{rows: rows} = repo().query!("SELECT id, locator, locator_key FROM sources")
    changed = for [id, locator, old] <- rows, (new = key.(locator)) != old, do: {id, new}

    if changed != [] do
      change_id = Ecto.UUID.bingenerate(version: 7)

      repo().insert_all("changes", [
        %{
          id: change_id,
          actor_kind: "system",
          actor_id: "migrations",
          reason: reason,
          at: NaiveDateTime.utc_now()
        }
      ])

      repo().query!("SELECT set_config('ontic.change_id', $1, true)", [
        Ecto.UUID.load!(change_id)
      ])

      for {id, locator_key} <- changed do
        repo().query!("UPDATE sources SET locator_key = $1 WHERE id = $2", [locator_key, id])
      end

      repo().query!("SELECT set_config('ontic.change_id', '', true)")
    end
  end

  # Ontic.Ontology.Source.locator_key/1 as of this migration.
  defp json(map) when is_map(map) do
    pairs =
      map
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map_join(",", fn {k, v} -> Jason.encode!(k) <> ":" <> json(v) end)

    "{" <> pairs <> "}"
  end

  defp json(list) when is_list(list), do: "[" <> Enum.map_join(list, ",", &json/1) <> "]"
  defp json(value), do: Jason.encode!(value)

  # The key before this migration.
  defp pairs(map) do
    map
    |> Enum.map(fn {k, v} -> {k, if(is_binary(v), do: v, else: Jason.encode!(v))} end)
    |> Enum.sort()
    |> Enum.map_join("&", fn {k, v} -> k <> "=" <> v end)
  end
end
