defmodule Ontic.NightliesStub do
  @moduledoc "GitHub's public answers about three published builds: 0.2.52, 0.2.51 and 0.2.49."

  def github! do
    Req.Test.stub(Ontic.Req, fn conn ->
      case List.last(conn.path_info) do
        "releases" -> Req.Test.json(conn, releases())
        "commits" -> Req.Test.json(conn, commits())
      end
    end)
  end

  defp releases do
    for {tag, commit} <- [
          {"v0.2.51-darwin-x86_64", "d5"},
          {"v0.2.52", "d6"},
          {"v0.2.51", "d5"},
          {"v0.2.49", "d3"}
        ] do
      %{"tag_name" => tag, "target_commitish" => commit, "published_at" => "2026-12-20T09:00:00Z"}
    end
  end

  defp commits do
    for {sha, message} <- [
          {"d6", "fix: keep the page still (#51)"},
          {"d5", "feat: open a preview (#50)"},
          {"d4", "chore: tidy up"},
          {"d3", "feat: older (#48)"}
        ],
        do: %{"sha" => sha, "commit" => %{"message" => message}}
  end
end
