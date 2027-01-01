defmodule Ontic.Fleet.Copies.OutsideDomain do
  @moduledoc """
  The domain of a conversation that no session of Ontic names
  (ontic.platform.copy_outside_conversations), such as one run in a terminal. Nothing is
  guessed: without an answer the conversation goes nowhere until the owner picks one.

    1. What the owner picked for its folder, or for one above it.
    2. On a machine with one domain, that one.
    3. For a subagent of Codex, the domain of the session that started it.
    4. What is known of the folder: a board, a path rule, a project that works there, or the
       sessions that ran there. They have to agree, also with the login.
  """
  use Ecto.Schema

  import Ecto.Query, only: [from: 2]

  alias Ontic.Fleet.Copies.{Receipt, Transcripts}
  alias Ontic.{Instances, Projects, Repo}
  alias Ontic.Repos.{Catalog, Domain}
  alias Ontic.Sessions.Session

  @head_bytes 64 * 1024
  @cwd ~r/"cwd"\s*:\s*("(?:[^"\\]|\\.)*")/
  @parent ~r/"parent_thread_id"\s*:\s*"([A-Za-z0-9-]+)"/

  @type told :: {:ok, :work | :personal} | {:unknown, :no_folder | :folder | :mixed}

  @primary_key false
  schema "copy_domains" do
    field :place, :string, primary_key: true
    field :domain, Ecto.Enum, values: [:work, :personal]
    field :at, :utc_datetime_usec
  end

  @doc """
  The domain of the transcript of `harness` at `path`, and its place: the folder it ran in, or
  the name of the program when the file does not say. `login` is the domain of the login, or nil.
  """
  @spec of(String.t(), Path.t(), :work | :personal | nil) :: {String.t(), told()}
  def of(harness, path, login) do
    head = head(path)
    folder = folder(harness, path, head)
    place = folder || harness

    told =
      with nil <- picked(place),
           nil <- only_one(),
           nil <- parent(harness, head),
           do: known(folder, login)

    {place, if(is_atom(told), do: {:ok, told}, else: told)}
  end

  @doc "Keeps the `domain` the owner picked for `place`, and what waited for it is looked at again."
  @spec pick!(String.t(), :work | :personal) :: :ok
  def pick!(place, domain) when domain in [:work, :personal] do
    Repo.insert!(%__MODULE__{place: place, domain: domain, at: DateTime.utc_now()},
      on_conflict: {:replace, [:domain, :at]},
      conflict_target: [:place]
    )

    Repo.update_all(from(r in Receipt, where: r.version == "unknown"),
      set: [at: ~U[2000-01-01 00:00:00.000000Z]]
    )

    Ontic.Fleet.Copies.changed()
  end

  defp picked(place) do
    Repo.all(__MODULE__)
    |> Enum.filter(&Domain.inside?(place, &1.place))
    |> Enum.max_by(&byte_size(&1.place), fn -> nil end)
    |> then(&(&1 && &1.domain))
  end

  defp only_one do
    case Instances.local_domains() do
      [domain] -> domain
      _both -> nil
    end
  end

  defp parent("codex", head) do
    with [_all, id] <- Regex.run(@parent, head),
         [domain] <- Transcripts.domains("codex:" <> id),
         do: domain,
         else: (_none_or_both -> nil)
  end

  defp parent(_harness, _head), do: nil

  defp known(nil, _login), do: {:unknown, :no_folder}

  defp known(folder, login) do
    case Enum.uniq(repo(folder) ++ projects(folder) ++ sessions(folder)) do
      [] -> {:unknown, :folder}
      [domain] when login in [nil, domain] -> domain
      _both -> {:unknown, :mixed}
    end
  end

  # The nearest checkout. One that is personal only since nothing says work is not known.
  defp repo(folder) do
    case folder |> above() |> Enum.find_value(&Catalog.by_path/1) do
      %{domain: domain, domain_source: source} when source in [:bw_board, :domain_rule] ->
        [domain]

      _none_or_default ->
        []
    end
  end

  defp above("/"), do: ["/"]
  defp above(folder), do: [folder | above(Path.dirname(folder))]

  defp projects(folder) do
    for %{workdir: "/" <> _ = workdir, domain: domain} <- Projects.list(as: :owner),
        Domain.inside?(folder, Path.expand(workdir)),
        do: domain
  end

  defp sessions(folder) do
    Repo.all(
      from s in Session,
        where: s.cwd == ^folder or s.worktree == ^folder,
        distinct: true,
        select: s.domain
    )
  end

  defp folder("grok", path, _head) do
    case path |> Path.dirname() |> Path.dirname() |> Path.basename() |> URI.decode() do
      "/" <> _ = folder -> Path.expand(folder)
      _other -> nil
    end
  end

  defp folder(_harness, _path, head) do
    with [_all, text] <- Regex.run(@cwd, head),
         {:ok, "/" <> _ = folder} <- Jason.decode(text),
         do: Path.expand(folder),
         else: (_none -> nil)
  end

  defp head(path) do
    with {:ok, file} <- :file.open(path, [:read, :raw, :binary]) do
      try do
        case :file.read(file, @head_bytes) do
          {:ok, bytes} -> bytes
          _empty -> ""
        end
      after
        :file.close(file)
      end
    else
      {:error, _gone} -> ""
    end
  end
end
