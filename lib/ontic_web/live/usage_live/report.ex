defmodule OnticWeb.UsageLive.Report do
  @moduledoc """
  Make a report on Spend (ontic.web.shell.req.usage_report): a new thread with the CSV of the page
  attached and a message in the box that asks for a one-page report. Nothing is sent. The owner
  changes what they like, the agent too, and sends it.

  Numbers of personal work open in a personal thread alone. Without a personal login here there is
  none to open, and the page says so.
  """
  alias Ontic.{Attachments, Domains, Snaps, Threads}
  alias Ontic.Composer.Chip
  alias OnticWeb.Live.Shell
  alias OnticWeb.PageSnap
  alias OnticWeb.ThreadLive.Thread

  @type ask :: %{
          domain: :work | :personal,
          file: String.t(),
          csv: String.t(),
          message: String.t()
        }

  @doc "Opens the thread and answers its path, or why there is none."
  @spec open(ask()) :: {:ok, String.t()} | {:error, String.t()}
  def open(%{domain: domain, file: file, csv: csv, message: message}) do
    with {:ok, login} <- login(domain),
         {:ok, %{id: id}} <- Threads.create_standalone(login, by: :owner),
         %Thread{} = thread <- Thread.load(id),
         {:ok, ref} <- attach(csv, file, Thread.image_scope(thread, nil)) do
      Shell.moved(%{id: id})
      keep = %{slug: thread.slug, image: nil, chip: Chip.file(ref), comment: message}
      token = keep |> Snaps.put(to_timeout(second: PageSnap.max_age())) |> PageSnap.sign()
      {:ok, "/chat/#{id}?" <> URI.encode_query(snap: token)}
    else
      {:error, :no_login} ->
        {:error,
         "These numbers have personal work in them, and this machine has no personal login."}

      {:error, reason} ->
        {:error, Shell.thread_error(reason)}

      nil ->
        {:error, Shell.thread_error(:no_agent)}
    end
  end

  # The login a new thread has anyway when it is of this domain, else the default of the domain.
  defp login(domain) do
    usual = Threads.standalone_domain()

    case usual != domain && Domains.default_runtime(domain) do
      false -> {:ok, %{}}
      {:ok, login} -> if of?(login, domain), do: {:ok, login}, else: none(domain)
      {:error, _none} -> none(domain)
    end
  end

  defp of?(%{harness: harness, profile: profile}, domain),
    do: Domains.domain_of({harness, profile}) == domain

  # What is for work may stand in a personal thread, never the other way round.
  defp none(:work), do: {:ok, %{}}
  defp none(:personal), do: {:error, :no_login}

  defp attach(csv, name, scope) do
    path = Path.join(System.tmp_dir!(), "ontic-report-#{Ecto.UUID.generate()}.csv")

    try do
      with :ok <- File.write(path, csv), do: Attachments.put_file(scope, path, name, text: true)
    after
      File.rm(path)
    end
  end

  @doc """
  The message that asks for the report. `what` says of which time the numbers are and, where the
  page shows a part alone, of what.
  """
  @spec message(String.t(), String.t()) :: String.t()
  def message(what, file) do
    """
    Make a one-page report with charts of #{what}, as an artifact.
    If you cannot publish one, save the page as one HTML file in your folder.

    The numbers are in the attached #{file}. Show:
    - the total at API prices, and the tokens
    - a chart of the price over time
    - a chart of the projects with their shares
    - the dearest pull requests and the subscriptions, each with its share
    - two or three sentences on what stands out

    API price is the list price of the tokens, not what I paid. Tokens with no known price are in no share.
    """
    |> String.trim()
  end
end
