defmodule OnticWeb.UsageLive.Export do
  @moduledoc """
  Spend as text, for a report at the end of a month (ontic.web.shell.req.usage_spend): a short
  summary to copy and a CSV with every table. Both have the numbers of the page.
  """
  alias Ontic.Tokens
  alias Ontic.Usage.Spend

  @type table :: %{
          :title => String.t(),
          :rows => [%{name: String.t(), sum: map()}],
          optional(:date) => String.t()
        }

  # A cell that starts with one of these is a formula to a spreadsheet.
  @formula ~w(= + - @)

  @doc "The tables as aligned lines under `title`, with the whole first."
  @spec summary(String.t(), map(), [table()]) :: String.t()
  def summary(title, total, tables) do
    head = "#{title}\nAPI price #{Spend.dollars(total.usd)}, #{Tokens.short(total.all)} tokens"

    left_out =
      if total.unpriced > 0,
        do: "\n#{Tokens.short(total.unpriced)} tokens have no known price and are in no share."

    parts =
      for %{title: title, rows: [_ | _] = rows} <- tables do
        Enum.join([title | Enum.map(rows, &line/1)], "\n")
      end

    Enum.join(["#{head}#{left_out}" | parts], "\n\n") <> "\n"
  end

  # The numbers stand first, so that a narrow screen shows them.
  defp line(%{name: name, sum: sum}) do
    price = sum.usd |> Spend.dollars() |> String.pad_leading(8)
    "#{price} #{sum.share |> share() |> String.pad_leading(9)}  #{name}"
  end

  @doc """
  A share as the page shows it.

      iex> Enum.map([nil, 0.0, 0.004, 0.126, 1.0], &OnticWeb.UsageLive.Export.share/1)
      ["", "0%", "Under 1%", "13%", "100%"]
  """
  @spec share(float() | nil) :: String.t()
  def share(nil), do: ""
  def share(share) when share > 0 and share < 0.005, do: "Under 1%"
  def share(share), do: "#{round(share * 100)}%"

  @doc "Every table as CSV, a row for each of theirs. A table of one day or month has its `date`."
  @spec csv([table()]) :: String.t()
  def csv(tables) do
    rows =
      for %{title: title, rows: rows} = table <- tables, %{name: name, sum: sum} <- rows do
        share = if sum.share, do: :erlang.float_to_binary(sum.share * 100, decimals: 2)
        usd = :erlang.float_to_binary(sum.usd / 1, decimals: 2)
        [title, name, sum.all, sum.unpriced, usd, share, table[:date]]
      end

    head = ~w(table name tokens tokens_without_price api_price_usd share_percent date)
    Enum.map_join([head | rows], "\r\n", fn row -> Enum.map_join(row, ",", &cell/1) end) <> "\r\n"
  end

  defp cell(nil), do: ""
  defp cell(number) when is_number(number), do: to_string(number)

  defp cell(text) do
    text = if String.starts_with?(text, @formula), do: "'" <> text, else: text

    if text =~ ~r/[",\r\n]/,
      do: ~s("#{String.replace(text, "\"", "\"\"")}"),
      else: text
  end
end
