defmodule Ontic.Secrets do
  @moduledoc """
  Screens text for secrets before it lands anywhere history keeps it.

  A screen returns one of:

    * `:clean` - the scanner gave a verdict with no finding;
    * `{:found, findings}` - each finding is `%{kind: kind, start: start,
      length: length}`, a span in codepoints from the start of the text;
    * `{:error, reason}` - the scanner gave no usable verdict (odd output, an
      unexpected exit, no scanner to run), with a reason an agent can read;
    * `{:error, {:unfinished, reason}}` - the scan was cut short, killed by a
      signal or with no answer within the timeout, even when run once more.
      A caller that treats any error alike still may; `Ontic.Ledger`
      refuses the write on it.

  No result and no reason ever holds the screened text. Callers decide what a
  finding or a failure does; `Ontic.Ledger.transact/4` is the caller.

  The implementation comes from `config :ontic, Ontic.Secrets, impl: module`
  and falls back to the scanner for this distribution.
  """

  @type finding :: %{kind: String.t(), start: non_neg_integer(), length: pos_integer()}
  @type result ::
          :clean | {:found, [finding()]} | {:error, String.t() | {:unfinished, String.t()}}

  @callback screen(text :: String.t(), opts :: keyword()) :: result()

  @redacted "[redacted]"

  @doc "Screens `text` with the configured implementation."
  @spec screen(String.t(), keyword()) :: result()
  def screen(text, opts \\ []) when is_binary(text), do: impl().screen(text, opts)

  @doc """
  Replaces each finding's span in `text` with "[redacted]". Spans count
  codepoints. Overlapping spans are merged before replacement.
  """
  @spec redact(String.t(), [finding()]) :: String.t()
  def redact(text, findings) do
    findings
    |> Enum.map(&{&1.start, &1.start + &1.length})
    |> Enum.sort()
    |> merge([])
    |> Enum.reduce(String.to_charlist(text), fn {from, to}, chars ->
      {head, rest} = Enum.split(chars, from)
      head ++ String.to_charlist(@redacted) ++ Enum.drop(rest, to - from)
    end)
    |> List.to_string()
  end

  # Overlapping spans become one, and the result runs from the last span back,
  # so each replacement leaves the offsets before it intact.
  defp merge([], acc), do: acc

  defp merge([{from, to} | rest], [{f, t} | acc]) when from <= t,
    do: merge(rest, [{f, max(t, to)} | acc])

  defp merge([span | rest], acc), do: merge(rest, [span | acc])

  @doc false
  def impl do
    Ontic.Env.get(__MODULE__, [])[:impl] ||
      Application.get_env(:ontic, __MODULE__, [])[:impl] ||
      Ontic.Compat.HostDefaults.secret_scanner()
  end
end
