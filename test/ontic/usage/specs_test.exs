defmodule Ontic.Usage.SpecsTest do
  # What pull requests used, by the specs that cover the files they changed.
  use Ontic.DataCase, async: true

  @moduletag :web_platform
  @moduletag spec: "ontic.usage.specs"

  alias Ontic.Repos.Catalog
  alias Ontic.Usage.{Breakdown, Specs}

  @repo "harbor/quay"

  defp git!(dir, args) do
    who = ~w(-c user.name=Test -c user.email=test@example.com -c commit.gpgsign=false)
    {_out, 0} = System.cmd("git", who ++ args, cd: dir, stderr_to_stdout: true)
  end

  defp commit!(dir, subject, paths) do
    for path <- paths do
      File.mkdir_p!(Path.join(dir, Path.dirname(path)))
      File.write!(Path.join(dir, path), subject, [:append])
    end

    git!(dir, ["add", "-A"])
    git!(dir, ["commit", "-qm", subject])
  end

  defp spec!(dir, name, title, surface) do
    path = Path.join(dir, ".spec/specs/#{name}.spec.md")
    File.mkdir_p!(Path.dirname(path))
    files = Enum.map_join(surface, "\n", &"  - #{&1}")

    File.write!(path, """
    # #{title}

    ```spec-meta
    id: quay.#{name}
    surface:
    #{files}
    decisions:
      - lib/other.ex
    ```
    """)
  end

  setup do
    dir = Ontic.TestTmp.dir!("usage-specs")
    git!(dir, ~w(init -q -b main))
    spec!(dir, "tide", "The tide", ["lib/tide.ex", "\"lib/moon/**\""])
    spec!(dir, "lamp", "The lamp", ["lib/lamp.ex", "lib/tide.ex"])
    commit!(dir, "feat: start", ["README.md"])
    commit!(dir, "feat: follow the moon (#7)", ["lib/moon/phase.ex", "lib/lamp.ex", "README.md"])
    commit!(dir, "fix: read the gauge (#8)", ["lib/tide.ex"])
    commit!(dir, "docs: say so (#9)", ["README.md", "lib/other.ex"])
    git!(dir, ~w(checkout -q -b pier))
    commit!(dir, "feat: a pier", ["lib/tide.ex"])
    git!(dir, ~w(checkout -q main))
    git!(dir, ["merge", "-q", "--no-ff", "-m", "Merge pull request #10 from harbor/pier", "pier"])
    git!(dir, ~w(update-ref refs/remotes/origin/main main))
    Catalog.put_for_test(%{repo_key: "Harbor/Quay", path: dir, display_name: "quay"})
    :ok
  end

  defp row(pull, usd, fields \\ %{}) do
    tokens =
      Map.new(
        ~w(input cache_read cache_write cache_write_5m cache_write_1h output thinking)a,
        &{&1, 0}
      )

    Map.merge(
      %{
        project: @repo,
        pull: pull,
        usd: usd,
        unpriced: 0,
        turns: 2,
        sessions: [],
        tokens: %{tokens | input: 100}
      },
      fields
    )
  end

  defp usd(rows, specs),
    do:
      Map.new(
        rows |> Specs.split(specs) |> Breakdown.by(:spec),
        &{&1.key && elem(&1.key, 1), &1.usd}
      )

  test "a pull request counts for the specs of its files, and its parts add up to it" do
    rows = [row({@repo, 7}, 8.0), row({"Harbor/Quay", 8}, 2.0), row({@repo, 10}, 4.0)]
    specs = Specs.read(rows, nil)
    assert specs.repos == [@repo]
    assert specs.names[{@repo, "quay.tide"}] == "The tide"

    # A file of two specs is half for each, and one that no spec covers says nothing.
    assert usd(rows, specs) == %{"quay.tide" => 7.0, "quay.lamp" => 7.0}
    assert %{usd: 14.0, all: 300, turns: 6} = rows |> Specs.split(specs) |> Breakdown.total()
  end

  test "what has no spec is said, and projects without specs are left out" do
    other = row({"harbor/pier", 7}, 50.0, %{project: "harbor/pier"})
    rows = [row({@repo, 9}, 1.0), row({@repo, 99}, 2.0), row(nil, 4.0), other]
    assert usd(rows, Specs.read(rows, nil)) == %{nil => 7.0}
    assert %{repos: []} = none = Specs.read([other], nil)
    assert Specs.split([other], none) == []
  end

  test "only what merged since then is asked for" do
    later = DateTime.add(DateTime.utc_now(), 1, :day)
    assert %{repos: [@repo], shares: shares} = Specs.read([row({@repo, 7}, 1.0)], later)
    assert shares == %{}
  end
end
