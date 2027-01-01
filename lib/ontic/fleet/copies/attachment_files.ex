defmodule Ontic.Fleet.Copies.AttachmentFiles do
  @moduledoc """
  The attachments of the threads of this temporary machine, for the one that keeps its copies.
  `Ontic.Attachments` stores each under the sha256 of its content, so one never changes and goes
  once. The key is `attachment:DOMAIN:THREAD:SHA256.EXT`. One over 32 MiB gets the receipt
  `large` and is not copied. A smaller picture that Ontic drew of one is not copied either.
  """
  @behaviour Ontic.Fleet.Copies.Files

  import Ecto.Query, only: [from: 2]

  alias Ontic.Fleet.Copies.{Files, Inventory, Receipt, Receipts}
  alias Ontic.{Paths, Repo}

  @kind "attachment"
  @uuid "[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}"
  @thread Regex.compile!("\\A#{@uuid}\\z")
  @file_name ~r/\A[a-f0-9]{64}\.[a-z0-9]{1,16}\z/
  @key Regex.compile!(
         "\\Aattachment:(work|personal):(#{@uuid}):([a-f0-9]{64}\\.[a-z0-9]{1,16})\\z"
       )

  @impl true
  def kind, do: @kind

  @impl true
  def key?(key), do: Regex.match?(@key, key)

  @impl true
  def find(key, domains) do
    [_all, domain, thread, name] = Regex.run(@key, key)
    path = Path.join(Paths.attachments_dir(domain, thread), name)
    domain = String.to_existing_atom(domain)

    cond do
      domain not in domains ->
        {:error, :closed}

      match?({:ok, %File.Stat{type: :regular}}, File.lstat(path)) ->
        {:ok, %{path: path, domain: domain}}

      true ->
        {:error, :gone}
    end
  end

  @doc "The attachment that has no receipt. The id of a thread starts with its time, so the newest thread is first."
  @impl true
  def next(%{keeper: keeper} = ask) do
    known =
      from(r in Receipt, where: r.keeper == ^keeper and r.kind == @kind, select: r.key)
      |> Repo.all()
      |> MapSet.new()

    ask.domains
    |> Stream.flat_map(&keys/1)
    |> Stream.reject(&(&1 in known or &1 in ask.skip))
    |> Enum.find_value(fn key ->
      cond do
        Files.late?(ask) -> :late
        waits?(ask, key) -> key
        true -> nil
      end
    end)
  end

  @doc "Every attachment there is here."
  @spec all() :: [Inventory.item()]
  def all do
    for domain <- [:work, :personal], key <- keys(domain) do
      ["attachment", _domain, thread, name] = String.split(key, ":")
      path = Path.join(Paths.attachments_dir(domain, thread), name)
      Inventory.up_to(Files.most_bytes(), Inventory.file(key, path, domain))
    end
  end

  defp keys(domain) do
    root = Path.join([Paths.state_dir(), "attachments", to_string(domain)])

    root
    |> names(@thread)
    |> Enum.sort(:desc)
    |> Stream.flat_map(fn thread ->
      for name <- names(Path.join(root, thread), @file_name),
          do: "attachment:#{domain}:#{thread}:#{name}"
    end)
  end

  defp names(dir, form) do
    case File.ls(dir) do
      {:ok, names} -> Enum.filter(names, &Regex.match?(form, &1))
      {:error, _none} -> []
    end
  end

  defp waits?(ask, key) do
    with {:ok, %{path: path}} <- find(key, ask.domains),
         {:ok, %File.Stat{size: size}} <- File.stat(path) do
      if size > Files.most_bytes(),
        do: Receipts.looked(ask.keeper, @kind, key, "large", Receipts.looked_at())

      size <= Files.most_bytes()
    else
      _gone_meanwhile -> false
    end
  end
end
