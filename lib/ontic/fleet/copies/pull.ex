defmodule Ontic.Fleet.Copies.Pull do
  @moduledoc """
  The side of the machine that keeps the copies (ontic.platform.copy_receipts). `run/1` takes
  from one temporary machine all records that wait, a batch at a time:

    1. It asks for the next records and checks the sha256 of each.
    2. It stores them, all or none, and waits until the disk has them.
    3. Only then it sends the receipts.

  A run that breaks off leaves records without a receipt, and the next one takes them again.
  Storing one twice changes nothing. It goes over the link's stream channel and never the short
  one that carries approvals.
  `Ontic.Fleet.Copies.Runner` says when.
  """
  alias Ontic.Fleet.{Answer, Peer, Protocol, Served, Store}
  alias Ontic.Fleet.Copies.{Kept, Receipts}
  alias Ontic.{Instances, Repo}
  alias Ontic.Repo.Dialect

  @doc "Takes what waits on the machine `name`. Answers how many records it took."
  @spec run(String.t()) :: {:ok, non_neg_integer()} | {:error, :skipped | String.t()}
  def run(name) do
    with %{status: :online} = peer <- Store.get(name),
         true <- Store.opens?(peer) and Protocol.knows?(peer, :copies),
         true <- Instances.accepts_offload?(name) do
      take(name, 0, nil)
    else
      _off_older_or_not_kept -> {:error, :skipped}
    end
  end

  defp take(name, count, before) do
    kinds = Map.keys(Receipts.kinds())

    with {:ok, %{"rows" => rows}} <- ask(name, "waiting", %{kinds: kinds}),
         {:ok, rows} <- read(name, rows) do
      marks = Enum.map(rows, &{&1.kind, &1.key, &1.version})

      cond do
        rows == [] ->
          {:ok, count}

        marks == before ->
          {:error, "#{name} did not keep the receipts."}

        true ->
          keep(name, rows)

          with {:ok, _kept} <- ask(name, "receipts", %{receipts: Enum.map(rows, &receipt/1)}),
               do: take(name, count + length(rows), marks)
      end
    else
      {:ok, _other} -> unreadable(name)
      {:error, why} -> {:error, why}
    end
  end

  defp receipt(row), do: Map.take(row, [:kind, :key, :version, :sha256])

  # The owner can change the link at any time, so each batch asks again.
  defp read(name, rows) when is_list(rows) do
    domains = domains(name)

    Enum.reduce_while(rows, {:ok, []}, fn row, {:ok, read} ->
      case row(row, domains) do
        {:ok, row} -> {:cont, {:ok, [row | read]}}
        :damaged -> {:halt, {:error, "A record of #{name} arrived damaged."}}
        :closed -> {:halt, {:error, "#{name} sent a record of a domain its link does not have."}}
      end
    end)
  end

  defp read(name, _other), do: unreadable(name)

  defp row(
         %{"kind" => kind, "key" => key, "version" => version, "sha256" => sha, "body" => body} =
           row,
         domains
       )
       when is_binary(kind) and is_binary(key) and is_binary(version) and is_binary(body) do
    domain = Enum.find(domains, &(to_string(&1) == row["domain"]))

    cond do
      Receipts.sha(body) != sha ->
        :damaged

      domain == nil ->
        :closed

      true ->
        {:ok, %{kind: kind, key: key, version: version, domain: domain, sha256: sha, body: body}}
    end
  end

  defp row(_row, _domains), do: :damaged

  @doc "The domains that the link with the machine `name` has on both sides."
  @spec domains(String.t()) :: [Served.domain()]
  def domains(name) do
    with {:ok, %{peers: peers}} <- Instances.read_peers(),
         %{allowed_domains: domains} <- Enum.find(peers, &(&1.name == name)),
         do: Served.both(name, domains),
         else: (_unlisted -> [])
  end

  defp keep(name, rows) do
    now = DateTime.utc_now()

    Repo.insert_all(Kept, Enum.map(rows, &Map.merge(&1, %{machine: name, at: now})),
      on_conflict: {:replace, [:domain, :version, :sha256, :body, :at]},
      conflict_target: [:machine, :kind, :key]
    )

    Dialect.flush!(Repo)
  end

  @doc "Asks the machine `name` to do `act` of its copies, over the stream channel."
  @spec ask(String.t(), String.t(), map()) :: {:ok, map()} | {:error, :skipped | String.t()}
  def ask(name, act, body) do
    with {:ok, req} <- Peer.stream(name),
         {:ok, %Req.Response{status: 200, body: text}} <-
           Req.post(req, url: "/peer/v1/operator/copies/" <> act, json: body),
         {:ok, %{} = answer} <- Jason.decode(text) do
      {:ok, answer}
    else
      {:error, :offline} -> {:error, "#{name} went offline."}
      # It is not temporary, or does not know yet that this machine keeps its copies.
      {:ok, %Req.Response{status: 409}} -> {:error, :skipped}
      {:ok, %Req.Response{} = response} -> {:error, refusal(response, name)}
      {:error, %Jason.DecodeError{}} -> unreadable(name)
      {:ok, _no_map} -> unreadable(name)
      {:error, why} -> {:error, "#{name} could not be read: #{Ontic.Reason.connection(why)}."}
    end
  end

  defp refusal(response, name) do
    case Jason.decode(response.body) do
      {:ok, %{"error" => text}} when is_binary(text) -> Answer.named(text, name)
      _none -> Answer.words(response)
    end
  end

  defp unreadable(name), do: {:error, "#{name} sent an answer Ontic could not read."}
end
