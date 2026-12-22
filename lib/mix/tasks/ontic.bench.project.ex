defmodule Mix.Tasks.Ontic.Bench.Project do
  use Mix.Task

  alias Ontic.{Accounts, Ledger, Ontology, Projects, Repo}
  alias Ontic.Ontology.{Fact, FactSource, Node, Ref, Source}

  @shortdoc "Benchmark project Overview and Review in a disposable database"
  @moduledoc """
  Run `mix ontic.bench.project` to compare authenticated Overview and Review
  HTTP renders. Nine pairs alternate which page goes first. The task prints
  median wall time in microseconds and median response bytes for each page.
  It creates and drops its own database and runs with the test environment.
  """

  @at ~U[2026-10-20 12:00:00.000000Z]
  @rounds 9

  @impl Mix.Task
  def run([]) do
    if Mix.env() == :test do
      disposable_database(&benchmark/0)
    else
      {_output, status} =
        System.cmd(System.find_executable("mix"), ["ontic.bench.project"],
          env: [{"MIX_ENV", "test"}, {"PHX_SERVER", nil}],
          into: IO.stream(:stdio, :line)
        )

      if status != 0, do: Mix.raise("Project benchmark exited with status #{status}")
    end
  end

  def run(_args), do: Mix.raise("Usage: mix ontic.bench.project")

  defp disposable_database(run) do
    System.delete_env("PHX_SERVER")
    Mix.Task.run("app.config")
    Logger.configure(level: :warning)
    config = Keyword.put(Repo.config(), :database, "ontic_bench_project_#{System.pid()}")
    Application.put_env(:ontic, Repo, config)
    adapter = Repo.__adapter__()
    :ok = adapter.storage_up(config)

    try do
      Mix.Task.run("ecto.migrate", ["--quiet"])
      Mix.Task.run("app.start")
      run.()
    after
      Application.stop(:ontic)
      :ok = adapter.storage_down(config)
      Mix.shell().info("Dropped disposable benchmark database")
    end
  end

  defp benchmark do
    Ontology.Seeds.run!()
    project = Projects.get_by_slug("triage", as: :owner)
    seed_facts!(project)

    {:ok, owner} =
      Accounts.create_owner(%{
        email: "project-benchmark@example.test",
        password: "Synthetic project benchmark login only"
      })

    token = Accounts.generate_user_session_token(owner)

    overview = {"A overview", "/projects/triage"}
    review = {"B review", "/projects/triage?review=unreviewed"}
    Enum.each([overview, review], &sample(&1, token))

    samples =
      for round <- 1..@rounds,
          route <- if(rem(round, 2) == 1, do: [overview, review], else: [review, overview]),
          reduce: %{} do
        samples ->
          {name, result} = sample(route, token)
          Map.update(samples, name, [result], &[result | &1])
      end

    for {name, _path} <- [overview, review] do
      batch = Map.fetch!(samples, name)
      us = batch |> Enum.map(&elem(&1, 0)) |> median()
      bytes = batch |> Enum.map(&elem(&1, 1)) |> median()
      Mix.shell().info("#{name} median_us=#{us} median_html_bytes=#{bytes}")
    end

    Mix.shell().info("Fixture: 1000 facts, 120 sources, 50 agent-changed facts")
  end

  defp sample({name, path}, token) do
    conn =
      Phoenix.ConnTest.build_conn()
      |> Phoenix.ConnTest.init_test_session(%{user_token: token})

    {us, response} =
      :timer.tc(Phoenix.ConnTest, :dispatch, [conn, OnticWeb.Endpoint, :get, path, nil])

    {name, {us, byte_size(Phoenix.ConnTest.response(response, 200))}}
  end

  defp median(samples), do: samples |> Enum.sort() |> Enum.at(div(length(samples), 2))

  @doc false
  def seed_facts!(project) do
    {:ok, {_, sources}} =
      Ledger.transact({:system, :fixture}, "Seed benchmark sources", fn _ ->
        sources =
          for n <- 1..120 do
            locator = %{"bench_source" => n}

            Repo.insert!(%Source{
              kind: :manual,
              locator: locator,
              locator_key: Source.locator_key(locator),
              title: "Benchmark source #{n}",
              observed_at: @at,
              project_id: project.id
            })
          end

        {:ok, List.to_tuple(sources)}
      end)

    # A separate change per fact gives Timeline 1,000 distinct entries.
    for n <- 1..1_000 do
      value = "Benchmark finding #{n} about the project work"
      digest = :crypto.hash(:sha256, Jason.encode!(Node.normalize(value)))

      {:ok, {_, fact}} =
        Ledger.transact({:system, :fixture}, "Seed benchmark fact #{n}", fn _ ->
          fact =
            Repo.insert!(%Fact{
              ref: fact_ref(n),
              subject_id: project.node_id,
              predicate: "note",
              value: value,
              value_text: value,
              object_key: "value:" <> Base.encode16(digest, case: :lower),
              project_id: project.id,
              valid_from: DateTime.add(@at, n),
              status: :current,
              review: if(n <= 450, do: :unreviewed, else: :confirmed),
              agent_changed: n <= 50
            })

          Repo.insert!(%FactSource{
            fact_id: fact.id,
            source_id: elem(sources, rem(n - 1, tuple_size(sources))).id,
            excerpt: value,
            project_id: project.id
          })

          {:ok, fact}
        end)

      fact
    end
  end

  defp fact_ref(n) do
    prefix = "f-" <> String.pad_leading(Integer.to_string(n, 16) |> String.downcase(), 6, "0")

    Enum.find_value(Ref.alphabet(), fn char ->
      ref = prefix <> <<char>>
      if Ref.valid?(ref), do: ref
    end)
  end
end
