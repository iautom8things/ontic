defmodule Ontic.Terminals.QueryFilter do
  @moduledoc """
  Takes out of a terminal's output what asks the terminal to answer: its kind, the place of its
  cursor, its colors, its modes, or what is in the clipboard.

  The backend has a terminal of its own, which answers such a question already. Each browser that
  shows the same output would answer once more, and the program would read those answers as if
  somebody had typed them.

  The output comes in chunks that end anywhere. `filter/2` holds back a sequence that is not
  complete and looks at it again with the next chunk. What it holds is bounded: a longer one is no
  question and goes through.
  """

  @enforce_keys [:held]
  defstruct held: ""

  @opaque t :: %__MODULE__{held: binary()}

  @most_held 8_192

  @doc "A filter for the start of an output."
  @spec new() :: t()
  def new, do: %__MODULE__{held: ""}

  @doc "The part of `bytes` to show now, and the filter for what comes next."
  @spec filter(t(), binary()) :: {binary(), t()}
  def filter(%__MODULE__{held: held}, bytes) do
    {shown, held} = scan(held <> bytes, [])
    {IO.iodata_to_binary(shown), %__MODULE__{held: held}}
  end

  # A sequence starts with ESC, or with its one-character form, U+0090 to U+009D.
  defp scan(bytes, shown) do
    case :binary.match(bytes, ["\e", "\xC2"]) do
      :nomatch ->
        {[shown | bytes], ""}

      {at, _} ->
        <<before::binary-size(^at), rest::binary>> = bytes
        sequence([shown | before], rest)
    end
  end

  defp sequence(shown, rest) do
    case take(rest) do
      {:ok, taken, after_it} -> scan(after_it, [shown | taken])
      :more when byte_size(rest) <= @most_held -> {shown, rest}
      :more -> pass(shown, rest)
    end
  end

  # Too long for a question. Its first character goes, and the rest is read as text.
  defp pass(shown, <<first, rest::binary>>), do: scan(rest, [shown | <<first>>])

  defp take("\e[" <> rest = all), do: csi(all, 2, rest)
  defp take("\xC2\x9B" <> rest = all), do: csi(all, 2, rest)
  defp take("\e]" <> rest = all), do: string(all, 2, rest, &osc_query?/1)
  defp take("\xC2\x9D" <> rest = all), do: string(all, 2, rest, &osc_query?/1)
  defp take("\eP" <> rest = all), do: string(all, 2, rest, &dcs_query?/1)
  defp take("\xC2\x90" <> rest = all), do: string(all, 2, rest, &dcs_query?/1)
  # DECID, the old way to ask for the kind.
  defp take("\eZ" <> rest), do: {:ok, "", rest}
  defp take("\e"), do: :more
  defp take("\xC2"), do: :more
  defp take(<<first, rest::binary>>), do: {:ok, <<first>>, rest}

  ## CSI

  defp csi(all, head, rest) do
    size = csi_size(rest, 0)

    case rest do
      <<body::binary-size(^size), final, after_it::binary>> when final in 0x40..0x7E ->
        controls = for <<c <- body>>, c < 0x20, into: "", do: <<c>>
        body = for <<c <- body>>, c >= 0x20, into: "", do: <<c>>

        if csi_query?(body, final),
          do: {:ok, controls, after_it},
          else: {:ok, binary_part(all, 0, head + size + 1), after_it}

      <<_body::binary-size(^size), _broken_off, _::binary>> ->
        taken = head + size
        <<taken::binary-size(^taken), after_it::binary>> = all
        {:ok, taken, after_it}

      _ ->
        :more
    end
  end

  # Parameters, and the control characters a terminal acts on in between. ESC, CAN and SUB end it.
  defp csi_size(<<c, rest::binary>>, n)
       when c in 0x20..0x3F or (c < 0x20 and c not in [0x18, 0x1A, 0x1B]),
       do: csi_size(rest, n + 1)

  defp csi_size(_rest, n), do: n

  # Device attributes, and the place of the cursor or the state.
  defp csi_query?(_body, ?c), do: true
  defp csi_query?(body, ?n), do: not String.starts_with?(body, ">")
  # Is a mode set, the version, the keyboard's flags, the terminal's parameters.
  defp csi_query?(body, ?p), do: String.ends_with?(body, "$")
  defp csi_query?(">" <> _, ?q), do: true
  defp csi_query?("?" <> _, ?u), do: true
  defp csi_query?(body, ?x), do: not String.contains?(body, ["$", "*"])
  # The size and the title of the window.
  defp csi_query?(body, ?t), do: body |> String.split(";") |> hd() |> reports_window?()
  defp csi_query?(_body, _final), do: false

  defp reports_window?(ask), do: ask in ~w(11 13 14 15 16 18 19 20 21)

  ## Strings: OSC and DCS

  defp string(all, head, rest, query?) do
    case :binary.match(rest, ["\a", "\e", "\x18", "\x1A", "\xC2\x9C"]) do
      :nomatch ->
        :more

      {at, size} ->
        <<body::binary-size(^at), ending::binary-size(^size), after_it::binary>> = rest

        case {ending, after_it} do
          {"\e", ""} -> :more
          {"\e", "\\" <> after_it} -> ended(all, head + at + 2, body, after_it, query?)
          # Another sequence breaks it off.
          {"\e", _} -> {:ok, binary_part(all, 0, head + at), "\e" <> after_it}
          {_, _} -> ended(all, head + at + size, body, after_it, query?)
        end
    end
  end

  defp ended(all, size, body, after_it, query?),
    do: {:ok, if(query?.(body), do: "", else: binary_part(all, 0, size)), after_it}

  # A color, or the clipboard, with a question mark where its value would stand.
  defp osc_query?(body), do: "?" in String.split(body, ";")

  # DECRQSS and XTGETTCAP.
  defp dcs_query?("$q" <> _), do: true
  defp dcs_query?("+q" <> _), do: true
  defp dcs_query?(_body), do: false
end
