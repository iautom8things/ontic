defmodule Ontic.Repos.DomainTest do
  use ExUnit.Case, async: true

  @moduletag :repos

  alias Ontic.{Paths, Repos}
  alias Ontic.Repos.Domain

  setup do
    Ontic.TestEnv.mark_async()
    work = Path.join(Paths.home(), "dev/work")
    home = Path.join(Paths.home(), "dev/home")
    cedar = Path.join(home, "cedar")
    private = Path.join(work, "private")
    tie = Path.join(work, "tie")

    Ontic.ToolsHelpers.put_env(Repos,
      domain_rules: [
        {work, :work},
        {cedar, :work},
        {home, :personal},
        {private, :personal},
        {tie, :work},
        {tie, :personal}
      ],
      work_owners: ["northwind", "northwindcom"]
    )

    %{work: work, home: home, cedar: cedar, private: private, tie: tie}
  end

  @tag spec: "ontic.domains.req.repo_domain"
  test "domain classification follows longest rule, requires work owner, and honors saved boards with personal winning ties",
       ctx do
    assert {:work, :domain_rule} = Domain.classify(ctx.cedar, "northwind", [])

    assert {:work, :domain_rule} =
             Domain.classify(Path.join(ctx.work, "birch"), "northwindcom", [])

    for {name, owner} <- [{"lab-notes", "octocat"}, {"local", nil}] do
      assert {:personal, :owner_not_work} = Domain.classify(Path.join(ctx.work, name), owner, [])
    end

    assert {:personal, :default_personal} =
             Domain.classify(ctx.work <> "-elsewhere", "northwind", [])

    assert {:personal, :domain_rule} = Domain.classify(ctx.tie, "northwind", [])

    board = Path.join(ctx.work, "board")
    assert {:work, :bw_board} = Domain.classify(board, nil, [%{path: board, domain: :work}])

    assert {:personal, :bw_board} =
             Domain.classify(board, "northwind", [%{path: board, domain: :personal}])

    assert {:personal, :domain_rule} =
             Domain.classify(ctx.private, "northwind", [%{path: ctx.private, domain: :work}])

    work_under_home = Path.join(ctx.home, "work-helper")
    assert {:personal, :domain_rule} = Domain.classify(work_under_home, "northwind", [])

    assert {:work, :bw_board} =
             Domain.classify(work_under_home, "northwind", [
               %{path: work_under_home, domain: :work}
             ])
  end
end
