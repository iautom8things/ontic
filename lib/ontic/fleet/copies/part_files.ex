defmodule Ontic.Fleet.Copies.PartFiles do
  @moduledoc """
  What the widgets and charts of this temporary machine were drawn from
  (`Ontic.Artifacts.KeptInputs`), for the one that keeps its copies. Ontic writes one file for
  each and never changes it, so it goes once. The key is `part:SESSION:NAME`, and its domain is
  that of the session.
  """
  @behaviour Ontic.Fleet.Copies.Files

  import Ecto.Query, only: [from: 2]

  alias Ontic.Fleet.Copies.{Files, Inventory, Receipt}
  alias Ontic.{Paths, Repo}
  alias Ontic.Sessions.Session

  @kind "part"
  @uuid "[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}"
  @session Regex.compile!("\\A#{@uuid}\\z")
  @file_name ~r/\A[a-f0-9]{64}\.json\z/
  @key Regex.compile!("\\Apart:(#{@uuid}):([a-f0-9]{64}\\.json)\\z")

  @impl true
  def kind, do: @kind

  @impl true
  def key?(key), do: Regex.match?(@key, key)

  @impl true
  def find(key, domains) do
    [_all, session, _name] = Regex.run(@key, key)
    domain = domains([session])[session]
    path = path(key)

    cond do
      not match?({:ok, %File.Stat{type: :regular}}, File.lstat(path)) -> {:error, :gone}
      domain == nil -> {:error, :unknown}
      domain not in domains -> {:error, :closed}
      true -> {:ok, %{path: path, domain: domain}}
    end
  end

  @doc "The one that has no receipt, of the newest session first."
  @impl true
  def next(%{keeper: keeper} = ask) do
    known =
      from(r in Receipt, where: r.keeper == ^keeper and r.kind == @kind, select: r.key)
      |> Repo.all()
      |> MapSet.new()

    waiting = Enum.reject(listed(), fn {key, _session} -> key in known or key in ask.skip end)
    domains = domains(for {_key, session} <- waiting, uniq: true, do: session)

    Enum.find_value(waiting, fn {key, session} ->
      cond do
        Files.late?(ask) -> :late
        domains[session] in ask.domains -> key
        true -> nil
      end
    end)
  end

  @doc "Every one there is here. One whose session is no more has no domain."
  @spec all() :: [Inventory.item()]
  def all do
    listed = listed()
    domains = domains(for {_key, session} <- listed, uniq: true, do: session)

    for {key, session} <- listed do
      case domains[session] do
        nil -> Inventory.missed(key, path(key), :unknown)
        domain -> Inventory.file(key, path(key), domain)
      end
    end
  end

  # The id of a session starts with its time.
  defp listed do
    root = Path.join(Paths.state_dir(), "parts")

    for session <- root |> names(@session) |> Enum.sort(:desc),
        name <- names(Path.join(root, session), @file_name),
        do: {"part:#{session}:#{name}", session}
  end

  defp names(dir, form) do
    case File.ls(dir) do
      {:ok, names} -> Enum.filter(names, &Regex.match?(form, &1))
      {:error, _none} -> []
    end
  end

  defp path(key) do
    ["part", session, name] = String.split(key, ":")
    Path.join(Paths.part_inputs_dir(session), name)
  end

  defp domains(sessions) do
    for some <- Enum.chunk_every(sessions, 500),
        pair <- Repo.all(from s in Session, where: s.id in ^some, select: {s.id, s.domain}),
        into: %{},
        do: pair
  end
end
