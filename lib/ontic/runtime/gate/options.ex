defmodule Ontic.Runtime.Gate.Options do
  @moduledoc """
  The options with which rg, git, find, jq and tree only read (ontic.runtime.floor.plain_reads).
  An option that is not listed here may run a program or write a file, so it asks. So does one cut
  short, such as --outp, which git takes for the whole one.
  """

  @type spec :: %{
          flags: String.t(),
          values: String.t(),
          long: [String.t()],
          long_values: [String.t()]
        }
  @type parsed :: %{flags: [String.t()], values: [{String.t(), String.t()}], words: [String.t()]}

  # Flags stand alone. Values take the rest of their word or the next one.
  @rg %{
    flags: "isSwxvnNHIlcoqFPUu.0pVh",
    values: "ABCefgtTmjrMdE",
    long:
      ~w(ignore-case case-sensitive smart-case word-regexp line-regexp invert-match line-number
             no-line-number with-filename no-filename files-with-matches files-without-match count
             count-matches include-zero only-matching quiet fixed-strings pcre2 multiline
             multiline-dotall hidden no-hidden no-ignore no-ignore-vcs no-ignore-parent
             no-ignore-global no-ignore-dot unrestricted null pretty heading no-heading column
             no-column stats json vimgrep trim no-messages no-config files type-list help version
             text crlf byte-offset one-file-system passthru),
    long_values: ~w(after-context before-context context regexp file glob iglob type type-not
                    max-count threads replace max-columns max-depth maxdepth encoding color colors
                    sort sortr engine max-filesize context-separator)
  }

  @git_grep %{
    flags: "aIivwhHEGPFnlLzcopWqr0123456789",
    values: "ABCefm",
    long: ~w(cached text ignore-case word-regexp invert-match full-name extended-regexp
             basic-regexp perl-regexp fixed-strings line-number column files-with-matches name-only
             files-without-match null only-matching count color no-color break heading
             show-function function-context and or not all-match quiet recursive no-recursive),
    long_values: ~w(after-context before-context context max-depth max-count threads color)
  }

  @grep %{
    flags: "EFGPivywxcLlqsobHhnTUuZzaIrRSOpJV0123456789",
    values: "ABCefmdD",
    long: ~w(extended-regexp fixed-strings basic-regexp perl-regexp ignore-case no-ignore-case
             invert-match word-regexp line-regexp count files-without-match files-with-matches
             quiet silent no-messages only-matching byte-offset with-filename no-filename
             line-number initial-tab null null-data text recursive dereference-recursive color
             colour line-buffered),
    long_values: ~w(regexp file max-count after-context before-context include exclude exclude-dir
                    exclude-from binary-files directories devices label color colour)
  }

  @git ~w(abbrev abbrev-commit abbrev-ref absolute-git-dir after ahead-behind all all-match always
          ancestry-path author author-date-order batch batch-check before binary boundary branch
          branches cached candidates cc check cherry cherry-mark cherry-pick children color color-words
          combined-all-paths committer compact-summary contains count date date-order decorate
          deleted diff-algorithm diff-filter dirstat dirty email eol error-unmatch exact-match exclude
          exclude-standard exit-code extended-regexp find-copies find-copies-harder find-renames
          first-parent fixed-strings follow fork-point format full-history full-index full-name
          full-tree function-context git-common-dir git-dir graph grep group hash heads histogram
          ignore-all-space ignore-blank-lines ignore-case ignore-cr-at-eol ignore-space-at-eol
          ignore-space-change ignored ignore-submodules incremental independent inter-hunk-context
          invert-grep is-ancestor is-bare-repository is-inside-git-dir is-inside-work-tree
          left-only left-right line-porcelain long match max-count max-parents merge-base merges minimal
          min-parents modified name-only name-status no-abbrev no-abbrev-commit no-color
          no-decorate no-ext-diff no-merges no-patch no-prefix no-renames no-textconv no-walk not
          null numbered numstat object-only objects octopus oneline others parents patch
          patch-with-stat path-format patience perl-regexp pickaxe-all pickaxe-regex porcelain
          pretty quiet raw relative remotes reverse right-only root shortstat short show-cdup
          show-email show-name show-number show-prefix show-pulls show-stash
          show-superproject-working-tree show-toplevel simplify-by-decoration since skip staged
          stage stat stat-count stat-width summary symbolic symbolic-full-name tags text topo-order
          unified unmerged until untracked-files verify word-diff word-diff-regex)

  @find ~w(H L P E s x d name iname path ipath wholename iwholename regex iregex regextype lname
           ilname type xtype maxdepth mindepth depth mount xdev size empty newer anewer cnewer mtime
           mmin atime amin ctime cmin perm user group uid gid nouser nogroup links inum samefile
           readable writable executable true false not a and o or print print0 printf ls prune quit
           daystart follow noleaf)

  @jq ~w(raw-output raw-output0 compact-output null-input slurp sort-keys exit-status join-output
         ascii-output color-output monochrome-output raw-input seq stream stream-errors tab indent
         arg argjson args jsonargs slurpfile rawfile unbuffered)

  @tree ~w(noreport gitignore dirsfirst filesfirst filelimit charset prune du si sort timefmt
           matchdirs ignore-case inodes device)

  @doc "Whether each option among the `args` of `name` is one that only reads."
  @spec read?(String.t(), [String.t()]) :: boolean()
  def read?("rg", args), do: parse("rg", args) != :error
  def read?("git grep", args), do: parse("git grep", args) != :error

  def read?(name, args) do
    Enum.all?(args, &(not String.starts_with?(&1, "-") or known?(name, &1)))
  end

  # Behind a -- too: it can be the value of an option, and then the next word is an option.
  defp known?(_name, dashes) when dashes in ["-", "--"], do: true
  defp known?("git", "--" <> _ = arg), do: long(arg) in @git

  # A number, a limit or a text right behind its letter: -5, -U3, -M90%, -L1,20:a.ex, -Scall.
  defp known?("git", arg),
    do: arg =~ ~r/\A-(?:[abcdefghiklmnopqrstuvwxzBCDEFMPRW]+|[nlUMCBD]?\d+%?|[SGL].*)\z/s

  # -3 is a number for a test such as -mtime.
  defp known?("find", "-" <> name = arg),
    do: name in @find or arg =~ ~r/\A-(?:newer[aBcmt]{2}|\d+[a-zA-Z]?)\z/

  defp known?("jq", "--" <> _ = arg), do: long(arg) in @jq and not String.contains?(arg, "=")
  defp known?("jq", arg), do: arg =~ ~r/\A-[rcnsSejaCMR]+\z/
  defp known?("tree", "--" <> _ = arg), do: long(arg) in @tree
  defp known?("tree", arg), do: arg =~ ~r/\A-[adflxpsughDFiqNQrtcUvSACnXJLPI]+\d*\z/

  defp long("--" <> arg), do: arg |> String.split("=", parts: 2) |> hd()

  @doc "The options and the other words of `args`, or `:error` with an option that is not known."
  @spec parse(String.t(), [String.t()]) :: {:ok, parsed()} | :error
  def parse(name, args), do: parse(args, spec(name), %{flags: [], values: [], words: []})

  defp spec("rg"), do: @rg
  defp spec("git grep"), do: @git_grep
  defp spec("grep"), do: @grep

  defp parse([], _spec, acc), do: {:ok, %{acc | words: Enum.reverse(acc.words)}}

  defp parse(["--" | rest], _spec, acc),
    do: {:ok, %{acc | words: Enum.reverse(acc.words, rest)}}

  defp parse(["--" <> option | rest], spec, acc) do
    case {String.split(option, "=", parts: 2), rest} do
      {[name, value], _} ->
        value(name in spec.long_values, name, value, rest, spec, acc)

      {[name], [next | after_next]} ->
        if name in spec.long,
          do: parse(rest, spec, flag(acc, name)),
          else: value(name in spec.long_values, name, next, after_next, spec, acc)

      {[name], []} ->
        if name in spec.long, do: parse([], spec, flag(acc, name)), else: :error
    end
  end

  defp parse(["-" <> letters | rest], spec, acc) when letters != "",
    do: letters(letters, rest, spec, acc)

  defp parse([word | rest], spec, acc), do: parse(rest, spec, %{acc | words: [word | acc.words]})

  defp letters("", rest, spec, acc), do: parse(rest, spec, acc)

  defp letters(<<letter::utf8, more::binary>>, rest, spec, acc) do
    letter = <<letter::utf8>>

    cond do
      String.contains?(spec.flags, letter) ->
        letters(more, rest, spec, flag(acc, letter))

      more != "" ->
        value(String.contains?(spec.values, letter), letter, more, rest, spec, acc)

      rest != [] ->
        value(String.contains?(spec.values, letter), letter, hd(rest), tl(rest), spec, acc)

      true ->
        :error
    end
  end

  defp value(false, _name, _value, _rest, _spec, _acc), do: :error

  defp value(true, name, value, rest, spec, acc),
    do: parse(rest, spec, %{acc | values: [{name, value} | acc.values]})

  defp flag(acc, name), do: %{acc | flags: [name | acc.flags]}
end
