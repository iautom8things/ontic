defmodule Ontic.Sentry.Claim do
  @moduledoc """
  The ticket that says which machine watches a Sentry project (ontic.sentry.claim).

  Two machines may each have a login, and two projects of Ontic can name the same Sentry project.
  So each Sentry organization has one claims board, a board with a Git remote, with one ticket for
  each Sentry project. Its comments are the log of the ownership, and lines are only added. A push
  is atomic: the second of two machines has to fetch before it can push, and sees the first then.
  Two setups at the same moment can both be refused. They never both go on.

  A claim is held while its highest number has no `stopped` and no `withdrawn` line, also when
  somebody closed the ticket: closing it stops the watch and frees nothing.
  """
  alias Ontic.{Bw, Instances}

  @actor {:system, :sentry}
  @home ~r/\Aontic-sentry-(home|stopped|withdrawn): gen=(\d{1,9}) machine=([A-Za-z0-9._-]{1,100})( .*)?\z/

  @type place :: %{tenant: String.t(), project_id: String.t(), slug: String.t()}
  @type t :: %{ticket_id: String.t(), home_gen: pos_integer()}
  @typedoc "The rows a watch left: how many, and their digest (`Ontic.Sentry.Setup.history/1`)."
  @type history :: {non_neg_integer(), String.t()}
  @typedoc "The watch this machine had here before, which it may take up again."
  @type mine :: %{home_gen: pos_integer(), history: history()}
  @typedoc "Why a place is not free. The board's own words come as text."
  @type refusal ::
          {:held, machine :: String.t(), home_gen :: pos_integer()}
          | {:moved, machine :: String.t()}
          | :met_another
          | :no_remote
          | {:board, term()}

  @doc """
  Takes the claim for `place` on `board` for this machine. `mine` is the watch that it stopped or
  paused itself. Its rows must be those the claim names, so that no old copy of a database goes on.
  `{:held, machine, gen}` says who watches it already, and `{:moved, machine}` who did before and
  has its history. A line of this machine above the number of `mine` is left from a setup that was
  cut off, and is given back first, so only one setup may run here at a time. `:met_another` says that another setup ran at the same moment, and this one took
  its own line back.
  """
  @spec take(Path.t(), place(), mine() | nil, String.t()) :: {:ok, t()} | {:error, refusal()}
  def take(board, place, mine \\ nil, machine \\ Instances.name()) do
    with :ok <- sync(board),
         {:ok, claims} <- find(board, place),
         :ok <- leftover(claims, mine, machine),
         {:ok, gen} <- free(claims, mine, machine),
         {:ok, id} <- ticket(board, claims, place),
         {:ok, _} <- say(board, id, "home", gen, machine) do
      with :ok <- sync(board),
           {:ok, claims} <- find(board, place),
           true <- alone?(claims, id, gen, machine) do
        {:ok, %{ticket_id: id, home_gen: gen}}
      else
        why ->
          withdraw(board, %{ticket_id: id, home_gen: gen}, machine)
          if why == false, do: {:error, :met_another}, else: why
      end
    else
      # Each round gives one line back, and the sync at its start sends it.
      {:leftover, id, gen} ->
        with {:ok, _} <- say(board, id, "withdrawn", gen, machine),
             do: take(board, place, mine, machine)

      error ->
        error
    end
  end

  @doc """
  Whether the claim is still this machine's under `gen`, after a sync. `:closed` and `:newer` end
  the right to write. A board that does not answer says nothing about it.
  """
  @spec ours(Path.t(), t(), String.t()) ::
          :ok | {:error, :closed | :newer | :no_remote | {:board, term()}}
  def ours(board, %{ticket_id: id, home_gen: gen}, machine \\ Instances.name()) do
    with :ok <- sync(board), {:ok, ticket} <- read(board, id) do
      cond do
        ticket["status"] == "closed" -> {:error, :closed}
        holder(ticket) == {gen, machine} and highest([ticket]) == gen -> :ok
        true -> {:error, :newer}
      end
    end
  end

  @doc """
  Ends the claim, with what the next owner has to find. One that has a newer owner is left alone.
  """
  @spec stop(Path.t(), t(), history(), String.t()) ::
          :ok | {:error, :no_remote | {:board, term()}}
  def stop(board, %{ticket_id: id, home_gen: gen} = claim, history, machine \\ Instances.name()) do
    say = fn -> say(board, id, "stopped", gen, machine, " " <> left(history)) end

    case ours(board, claim, machine) do
      :ok ->
        with {:ok, _} <- say.(),
             {:ok, _} <- answer(Bw.close(@actor, board, id)),
             do: sync(board)

      {:error, :closed} ->
        with {:ok, _} <- say.(), do: sync(board)

      {:error, :newer} ->
        :ok

      error ->
        error
    end
  end

  @doc "Gives a claim back that never had a watch, as when the watch could not be saved."
  @spec withdraw(Path.t(), t(), String.t()) :: :ok | {:error, :no_remote | {:board, term()}}
  def withdraw(board, %{ticket_id: id, home_gen: gen}, machine \\ Instances.name()) do
    say(board, id, "withdrawn", gen, machine)
    with {:ok, claim} <- read(board, id), nil <- holder(claim), do: Bw.close(@actor, board, id)
    # What cannot be sent now goes with the next sync, before anything is claimed again.
    sync(board)
  end

  @doc "Whether a claim can name `machine`, so that the line is found again."
  @spec fits?(String.t()) :: boolean()
  def fits?(machine), do: machine =~ ~r/\A[A-Za-z0-9._-]{1,100}\z/

  @doc "The line in a claim's description that names its Sentry project."
  @spec marker(place()) :: String.t()
  def marker(place), do: "ontic-sentry-watch: #{place.tenant}/#{place.project_id}"

  # A setup here that was cut off between its claim and its save has a number that no link has.
  defp leftover(claims, mine, machine) do
    known = if mine, do: mine.home_gen, else: 0

    Enum.find_value(claims, :ok, fn claim ->
      with {gen, ^machine} when gen > known <- holder(claim),
           do: {:leftover, claim["id"], gen},
           else: (_none_or_other -> nil)
    end)
  end

  # Any claim that is held refuses, and so does one whose last owner was another machine. One that
  # was only withdrawn never had a watch.
  defp free(claims, mine, machine) do
    held = Enum.find_value(claims, &holder/1)
    stopped = for claim <- claims, {"stopped", gen, by, more} <- lines(claim), do: {gen, by, more}

    cond do
      held != nil and held == {mine[:home_gen], machine} -> {:ok, highest(claims) + 1}
      held != nil -> {:error, {:held, elem(held, 1), elem(held, 0)}}
      stopped == [] -> {:ok, highest(claims) + 1}
      true -> stopped |> Enum.max_by(&elem(&1, 0)) |> again(claims, mine, machine)
    end
  end

  defp again({_gen, by, more}, claims, mine, machine) do
    if by == machine and mine != nil and more == left(mine.history),
      do: {:ok, highest(claims) + 1},
      else: {:error, {:moved, by}}
  end

  defp left({rows, sha}), do: "rows=#{rows} history=#{sha}"

  defp alone?(claims, id, gen, machine) do
    homes = for claim <- claims, {"home", ^gen, by, _} <- lines(claim), do: {claim["id"], by}
    held = for claim <- claims, holder(claim) != nil, do: {claim["id"], holder(claim)}
    homes == [{id, machine}] and held == [{id, {gen, machine}}]
  end

  defp highest(claims),
    do:
      for(claim <- claims, {"home", gen, _by, _more} <- lines(claim), do: gen)
      |> Enum.max(fn -> 0 end)

  # Who holds a claim: the owner with the highest number that did not give it back. A stop ends
  # also the lower numbers of its machine, which a paused watch leaves when it goes on.
  defp holder(claim) do
    lines = lines(claim)

    back? = fn gen, by ->
      Enum.any?(lines, fn
        {"withdrawn", ^gen, ^by, _more} -> true
        {"stopped", last, ^by, _more} -> gen <= last
        _other -> false
      end)
    end

    case for({"home", gen, by, _} <- lines, not back?.(gen, by), do: {gen, by}) do
      [] -> nil
      standing -> Enum.max(standing)
    end
  end

  defp lines(claim) do
    for %{"text" => text} <- claim["comments"] || [],
        line <- String.split(text, "\n"),
        [_all, word, gen, by | more] <- [Regex.run(@home, String.trim(line))],
        do: {word, String.to_integer(gen), by, more |> Enum.join() |> String.trim()}
  end

  # bw finds a part of a line, and a longer number holds a shorter one.
  defp find(board, place) do
    marker = marker(place)

    with {:ok, tickets} <-
           answer(Bw.list(@actor, board, %{grep: marker, all: true, links: false})) do
      tickets
      |> Enum.filter(&(marker in own_lines(&1["description"])))
      |> Enum.sort_by(&{&1["created"], &1["id"]})
      |> Enum.reduce_while({:ok, []}, fn %{"id" => id}, {:ok, claims} ->
        case read(board, id) do
          {:ok, claim} -> {:cont, {:ok, claims ++ [claim]}}
          error -> {:halt, error}
        end
      end)
    end
  end

  defp own_lines(text), do: (text || "") |> String.split("\n") |> Enum.map(&String.trim/1)

  defp ticket(board, [], place) do
    attrs = %{
      title: "Sentry: who watches #{place.slug}",
      description: """
      Ontic keeps here which machine watches this Sentry project, so that no other one does too.
      Closing this ticket stops the watch.

      #{marker(place)}
      """
    }

    with {:ok, %{"id" => id}} <- answer(Bw.create(@actor, board, attrs, links: false)),
         do: {:ok, id}
  end

  defp ticket(_board, [%{"id" => id, "status" => status} | _], _place) when status != "closed",
    do: {:ok, id}

  defp ticket(board, [%{"id" => id} | _], _place),
    do: with({:ok, _} <- answer(Bw.reopen(@actor, board, id, links: false)), do: {:ok, id})

  defp say(board, id, word, gen, machine, more \\ "") do
    line = "ontic-sentry-#{word}: gen=#{gen} machine=#{machine}#{more}"
    answer(Bw.comment(@actor, board, id, line, author: "ontic", links: false))
  end

  defp read(board, id), do: answer(Bw.show(@actor, board, id, links: false))

  # Without a remote bw says so and calls it a success, but then nobody else can see the claim.
  defp sync(board) do
    with {:ok, said} <- answer(Bw.sync(@actor, board)) do
      if said =~ "no remote", do: {:error, :no_remote}, else: :ok
    end
  end

  defp answer({:ok, _} = ok), do: ok
  defp answer({:error, why}), do: {:error, {:board, why}}
end
