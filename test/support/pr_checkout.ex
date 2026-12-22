defmodule Ontic.PrCheckout do
  @moduledoc "A scratch primary checkout whose origin is a GitHub repo, as `Ontic.Repos.GitMeta` reads it."

  @doc "A checkout under this run's tmp root with origin `git@github.com:<slug>.git`."
  def checkout!(slug) do
    dir = Ontic.TestTmp.dir!("pr-checkout")
    File.mkdir_p!(Path.join(dir, ".git"))
    File.write!(Path.join(dir, ".git/HEAD"), "ref: refs/heads/main\n")

    File.write!(
      Path.join(dir, ".git/config"),
      "[remote \"origin\"]\n\turl = git@github.com:#{slug}.git\n"
    )

    dir
  end
end
