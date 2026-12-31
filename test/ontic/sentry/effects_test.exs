defmodule Ontic.Sentry.EffectsTest do
  # What a change of an incident brings along (ontic.sentry.effects), and the lookup of its names.
  use Ontic.DataCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :tools

  import Ontic.SentryRows

  alias Ontic.Jobs.SentryNames
  alias Ontic.Repos.Catalog
  alias Ontic.Sentry
  alias Ontic.Sentry.{Effects, Incident}
  alias Ontic.TestTmp

  defp again(row), do: Repo.get!(Incident, row.id)
  defp put(link, row), do: Sentry.write(link.id, 1, &Effects.put!(&1, row.id, [:ticket], at(0)))
  defp state(row, state), do: Repo.update!(Ecto.Changeset.change(again(row), state: state))

  @tag spec: "ontic.sentry.effects"
  test "a shared ticket is closed when all its incidents are, and opens when one comes back" do
    link = link!(%{status: :active})
    owner = incident!(link, 1, %{state: :closed})
    other = incident!(link, 2, %{state: :asked, same_as_id: owner.id})

    put(link, other)
    assert %{ticket_want: :open, ticket_gen: 1, ticket_key: key} = again(owner)
    assert again(owner).ticket_board == link.board
    assert again(other).ticket_want == nil

    put(link, other)
    assert again(owner).ticket_gen == 1

    state(other, :closed)
    put(link, other)
    assert %{ticket_want: :closed, ticket_gen: 2, ticket_key: ^key} = again(owner)

    state(owner, :new)
    put(link, owner)
    assert %{ticket_want: :open, ticket_gen: 3, ticket_key: ^key} = again(owner)
  end

  @tag spec: "ontic.sentry.effects"
  test "an incident that closes without a ticket wants none" do
    link = link!(%{status: :active})
    row = incident!(link, 1, %{state: :closed})
    put(link, row)
    assert %{ticket_want: nil, ticket_gen: 0, ticket_key: nil} = again(row)
  end

  describe "the names of an incident" do
    @describetag spec: "ontic.sentry.known"

    defp look(link, row, facts) do
      Sentry.write(link.id, 1, &SentryNames.look!(&1, row, facts))
      [job] = all_enqueued(worker: SentryNames)
      perform_job(SentryNames, job.args)
    end

    defp repo! do
      root = TestTmp.board!(TestTmp.dir!("names"), beadwork: false)
      File.mkdir_p!(Path.join(root, "lib/checkout"))
      File.write!(Path.join(root, "lib/checkout/cart.ex"), "raise Checkout.EmptyCart")
      git!(root, ~w(add .))
      git!(root, ~w(-c user.name=Test -c user.email=test@ontic.invalid commit -qm files))
      git!(root, ~w(update-ref refs/remotes/origin/main HEAD))

      Catalog.put_for_test(%{
        repo_key: "acme/checkout",
        path: root,
        domain: :work,
        display_name: "checkout"
      })
    end

    defp git!(root, args), do: {_, 0} = System.cmd("git", args, cd: root, stderr_to_stdout: true)

    test "come from the repo, after the row is there" do
      repo!()
      link = link!()
      row = incident!(link, 1)
      facts = %{"exception_type" => "Checkout.EmptyCart", "file" => "/app/lib/checkout/cart.ex"}
      assert :ok = look(link, row, facts)
      assert %{exception_type: "Checkout.EmptyCart", file: "lib/checkout/cart.ex"} = again(row)
    end

    test "stay out without a repo here, and nothing waits or fails" do
      link = link!()
      row = incident!(link, 1)
      assert :ok = look(link, row, %{"exception_type" => "Checkout.EmptyCart"})
      assert again(row) == row
    end

    test "of an earlier episode are not written on a later one" do
      repo!()
      link = link!()
      row = incident!(link, 1)
      Repo.update!(Ecto.Changeset.change(row, episode: 2))
      assert :ok = look(link, row, %{"exception_type" => "Checkout.EmptyCart"})
      assert again(row).exception_type == nil
    end

    test "are in no error" do
      args = %{"link_id" => "no id", "home_gen" => 1, "type" => "IgnoreAllRules"}
      assert {:error, why} = SentryNames.perform(%Oban.Job{args: args})
      assert why == "The names of an incident could not be looked up."
    end
  end
end
