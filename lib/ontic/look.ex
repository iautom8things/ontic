defmodule Ontic.Look do
  @moduledoc """
  The look as data: 208 typed `--o-` tokens and their immutable versions.
  Only this module writes look tokens, versions and preset revisions, and only
  through `Ontic.Ledger.transact/4`, so every version is one change by its
  actor with `change_rows` keeping each token's old row.

  Every write takes the `expected_version` its caller last saw and returns
  `{:error, {:stale, current}}` when the look has moved on. Writes run one at
  a time under an advisory lock, so the check holds until commit.

    * `set/4` refuses a change that names an unknown or seed-only token or
      breaks a type's grammar (`Ontic.Look.Grammar`), writing nothing. A
      value outside its token's bounds commits and comes back as a warning
      (`Ontic.Look.Bounds`).
    * `undo/3` of vN puts back every token vN changed, only when each still
      holds the value vN set. Otherwise `{:error, {:changed_by, m}}` names the
      latest version still standing that changed one of those values, and
      nothing is written. An undo and the version it undid cancel out, so
      neither stands.
    * `restore/3` to vN walks every token changed after vN back to its value
      as of vN. Restore to v1 yields the seed.

  Every write that commits, a set, an Undo or a Restore, returns its
  warnings: the bounds warnings of the values it set, each declared
  color pair (`Ontic.Look.Pairs`) touching a token it changed that now sits
  under its floor in either theme, and each rule of the thread's rhythm
  (`Ontic.Look.Rhythm`) reading a token it changed that the look now
  breaks. A warning never stops a change.

  None of them refreshes the cache or broadcasts: `Ontic.Ledger.Listener`
  does both when the change commits. A refusal reads well through
  `message/2`.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Ledger, Repo}
  alias Ontic.Look.{Bounds, Grammar, Pairs, Rhythm, Seed, Token, Version}

  @keys ["light", "dark", "value"]
  @key_atoms %{"light" => :light, "dark" => :dark, "value" => :value}
  # Look writes take this transaction-scoped advisory lock, one at a time.
  @lock 7_041_617
  @revisions {"look_preset_revisions", Version}

  @type wanted :: %{token: String.t(), values: %{String.t() => String.t()}}
  @type result :: %{
          version: Version.t(),
          change: Ledger.Change.t(),
          warnings: [Bounds.warning() | Pairs.warning()]
        }
  @type error ::
          {:stale, pos_integer()}
          | {:invalid, [%{token: term(), reason: String.t()}]}
          | {:changed_by, pos_integer()}
          | {:no_version, integer()}
          | :seed_version
          | :no_change
          | :unknown_preset
          | {:screen_unfinished, [String.t()], String.t()}

  ## Reads

  @doc "The newest version number."
  @spec version() :: pos_integer() | nil
  def version, do: Repo.one(from v in Version, select: max(v.n))

  @doc """
  Every token, in seed order. look_tokens refuses a delete, so a token the
  seed retired (fs-body-sm) keeps its row there, and no reader sees it.
  """
  @spec tokens() :: [Token.t()]
  def tokens, do: Token |> Repo.all() |> live()

  @doc """
  The canvas the look paints at night: the home-screen app's launch and theme
  color (`OnticWeb.ManifestController`), so a launch at night opens on the night
  look, not a white flash.
  """
  @spec night_canvas() :: String.t()
  def night_canvas do
    %{dark: dark} = Repo.get(Token, "canvas") || Seed.get("canvas")
    dark
  end

  @doc "The newest version number and every token, read in one statement."
  @spec snapshot() :: {pos_integer() | nil, [Token.t()]}
  def snapshot do
    rows = Repo.all(from t in Token, select: {fragment("(SELECT max(n) FROM look_versions)"), t})
    version = with [{n, _token} | _] <- rows, do: n, else: (_ -> nil)
    {version, rows |> Enum.map(&elem(&1, 1)) |> live()}
  end

  defp live(rows),
    do: rows |> Enum.filter(&Seed.get(&1.name)) |> Enum.sort_by(&Seed.index(&1.name))

  @doc "Version `n`, or nil."
  @spec get_version(integer()) :: Version.t() | nil
  def get_version(n), do: Repo.one(from v in latest_versions(), where: v.n == ^n)

  @doc "The version a change wrote, or nil."
  @spec version_for_change(String.t()) :: Version.t() | nil
  def version_for_change(change_id) do
    Repo.get_by(Version, change_id: change_id) || Repo.get_by(@revisions, change_id: change_id)
  end

  defp latest_versions do
    revisions = from(v in @revisions, select: v)
    all = Ecto.Query.subquery(from v in Version, union_all: ^revisions)

    newer =
      from r in @revisions, where: r.n == parent_as(:v).n and r.revision > parent_as(:v).revision

    Ecto.Query.subquery(from v in all, as: :v, where: not exists(newer))
  end

  @doc "The newest versions first."
  @spec history(pos_integer()) :: [Version.t()]
  def history(limit \\ 50),
    do: Repo.all(from v in latest_versions(), order_by: [desc: v.n], limit: ^limit)

  @doc """
  For each of `versions`, the version that replaced it, or nil while it
  still applies: the m an `undo/3` of it would answer with
  `{:error, {:changed_by, m}}`, read without writing. A change card reads
  "Replaced by vM" with Undo off while it is set, and Applied with Undo
  once vM is undone. v1, the seed, set every token, so it is replaced by
  the newest standing version that changed a value it set, and applies
  again once the look is back at the seed.
  """
  @spec replaced_by([Version.t()], [Token.t()] | {:latest, [Token.t()]} | nil) ::
          %{pos_integer() => pos_integer() | nil}
  def replaced_by(versions, tokens \\ nil)

  def replaced_by([], _tokens), do: %{}

  # The history query already returned every version newer than its last row.
  def replaced_by([_ | _] = history, {:latest, tokens}),
    do: replacements(history, history, tokens)

  def replaced_by(versions, tokens) do
    oldest = Enum.min_by(versions, & &1.n)
    later = Repo.all(from v in latest_versions(), where: v.n > ^oldest.n, order_by: [desc: v.n])

    replacements(versions, later ++ [oldest], tokens || Repo.all(Token))
  end

  defp replacements(versions, [current | _] = history, tokens) do
    rows = Map.new(tokens, &{&1.name, &1})
    wanted = MapSet.new(versions, & &1.n)

    state = %{canceled: MapSet.new(), by_token: %{}, original: %{}, replaced: %{}}

    Enum.reduce(history, state, fn version, state ->
      diff = changed(version.diff)

      state =
        if MapSet.member?(wanted, version.n) do
          {by_token, replacement} = replacement(version, diff, rows, state, current.n)
          %{state | by_token: by_token, replaced: Map.put(state.replaced, version.n, replacement)}
        else
          state
        end

      index_version(state, version, diff, MapSet.member?(wanted, 1))
    end).replaced
  end

  defp replacement(version, diff, rows, state, newest) do
    values =
      if version.n == 1,
        do: state.original,
        else: for({name, key, [_from, to]} <- diff, do: {{name, key}, to})

    Enum.reduce(values, {state.by_token, nil}, fn {{name, key} = pair, value}, {index, blame} ->
      if holds_other?(rows[name], key, value) do
        {queue, culprit} = standing(Map.get(index, pair, :queue.new()), version.n)
        blame = max(blame || 0, culprit || 0)
        {Map.put(index, pair, queue), blame}
      else
        {index, blame}
      end
    end)
    |> case do
      {index, 0} -> {index, newest}
      answer -> answer
    end
  end

  # An undo with a target in the scanned range cancels both versions.
  # Until the sweep reaches that target, the undo itself can still be blamed.
  defp index_version(state, version, diff, track_original?) do
    original =
      if track_original? do
        Enum.reduce(diff, state.original, fn {name, key, _values}, acc ->
          field = @key_atoms[key]

          case Seed.get(name) do
            %{^field => value} when value != nil -> Map.put_new(acc, {name, key}, value)
            _ -> acc
          end
        end)
      else
        state.original
      end

    %{canceled: canceled, by_token: index} = state

    if MapSet.member?(canceled, version.n) do
      %{state | original: original}
    else
      target = version.undoes

      expires =
        if is_integer(target) and not MapSet.member?(canceled, target), do: target, else: 0

      canceled = if expires > 0, do: MapSet.put(canceled, expires), else: canceled

      index =
        Enum.reduce(diff, index, fn {name, key, _values}, acc ->
          candidate = {version.n, expires}

          Map.update(
            acc,
            {name, key},
            :queue.in(candidate, :queue.new()),
            &:queue.in(candidate, &1)
          )
        end)

      %{state | original: original, canceled: canceled, by_token: index}
    end
  end

  # Each outdated candidate leaves the queue once across the whole history.
  defp standing(queue, n) do
    case :queue.out(queue) do
      {{:value, {_version, expires}}, rest} when expires > n -> standing(rest, n)
      {{:value, {version, _expires} = candidate}, rest} -> {:queue.in_r(candidate, rest), version}
      {:empty, _queue} -> {queue, nil}
    end
  end

  defp holds_other?(nil, _key, _value), do: false
  defp holds_other?(token, key, value), do: Map.fetch!(token, @key_atoms[key]) != value

  ## Writes

  @doc """
  Sets token values as `actor`, when the look is still at
  `expected_version`.

  `changes` is a list of maps with a `token` and its `light` and `dark`
  values, or one shared `value`; a value may be given as `[from, to]`, and
  the from is ignored, since each from is read at commit. `meta` is the
  `what` as a string, or a map or keyword list with `what`, `ask` and `via`.

  Returns `{:ok, %{version: version, change: change, warnings: warnings}}`
  or `{:error, error}`.
  """
  @spec set(Ledger.actor(), [map()], String.t() | map() | keyword(), pos_integer()) ::
          {:ok, result()} | {:error, error()}
  def set(actor, changes, meta, expected_version),
    do: set(actor, changes, meta, expected_version, [])

  @doc "Writes a look change. A preset can coalesce with the latest preset within the given seconds."
  @spec set([map()], keyword()) :: {:ok, result()} | {:error, error()}
  def set(changes, opts) do
    set(
      Keyword.get(opts, :actor, :owner),
      changes,
      Keyword.get(opts, :meta, %{}),
      Keyword.fetch!(opts, :expected_version),
      opts
    )
  end

  defp set(actor, changes, meta, expected_version, opts) do
    with {:ok, wanted} <- validate(changes) do
      meta = meta(meta, "Changed " <> Enum.map_join(wanted, ", ", & &1.token), "direct")

      values =
        for %{token: name, values: values} <- wanted,
            {key, value} <- values,
            into: %{},
            do: {{name, key}, {Token, @key_atoms[key], value}}

      write(actor, meta, expected_version, [texts: values], fn change, current ->
        with :ok <- unredacted(wanted, change.texts) do
          previous = coalesce_version(current, change, meta, opts[:coalesce])
          commit(change, current, wanted, meta, %{previous: previous})
        end
      end)
    end
  end

  @doc """
  Applies the night look `key` (`Ontic.Look.Presets`) as one version, when
  the look is still at `expected_version`: the dark value of each preset
  token, through `set/4`, with "Night look changed to <name>" as its what and "preset" as
  its route. The day values stay as they are. Options: `:actor` (default
  `:owner`), `:via`, `:ask`.

  Returns what `set/4` returns, `{:error, :no_change}` when the look
  already holds the preset, and `{:error, :unknown_preset}` for a key no
  preset has.
  """
  @spec apply_preset(String.t(), pos_integer(), keyword()) ::
          {:ok, result()} | {:error, error() | :unknown_preset}
  def apply_preset(key, expected_version, opts \\ []) do
    case Ontic.Look.Presets.get(key) do
      nil ->
        {:error, :unknown_preset}

      preset ->
        meta = %{
          what: "Night look changed to #{preset.name}",
          ask: opts[:ask],
          via: opts[:via] || "preset"
        }

        set(
          Ontic.Look.Presets.changes(preset),
          actor: Keyword.get(opts, :actor, :owner),
          meta: meta,
          expected_version: expected_version,
          coalesce: Keyword.get(opts, :coalesce, 600)
        )
    end
  end

  @doc """
  Undoes version `n` with a new version, when the look is still at
  `expected_version` and every token `n` changed still holds the value it
  set. Options: `:actor` (default `:owner`), `:via`, `:ask`.
  """
  @spec undo(pos_integer(), pos_integer(), keyword()) :: {:ok, result()} | {:error, error()}
  def undo(n, expected_version, opts \\ []) do
    case get_version(n) do
      nil ->
        {:error, {:no_version, n}}

      %Version{n: 1} ->
        {:error, :seed_version}

      target ->
        meta = %{what: "Undid v#{n}", ask: opts[:ask], via: opts[:via] || "undo"}
        actor = Keyword.get(opts, :actor, :owner)

        opts = [undoes_change_id: target.change_id]

        write(actor, meta, expected_version, opts, fn change, current ->
          case get_version(n) do
            %{id: id} when id == target.id -> revert(change, current, target, meta)
            _ -> {:error, {:stale, current}}
          end
        end)
    end
  end

  # Puts back what `target` changed, unless a later version moved one of
  # its values.
  defp revert(change, current, %Version{n: n, diff: diff} = version, meta) do
    rows = rows(Version.tokens(version))

    moved =
      for {name, key, [_from, to]} <- changed(diff),
          Map.fetch!(rows[name], @key_atoms[key]) != to,
          do: {name, key}

    case moved do
      [] -> commit(change, current, reverse(diff), meta, %{undoes: n})
      moved -> {:error, {:changed_by, last_to_change(n, moved) || current}}
    end
  end

  @doc """
  Restores the look as of version `n` with a new version, when the look is
  still at `expected_version`. Options: `:actor` (default `:owner`),
  `:via`, `:ask`.
  """
  @spec restore(pos_integer(), pos_integer(), keyword()) :: {:ok, result()} | {:error, error()}
  def restore(n, expected_version, opts \\ []) do
    meta = %{what: restored(n), ask: opts[:ask], via: opts[:via] || "restore"}

    write(
      Keyword.get(opts, :actor, :owner),
      meta,
      expected_version,
      [restores_ref: "look_versions:#{n}"],
      fn change, current ->
        if n < 1 or n > current do
          {:error, {:no_version, n}}
        else
          commit(change, current, values_as_of(n), meta, %{restores: n})
        end
      end
    )
  end

  @doc """
  How a version's change reads in History and on the look toast: "Starting
  look" for v1, "Undid vN" for an Undo, "Restored vN" or "Restored the
  starting look" for a Restore, and the stored what for any other change.
  The words come from code, so rows stored with older wording read the same
  as new ones without touching `look_versions`.
  """
  @spec title(Version.t()) :: String.t()
  def title(%Version{n: 1}), do: "Starting look"
  def title(%Version{undoes: n}) when is_integer(n), do: "Undid v#{n}"
  def title(%Version{restores: n}) when is_integer(n), do: restored(n)
  def title(%Version{what: what}), do: what

  defp restored(1), do: "Restored the starting look"
  defp restored(n), do: "Restored v#{n}"

  @doc "A refusal as a sentence for a person or an agent; `n` is the version acted on."
  @spec message(error(), integer() | nil) :: String.t()
  def message(error, n \\ nil)

  def message({:changed_by, m}, n),
    do:
      "v#{m} changed some of the same values after v#{n}. " <>
        "Undo v#{m} first, or restore v#{n - 1} to go back to before v#{n}."

  def message({:stale, current}, _n),
    do: "The look changed to v#{current} first. Check History, then try again."

  def message({:invalid, problems}, _n), do: Enum.map_join(problems, " ", & &1.reason)
  def message({:no_version, n}, _n), do: "There is no v#{n}."

  def message(:seed_version, _n),
    do: "v1 is the starting look. There is nothing before it to undo."

  def message(:no_change, _n), do: "The look already has those values."
  def message(:unknown_preset, _n), do: "There is no night look by that name."

  def message({:screen_unfinished, _fields, _why}, _n),
    do: "The secret check did not finish. Try again."

  @doc """
  Checks a list of changes without writing: `{:ok, wanted}` or
  `{:error, {:invalid, problems}}`, each problem naming its token and the
  reason.
  """
  @spec validate([map()]) :: {:ok, [wanted()]} | {:error, error()}
  def validate([]), do: {:error, :no_change}

  def validate(changes) when is_list(changes) do
    wanted = changes |> Enum.map(&parse/1) |> merge()

    case Enum.flat_map(wanted, &problems/1) do
      [] -> {:ok, wanted}
      problems -> {:error, {:invalid, problems}}
    end
  end

  ## Internals

  # One ledger change holding one version, with the ask and the what screened
  # for an agent actor. Inside, the lock comes first, then the
  # expected_version check, then `fun`, so nothing is read before the check
  # can hold.
  defp write(actor, meta, expected_version, opts, fun) do
    texts =
      opts
      |> Keyword.get(:texts, %{})
      |> Map.merge(%{ask: {Version, :ask, meta.ask}, what: {Version, :what, meta.what}})

    locked = fn change ->
      Repo.advisory_lock_int!(@lock)

      case version() do
        ^expected_version -> fun.(change, expected_version)
        current -> {:error, {:stale, current}}
      end
    end

    case Ledger.transact(actor, meta.what, locked, Keyword.put(opts, :texts, texts)) do
      {:ok, {_change, result}} -> {:ok, result}
      {:error, _reason} = error -> error
    end
  end

  defp commit(change, current, wanted, meta, extra) do
    rows = rows(Enum.map(wanted, & &1.token))

    case for(
           %{token: name, values: values} <- wanted,
           entry = diff_entry(name, rows[name], values),
           do: entry
         ) do
      [] ->
        {:error, :no_change}

      diff ->
        previous = extra[:previous]

        version =
          %Version{
            n: if(previous, do: previous.n, else: current + 1),
            revision: if(previous, do: previous.revision + 1, else: 0),
            inserted_at: previous && previous.inserted_at,
            change_id: change.id,
            who: Ledger.who(change),
            what: Map.get(change.texts, :what, meta.what),
            ask: Map.get(change.texts, :ask, meta.ask),
            via: meta.via,
            diff: if(previous, do: coalesced_diff(previous.diff, diff), else: diff),
            undoes: extra[:undoes],
            restores: extra[:restores]
          }
          |> Ecto.put_meta(source: if(previous, do: elem(@revisions, 0), else: "look_versions"))
          |> Repo.insert!()

        Enum.each(diff, &update_token/1)
        {:ok, %{version: version, change: change, warnings: warnings(diff, rows)}}
    end
  end

  defp coalesce_version(current, change, %{via: "preset", ask: nil}, seconds)
       when is_integer(seconds) and seconds > 0 and current > 1 do
    who = Ledger.who(change)

    case get_version(current) do
      %{via: "preset", who: ^who, ask: nil, undoes: nil, restores: nil} = previous ->
        age = DateTime.diff(DateTime.utc_now(), previous.inserted_at, :second)
        if age < seconds, do: previous

      _ ->
        nil
    end
  end

  defp coalesce_version(_current, _change, _meta, _seconds), do: nil

  defp coalesced_diff(previous, diff) do
    previous
    |> Enum.concat(diff)
    |> Enum.reduce(%{}, fn %{"token" => name} = entry, acc ->
      values = Map.delete(entry, "token")

      Map.update(acc, name, values, fn saved ->
        Map.merge(saved, values, fn _key, [first, _], [_, last] -> [first, last] end)
      end)
    end)
    |> Enum.sort_by(fn {name, _} -> Seed.index(name) end)
    |> Enum.flat_map(fn {name, values} ->
      changed = Map.reject(values, fn {_key, [from, to]} -> from == to end)
      if changed == %{}, do: [], else: [Map.put(changed, "token", name)]
    end)
  end

  defp rows(names),
    do: Repo.all(from t in Token, where: t.name in ^names) |> Map.new(&{&1.name, &1})

  defp diff_entry(name, token, values) do
    entry =
      for {key, to} <- values,
          (from = Map.fetch!(token, @key_atoms[key])) != to,
          into: %{},
          do: {key, [from, to]}

    if entry == %{}, do: nil, else: Map.put(entry, "token", name)
  end

  defp update_token(%{"token" => name} = entry) do
    set = for key <- @keys, [_from, to] <- [entry[key]], do: {@key_atoms[key], to}
    Repo.update_all(from(t in Token, where: t.name == ^name), set: set)
  end

  # The bounds warnings of the values the diff set, then every pair the diff
  # touched that is under its floor and every rhythm rule it touched that
  # fails, read over the look as written.
  defp warnings(diff, rows) do
    look = Repo.all(Token)
    spacing = Enum.find_value(look, &(&1.name == "spacing" && &1.value))

    bounds =
      for %{"token" => name} = entry <- diff,
          token = rows[name],
          key <- @keys,
          [_from, to] <- [entry[key]],
          warning <- Bounds.check(name, to, token.min, token.max, spacing),
          do: Map.put(warning, :check, "bounds")

    values = Pairs.values(look)
    changed = Enum.map(diff, & &1["token"])

    bounds ++ Pairs.check(values, changed) ++ Rhythm.check(values, changed)
  end

  # Each {token, key, [from, to]} in a diff.
  defp changed(diff) do
    for entry <- diff, key <- @keys, [_from, _to] = values <- [entry[key]] do
      {entry["token"], key, values}
    end
  end

  defp reverse(diff) do
    for entry <- diff do
      %{
        token: entry["token"],
        values: for(key <- @keys, [from, _to] <- [entry[key]], into: %{}, do: {key, from})
      }
    end
  end

  # The latest version after n that changed one of the moved {token, key}
  # values and still stands, walking newest first. An undo of a version
  # after n and that version cancel out, so the walk passes over both. Each
  # version cancels with one undo at most: a second undo of it stands.
  defp last_to_change(n, moved) do
    from(v in latest_versions(), where: v.n > ^n, order_by: [desc: v.n])
    |> Repo.all()
    |> blame(n, moved, [])
  end

  defp blame([], _n, _moved, _undone), do: nil

  defp blame([%Version{n: m, undoes: undoes, diff: diff} | older], n, moved, undone) do
    cond do
      m in undone ->
        blame(older, n, moved, undone)

      is_integer(undoes) and undoes > n and undoes not in undone ->
        blame(older, n, moved, [undoes | undone])

      Enum.any?(changed(diff), fn {name, key, _values} -> {name, key} in moved end) ->
        m

      true ->
        blame(older, n, moved, undone)
    end
  end

  defp values_as_of(1) do
    for token <- Seed.tokens() do
      values =
        for {key, field} <- @key_atoms,
            value = Map.fetch!(token, field),
            value != nil,
            into: %{},
            do: {key, value}

      %{token: token.name, values: values}
    end
  end

  # Each token's value as of version n: walk the later versions newest first,
  # taking each from, so the oldest later change's from wins.
  defp values_as_of(n) do
    from(v in latest_versions(), where: v.n > ^n, order_by: [desc: v.n])
    |> Repo.all()
    |> Enum.flat_map(fn v ->
      for entry <- v.diff,
          key <- @keys,
          [from, _] <- [entry[key]],
          do: {entry["token"], key, from}
    end)
    |> Enum.reduce(%{}, fn {name, key, from}, acc ->
      Map.update(acc, name, %{key => from}, &Map.put(&1, key, from))
    end)
    |> Enum.sort_by(fn {name, _values} -> Seed.index(name) end)
    |> Enum.map(fn {name, values} -> %{token: name, values: values} end)
  end

  defp unredacted(wanted, texts) do
    problems =
      for %{token: name, values: values} <- wanted,
          {key, value} <- values,
          Map.get(texts, {name, key}, value) != value,
          do: %{
            token: name,
            reason:
              "The #{theme(key)} of #{name} held what looks like a secret, so nothing was stored."
          }

    if problems == [], do: :ok, else: {:error, {:invalid, problems}}
  end

  defp meta(what, default_what, default_via) when is_binary(what),
    do: meta(%{what: what}, default_what, default_via)

  defp meta(meta, default_what, default_via) when is_list(meta),
    do: meta(Map.new(meta), default_what, default_via)

  # A JSON body (POST /ops/look) gives string keys, a caller in code atoms.
  defp meta(meta, default_what, default_via) when is_map(meta) do
    field = fn key -> Map.get(meta, key) || Map.get(meta, Atom.to_string(key)) end
    %{what: field.(:what) || default_what, ask: field.(:ask), via: field.(:via) || default_via}
  end

  # A null or blank value counts as absent, as a strict-schema harness
  # sends every property.
  defp parse(change) when is_map(change) do
    change = Map.new(change, fn {key, value} -> {to_string(key), value} end)

    values =
      for key <- @keys,
          value <- [to_value(change[key])],
          value not in [nil, ""],
          into: %{},
          do: {key, value}

    {change["token"], values}
  end

  defp parse(_other), do: {nil, :malformed}

  defp to_value([_from, to]), do: to_value(to)
  defp to_value(value) when is_binary(value), do: String.trim(value)
  defp to_value(value), do: value

  # Later entries for the same token add to or replace earlier ones. A
  # malformed entry keeps its token malformed, whatever comes before or after.
  defp merge(parsed) do
    parsed
    |> Enum.reduce({[], %{}}, fn {name, values}, {order, acc} ->
      case acc do
        %{^name => earlier} when is_map(earlier) and is_map(values) ->
          {order, Map.put(acc, name, Map.merge(earlier, values))}

        %{^name => _earlier} ->
          {order, Map.put(acc, name, :malformed)}

        _new ->
          {[name | order], Map.put(acc, name, values)}
      end
    end)
    |> then(fn {order, acc} ->
      order |> Enum.reverse() |> Enum.map(&%{token: &1, values: acc[&1]})
    end)
  end

  defp problems(%{token: name, values: values}) do
    seed = is_binary(name) && Seed.get(name)

    cond do
      values == :malformed ->
        [%{token: nil, reason: "Each change is a map with a token and its values."}]

      !seed ->
        [%{token: name, reason: "There is no token named #{name}."}]

      seed.safe? ->
        [
          %{
            token: name,
            reason: "#{name} is locked, so no look change can hide Undo or Approve."
          }
        ]

      values == %{} ->
        [%{token: name, reason: "#{name} names no value to set."}]

      seed.value != nil and Map.keys(values) != ["value"] ->
        [%{token: name, reason: "#{name} takes one value for both themes."}]

      seed.value == nil and Map.has_key?(values, "value") ->
        [%{token: name, reason: "#{name} takes a light and a dark value."}]

      true ->
        for {key, value} <- values,
            {:error, why} <- [Grammar.check(seed.type, value)],
            do: %{token: name, reason: refusal(why, name, key, value, seed.type)}
    end
  end

  defp refusal(:refused, name, key, _value, _type),
    do: "The #{theme(key)} of #{name} holds a character a token cannot hold."

  defp refusal(:not_text, name, key, _value, _type),
    do: "The #{theme(key)} of #{name} is not text."

  defp refusal(:mismatch, name, key, value, type),
    do: "The #{theme(key)} of #{name}, #{value}, is not a #{Grammar.label(type)}."

  defp theme("light"), do: "day value"
  defp theme("dark"), do: "night value"
  defp theme("value"), do: "value"
end
