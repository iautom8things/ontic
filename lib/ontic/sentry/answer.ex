defmodule Ontic.Sentry.Answer do
  @moduledoc """
  Reads the entries of an answer to a question about Sentry issues (ontic.sentry.answered). It is
  pure but for the check of a note for secrets. An entry that is wrong comes back with `error`, a
  sentence, so the others still count.
  """
  alias Ontic.Secrets

  @fields %{
    "have_it" => ~w(pr ticket deployed same_as note),
    "start_agent" => ~w(same_as note),
    "noise" => ~w(most_per_hour days note),
    "later" => ~w(hours next_release note)
  }
  @answers ~w(have_it start_agent noise later)
  @most_entries 12
  @note 500

  @typedoc "`incident` is Sentry's own short id."
  @type t :: %{required(:incident) => String.t() | nil, optional(atom()) => term()}

  @doc "The entries, each checked for itself."
  @spec read(term()) :: {:ok, [t()]} | {:error, String.t()}
  def read([_ | _] = answers) when length(answers) <= @most_entries,
    do: {:ok, Enum.map(answers, &entry/1)}

  def read([]), do: {:error, "answers is empty. Give one entry for each issue."}

  def read([_ | _]),
    do: {:error, "A question has at most #{@most_entries} issues, so more entries can't fit it."}

  def read(_none), do: {:error, "answers must be a list with one entry for each issue."}

  defp entry(%{"incident" => name, "answer" => answer} = given)
       when is_binary(name) and answer in @answers do
    fields = @fields[answer]
    base = %{incident: name |> String.trim() |> String.upcase(), answer: known(answer)}

    with [] <- Map.keys(given) -- ["incident", "answer" | fields],
         {:ok, entry} <- fields(fields, given, base),
         :ok <- fits(entry) do
      entry
    else
      [field | _] -> wrong(base, given, "#{answer} takes no #{inspect(field)}.")
      {:error, why} -> wrong(base, given, why)
    end
  end

  defp entry(%{"incident" => name}) when is_binary(name),
    do: %{
      incident: name |> String.trim() |> String.upcase(),
      error: "answer must be one of #{Enum.join(@answers, ", ")}."
    }

  defp entry(_other), do: %{incident: nil, error: "each entry needs incident and answer."}

  # It still says what it goes together with, so that is not written without it.
  defp wrong(base, given, why) do
    case field("same_as", given["same_as"]) do
      {:ok, "" <> _ = name} -> Map.merge(base, %{error: why, same_as: name})
      _none -> Map.put(base, :error, why)
    end
  end

  defp known("have_it"), do: :have_it
  defp known("start_agent"), do: :start_agent
  defp known("noise"), do: :noise
  defp known("later"), do: :later

  defp fields(fields, given, base) do
    Enum.reduce_while(fields, {:ok, base}, fn field, {:ok, entry} ->
      case field(field, given[field]) do
        {:ok, nil} -> {:cont, {:ok, entry}}
        {:ok, value} -> {:cont, {:ok, Map.put(entry, String.to_existing_atom(field), value)}}
        {:error, why} -> {:halt, {:error, why}}
      end
    end)
  end

  defp field("days", nil), do: {:ok, 90}
  defp field("most_per_hour", nil), do: {:ok, 50}
  defp field(_field, nil), do: {:ok, nil}
  defp field("pr", n), do: whole("pr", n, 1..9_999_999)
  defp field("hours", n), do: whole("hours", n, 1..336)
  defp field("days", n), do: whole("days", n, 1..365)
  defp field("most_per_hour", n), do: whole("most_per_hour", n, 1..1_000_000)

  defp field(flag, value) when flag in ~w(deployed next_release) do
    if is_boolean(value),
      do: {:ok, value || nil},
      else: {:error, "#{flag} must be true or false."}
  end

  defp field("ticket", id) do
    if is_binary(id) and id =~ ~r/\A[A-Za-z0-9][A-Za-z0-9._-]{0,99}\z/,
      do: {:ok, id},
      else: {:error, "ticket must be a ticket's id."}
  end

  defp field("same_as", name) do
    if is_binary(name) and String.trim(name) != "",
      do: {:ok, name |> String.trim() |> String.upcase()},
      else: {:error, "same_as must be the id of another issue."}
  end

  defp field("note", note) when is_binary(note) do
    note = String.trim(note)

    if String.length(note) > @note do
      {:error, "note is longer than #{@note} characters."}
    else
      case Secrets.screen(note) do
        :clean -> {:ok, note}
        {:found, findings} -> {:ok, Secrets.redact(note, findings)}
        {:error, _why} -> {:error, "note could not be checked for secrets. Try again."}
      end
    end
  end

  defp field("note", _other), do: {:error, "note must be text."}

  defp whole(name, n, first..last//_ = range) do
    if is_integer(n) and n in range,
      do: {:ok, n},
      else: {:error, "#{name} must be a whole number from #{first} to #{last}."}
  end

  defp fits(%{answer: :later} = entry) do
    if entry[:hours] != nil != (entry[:next_release] == true),
      do: :ok,
      else: {:error, "later needs hours or next_release, and not both."}
  end

  defp fits(%{ticket: _id, same_as: _name}),
    do: {:error, "name a ticket or same_as, and not both."}

  defp fits(_entry), do: :ok
end
