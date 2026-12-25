defmodule Ontic.Compat.LegacyOwner do
  @moduledoc """
  The owner's old tag, for rows, peers and callers that still use it.

  Releases through 0.1.6 stored the owner as `manuel` and a session they ended
  as `ended_by_manuel`. Ontic now stores only `owner` and `ended_by_owner`,
  and no other module knows the old spelling. An older release still writes
  it between a migration and the switch, after a rollback, and on a peer that
  has not updated.

  As an Ecto type it reads and writes only the current spelling. With
  `:values` the field is an enum. Without them it is text, and `:current`
  names the one word whose old spelling it renames:

      field :by, Ontic.Compat.LegacyOwner, values: [:owner, :agent]
      field :stop_reason, Ontic.Compat.LegacyOwner, current: "ended_by_owner"

  Cast, dump and load turn the old spelling of a value the field holds into
  the current one, so an old spelling never reaches Postgres and a stored one
  never reaches the code. Cast refuses any other value the field does not
  hold, and an atom for a text field.

  A query compares the stored text. `by_owner?/1` and `ended_by_owner?/1`
  match both spellings there.
  """
  use Ecto.ParameterizedType

  @old %{"owner" => "manuel", "ended_by_owner" => "ended_by_manuel"}
  @current %{
    "manuel" => "owner",
    "ended_by_manuel" => "ended_by_owner",
    manuel: :owner,
    ended_by_manuel: :ended_by_owner
  }

  @doc "The old spelling of `current`, for a migration that names it."
  def old(current), do: Map.fetch!(@old, current)

  @doc "`sql` with a placeholder for each quoted old spelling, for a generated file."
  def hide_old(sql) do
    Enum.reduce(@old, sql, fn {current, old}, sql ->
      String.replace(sql, "'#{old}'", "'{old:#{current}}'")
    end)
  end

  @doc "The SQL `hide_old/1` was given."
  def show_old(sql) do
    Enum.reduce(@old, sql, fn {current, old}, sql ->
      String.replace(sql, "'{old:#{current}}'", "'#{old}'")
    end)
  end

  @doc "Both stored spellings of `current`, for a query."
  def spellings(current), do: [current, old(current)]

  @doc "The current spelling of a word from a peer, a browser, a job or a caller."
  def current(word), do: Map.get(@current, word, word)

  @doc "The sender or actor kind a caller named: `:owner` for either spelling, atom or string."
  def sender(by) when by in [:owner, "owner", :manuel, "manuel"], do: :owner
  def sender(by), do: by

  @doc "The end reason a caller named: `:ended_by_owner` for either spelling, atom or string."
  def end_reason(reason)
      when reason in [:ended_by_owner, "ended_by_owner", :ended_by_manuel, "ended_by_manuel"],
      do: :ended_by_owner

  def end_reason(reason), do: reason

  @doc "In a query: `field` holds the owner's tag in either spelling."
  defmacro by_owner?(field) do
    quote do
      fragment("?", unquote(field)) in ^Ontic.Compat.LegacyOwner.spellings("owner")
    end
  end

  @doc "In a query: `field` holds the owner's end reason in either spelling."
  defmacro ended_by_owner?(field) do
    quote do
      fragment("?", unquote(field)) in ^Ontic.Compat.LegacyOwner.spellings("ended_by_owner")
    end
  end

  @impl Ecto.ParameterizedType
  def init(opts) do
    if opts[:values] do
      Ecto.Enum.init(opts)
    else
      current = Keyword.fetch!(opts, :current)
      _ = old(current)
      {:text, current}
    end
  end

  @impl Ecto.ParameterizedType
  def type({:text, _current}), do: :string
  def type(params), do: Ecto.Enum.type(params)

  @impl Ecto.ParameterizedType
  def cast(nil, _params), do: {:ok, nil}
  def cast(text, {:text, current}) when is_binary(text), do: {:ok, renamed(text, current)}
  def cast(_value, {:text, _current}), do: :error
  def cast(value, params), do: value |> current() |> Ecto.Enum.cast(params)

  @impl Ecto.ParameterizedType
  def load(nil, _loader, _params), do: {:ok, nil}

  def load(text, _loader, {:text, current}) when is_binary(text),
    do: {:ok, renamed(text, current)}

  def load(value, loader, params), do: value |> current() |> Ecto.Enum.load(loader, params)

  @impl Ecto.ParameterizedType
  def dump(nil, _dumper, _params), do: {:ok, nil}

  def dump(text, _dumper, {:text, current}) when is_binary(text),
    do: {:ok, renamed(text, current)}

  def dump(_value, _dumper, {:text, _current}), do: :error
  def dump(value, dumper, params), do: value |> current() |> Ecto.Enum.dump(dumper, params)

  # A text field renames only the old spelling of its own word.
  defp renamed(text, current), do: if(text == old(current), do: current, else: text)
end
