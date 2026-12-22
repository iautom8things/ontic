defmodule Ontic.Look.Cache do
  @moduledoc """
  The compiled CSS of the newest committed look version, in persistent_term,
  so every page render reads it without a query. `Ontic.Ledger.Listener`
  warms it once it is listening at boot and refreshes it on every committed
  look change; nothing else writes it. `current(default?: true)` returns the
  seed's CSS for a `?look=default` page load.
  """
  require Logger

  alias Ontic.Look
  alias Ontic.Look.{CSS, Seed}

  @key {__MODULE__, :current}
  @seed %{version: nil, css: CSS.compile(Seed.tokens()), seed?: true}

  @type entry :: %{version: pos_integer() | nil, css: String.t(), seed?: boolean()}

  @doc "The newest version and its CSS, or the seed's with `default?: true`."
  @spec current(keyword()) :: entry()
  def current(opts \\ []) do
    if Keyword.get(opts, :default?, false), do: @seed, else: :persistent_term.get(@key, @seed)
  end

  @doc "Reads the newest version and stores its CSS."
  @spec refresh() :: entry()
  def refresh do
    {version, tokens} = Look.snapshot()
    entry = %{version: version, css: CSS.compile(tokens), seed?: false}
    :persistent_term.put(@key, entry)
    entry
  end

  @doc """
  Whether the cache holds a version read from the store, as it does once
  `Ontic.Ledger.Listener` has warmed it at boot. False before that, and while
  `warm/0` serves the seed because the store was unreadable. /healthz fails
  a deploy on false (`Ontic.Ops.Health`).
  """
  @spec loaded?() :: boolean()
  def loaded?, do: match?(%{seed?: false}, :persistent_term.get(@key, nil))

  @doc """
  Refreshes at boot. When the look tables cannot be read, as before the
  first migration, pages get the seed's CSS and a warning is logged.
  """
  @spec warm() :: entry()
  def warm do
    refresh()
  rescue
    error ->
      Logger.warning(
        "Ontic.Look.Cache: serving the seed look, the store is unreadable: " <>
          Exception.message(error)
      )

      :persistent_term.put(@key, @seed)
      @seed
  end
end
