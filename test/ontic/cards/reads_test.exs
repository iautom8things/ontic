defmodule Ontic.Cards.ReadsTest do
  # What an answer about a card may see of the disk, and what stays closed.
  use Ontic.DataCase, async: true

  alias Ontic.Cards.Reads
  alias Ontic.{TestTmp, ToolsHelpers}

  @moduletag :attention
  @moduletag spec: "ontic.attention.card_ask_reads"

  setup do
    dir = TestTmp.physical_dir!("card-reads")
    repo = Path.join(dir, "kites")
    outside = Path.join(dir, "outside")

    put!(repo, "lib/shop.ex", Enum.map_join(1..450, "\n", &"line #{&1}"))
    put!(repo, "lib/price.ex", "price = 12\n")
    put!(repo, "new.txt", "not added yet, price 13\n")
    put!(repo, ".gitignore", ".env\nbuild/\n")
    put!(repo, ".env", "KEY=price-of-everything\n")
    put!(repo, "build/out.txt", "price of a build\n")
    put!(outside, "diary.txt", "a price nobody asked for\n")
    File.ln_s!(Path.join(outside, "diary.txt"), Path.join(repo, "diary.txt"))
    File.ln_s!(outside, Path.join(repo, "away"))
    File.ln_s!(Path.join(repo, ".env"), Path.join(repo, "settings.txt"))
    File.ln_s!("lib/price.ex", Path.join(repo, "price-link.ex"))

    for args <- [~w(init -q), ~w(add -A)], do: {_, 0} = System.cmd("git", args, cd: repo)
    git!(repo, ~w(rm -q --cached new.txt))

    {:ok, dir: dir, repo: repo, outside: outside}
  end

  defp put!(root, name, text) do
    path = Path.join(root, name)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, text)
  end

  defp git!(repo, args), do: {_, 0} = System.cmd("git", args, cd: repo)
  defp see(spaces, request), do: Reads.run(request, spaces).text

  test "a file comes in parts of 200 lines, and says which", %{repo: repo} do
    spaces = Reads.open([repo])

    assert %{said: "lib/shop.ex, lines 1 to 200", text: text} =
             Reads.run(%{"read" => "lib/shop.ex"}, spaces)

    assert text =~ "Lines 1 to 200 of 450.\nline 1\n" and text =~ "line 200"
    refute text =~ "line 201"

    assert %{said: "lib/shop.ex, lines 401 to 450"} =
             Reads.run(%{"read" => Path.join(repo, "lib/shop.ex"), "from" => 401}, spaces)

    assert see(spaces, %{"read" => "new.txt"}) =~ "not added yet"
    assert see(spaces, %{"read" => "price-link.ex"}) =~ "price = 12"
  end

  test "a folder names what may be read, and a search finds a text letter for letter", c do
    spaces = Reads.open([c.repo])
    assert see(spaces, %{"list" => "lib"}) == "price.ex\nshop.ex"
    names = spaces |> see(%{"list" => "."}) |> String.split("\n")
    assert "lib/" in names and "new.txt" in names
    refute ".env" in names or "build/" in names

    assert see(spaces, %{"find" => "price"}) |> String.split("\n") |> Enum.sort() == [
             "lib/price.ex:1: price = 12",
             "new.txt:1: not added yet, price 13"
           ]

    assert see(spaces, %{"find" => "price", "in" => "lib"}) == "lib/price.ex:1: price = 12"
    assert see(spaces, %{"find" => "pri.e"}) == "Nothing holds this text."
    assert see(spaces, %{"find" => "--help"}) == "Nothing holds this text."
  end

  test "nothing outside the folder is read, by whatever path, and nothing git ignores", c do
    spaces = Reads.open([c.repo])

    for path <- [
          "../outside/diary.txt",
          Path.join(c.outside, "diary.txt"),
          "lib/../../outside/diary.txt",
          "diary.txt",
          "away/diary.txt",
          "settings.txt",
          ".env",
          "build/out.txt",
          ".git/config",
          "~/diary.txt",
          "/etc/hosts",
          "lib"
        ] do
      assert see(spaces, %{"read" => path}) == "#{path} is not there, or it is not shown."
    end

    for path <- ["..", "/", c.outside, "away", ".git"],
        do: assert(see(spaces, %{"list" => path}) =~ "is not there")

    for path <- ["..", c.outside, "away", ".git", "build"],
        do: assert(see(spaces, %{"find" => "price", "in" => path}) == "Nothing holds this text.")
  end

  test "outside a repository, what starts with a dot stays closed", c do
    plain = Path.join(c.dir, "notes")
    put!(plain, "plan.txt", "fly on Sunday\n")
    put!(plain, ".token", "fly secret\n")
    put!(plain, ".cache/a.txt", "fly cache\n")
    spaces = Reads.open([plain])

    assert see(spaces, %{"list" => "."}) == "plan.txt"
    assert see(spaces, %{"find" => "fly"}) == "plan.txt:1: fly on Sunday"
    assert see(spaces, %{"read" => ".token"}) =~ "is not there"
    assert see(spaces, %{"read" => ".cache/a.txt"}) =~ "is not there"
  end

  test "a folder that holds the home folder is none to read" do
    home = Ontic.Paths.home()
    assert Reads.open([home, Path.dirname(home), "/", "/not/there"]) == []
  end

  test "a secret is struck out, and what cannot be checked stays out", %{repo: repo} do
    put!(repo, "lib/key.ex", "a ghp_ kite\n")
    spaces = Reads.open([repo])

    ToolsHelpers.use_secrets(impl: Ontic.FoundSecrets)
    assert see(spaces, %{"read" => "lib/key.ex"}) =~ "a [redacted] kite"

    ToolsHelpers.unfinished_secrets()
    assert see(spaces, %{"read" => "lib/key.ex"}) =~ "could not check it for secrets"
    refute see(spaces, %{"find" => "kite"}) =~ "ghp_"
  end

  test "a request nobody knows reads nothing", %{repo: repo} do
    for request <- [%{}, "ls", %{"read" => 1}, %{"find" => ""}, %{"run" => "ls"}],
        do: assert(see(Reads.open([repo]), request) =~ "does not know")
  end
end
