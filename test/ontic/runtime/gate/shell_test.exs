defmodule Ontic.Runtime.Gate.ShellTest do
  # The gate reads a word as the shell does, or says that it does not know it.
  use ExUnit.Case, async: true

  alias Ontic.Runtime.Gate.Shell

  @moduletag :runtime

  @env %{"HOME" => "/h/me", "V" => "val"}
  @pieces ~w(a b 1 - / . ~ = { } , ^ # $ [ ] ! : % + @ ' " \\ HOME V é _) ++ [" ", "(", ")", "\r"]

  @tag spec: "ontic.runtime.floor.plain_reads"
  test "what the gate takes for plain words, bash gives to the program" do
    # The same 20,000 texts on every run.
    state = :rand.seed_s(:exsss, {1, 2, 3})

    {texts, _state} =
      Enum.map_reduce(1..20_000, state, fn _n, state ->
        {length, state} = :rand.uniform_s(8, state)

        Enum.map_reduce(1..length, state, fn _n, state ->
          {n, state} = :rand.uniform_s(length(@pieces), state)
          {Enum.at(@pieces, n - 1), state}
        end)
      end)

    plain =
      for text <- texts |> Enum.map(&Enum.join/1) |> Enum.uniq(),
          words = plain(text),
          do: {text, words}

    plain = Enum.take(plain, 400)
    assert length(plain) == 400

    dir = Ontic.TestTmp.dir!("gate-shell")
    script = Path.join(dir, "words.sh")

    File.write!(script, [
      "HOME=/h/me V=val\np() { printf '[%s]' \"$@\"; }\n",
      for({text, _words} <- plain, do: ["(eval ", quoted("p " <> text), ") 2>&-; printf '\\0'\n"])
    ])

    {out, 0} = System.cmd("bash", ["--norc", "--noprofile", script], cd: dir)

    for {{text, words}, got} <- Enum.zip(plain, String.split(out, <<0>>)),
        # Bash runs nothing of a text that it cannot read.
        got != "",
        do: assert({text, String.replace(got, "[~", "[./~")} == {text, words})
  end

  @tag spec: "ontic.runtime.floor.plain_reads"
  test "braces make the words that the shell makes of them" do
    assert words("p a/{b,c}.ex {1,2}{x,}") == ~w(p a/b.ex a/c.ex 1x 1 2x 2)
    assert words("p '{a,b}' \\{a,b") == ["p", "{a,b}", "{a,b"]

    for text <- ["{a..c}", "{a,{b,c}}", "{,a}", "{a,b", "{a b,c}", String.duplicate("{a,b}", 8)],
        do: assert(words("p " <> text) == :unknown, text)
  end

  @tag spec: "ontic.runtime.floor.plain_reads"
  test "two parentheses that open a command are arithmetic and no groups" do
    for text <- ["((1))", "ls && ((1)) # a", "if ((1)); then ls; fi", "(\\\n(1))"],
        do: assert(Shell.parse(text) == :error, text)

    assert {:ok, [_, _]} = Shell.parse("(ls; (pwd))")
  end

  defp plain(text) do
    with [_p, _word | _] = words <- words("p " <> text),
         do: Enum.map_join(tl(words), &"[#{home(&1)}]"),
         else: (_ -> nil)
  end

  defp words(text) do
    case Shell.parse(text, @env) do
      {:ok, [%{words: words}]} ->
        if Enum.any?(words, &(&1.dynamic? or &1.glob?)),
          do: :unknown,
          else: Enum.map(words, & &1.text)

      _other ->
        :unknown
    end
  end

  # The gate leaves a ~ for the home, and writes ./~ for a folder of that name.
  defp home("~" <> rest), do: "/h/me" <> rest
  defp home(word), do: word

  defp quoted(text), do: "'" <> String.replace(text, "'", "'\\''") <> "'"
end
