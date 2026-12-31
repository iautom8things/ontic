defmodule Ontic.Projects.AddThere do
  @moduledoc """
  Sets a project up on the machine a thread is about to move to
  (ontic.runtime.session.req.thread_adds_project), with `Ontic.Projects.Setup` on that machine.

  The machine the owner looks from asks and sets up, since it reaches both. So a project of a
  linked machine goes to a third one only when this machine has it too.

  A machine without a checkout clones the repository first (`Ontic.Projects.Clones`), when the
  machine of the thread said where from.
  """
  alias Ontic.{Instances, Projects}
  alias Ontic.Fleet.{FactSync, Remote}
  alias Ontic.Projects.{Clones, Setup}

  @typedoc "The project as JSON, so a job can keep it: its slug here, or what its machine says of it."
  @type how :: %{String.t() => String.t() | map()}

  @doc """
  Whether the machine `to` can take the project `slug` of the machine `from`: how to add it, or
  a sentence that says why not. `:clone` when it would clone the repository, whose `source` is as
  `Ontic.Projects.Clones.source/1` tells it, in JSON. It asks `to`, so call it beside a page.
  """
  @spec offer(String.t(), String.t(), String.t(), map() | nil) ::
          {:can | :clone, how()} | {:cannot, String.t()}
  def offer(from, slug, to, source \\ nil) do
    here = Instances.name()

    with {:ok, how} <- how(from, slug, to, here) do
      how = Map.put(how, "clone", clone(source))

      case ask(how, to) do
        :clone -> {:clone, how}
        # Made in between is as good.
        answer when answer == :can or elem(answer, 0) == :there -> {:can, how}
        {:cannot, _why} = cannot -> cannot
      end
    end
  end

  defp clone(%{"url" => url, "bytes" => bytes}), do: %{"clone_url" => url, "clone_bytes" => bytes}
  defp clone(_unknown), do: %{}

  defp how(here, slug, _to, here), do: {:ok, %{"own" => slug, "from" => here}}

  defp how(from, slug, here, here) do
    case Remote.project_request(from, slug) do
      %{} = request -> {:ok, %{"request" => request, "from" => from}}
      nil -> {:cannot, "#{from} did not say which project this is."}
    end
  end

  defp how(from, slug, to, here) do
    case Remote.same_project(from, slug) do
      %{^here => {:ok, own}} -> {:ok, %{"own" => own.slug, "from" => here}}
      _not_here -> {:cannot, "Add it from the Ontic of #{from} or #{to}."}
    end
  end

  defp ask(%{"request" => request, "clone" => clone}, _here),
    do: request |> Map.merge(clone) |> Setup.offer(domains(request))

  defp ask(%{"own" => slug, "clone" => clone}, to) do
    with {:ok, project} <- own(slug),
         {:ok, there_can_or_cannot} <- Remote.project_offer(to, project, clone) do
      there_can_or_cannot
    else
      {:error, reason} -> {:cannot, words(reason, to)}
    end
  end

  @doc """
  Sets the project up on `to` for the move `move` and answers its slug there. A second call finds
  the same one. `:cloning` says to call again in a moment. An error that is no text can pass.
  """
  @spec run(how(), String.t(), String.t()) ::
          {:ok, String.t()} | :cloning | {:error, String.t() | atom()}
  def run(%{"request" => request, "from" => from} = how, _here, move) do
    case request |> Map.merge(cloned(how, move)) |> Setup.run(domains(request), :owner, from) do
      :cloning ->
        :cloning

      {:ok, project, _note} ->
        FactSync.soon(from)
        {:ok, project.slug}

      {:refused, why} ->
        {:error, why}
    end
  end

  def run(%{"own" => slug} = how, to, move) do
    with {:ok, project} <- own(slug),
         {:ok, there, _note} <- Remote.set_up_project(to, project, cloned(how, move)) do
      {:ok, there.slug}
    else
      :cloning -> :cloning
      {:error, {:refused, why}} -> {:error, why}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Stops the clone of the move `move` on `to`. Nothing of it stays there."
  @spec stop(String.t(), String.t()) :: :ok | {:error, term()}
  def stop(to, move) do
    if to == Instances.name(), do: Clones.stop(move), else: Remote.stop_clone(to, move)
  end

  defp cloned(%{"clone" => %{"clone_url" => _url} = clone}, move),
    do: Map.put(clone, "clone_id", move)

  defp cloned(_how, _move), do: %{}

  # That machine told of the project over a link for its domain.
  defp domains(%{"domain" => "work"}), do: [:work]
  defp domains(%{"domain" => "personal"}), do: [:personal]
  defp domains(_unknown), do: []

  # The owner can remove it between the tap and the job.
  defp own(slug) do
    case Projects.get_by_slug(slug, as: :owner) do
      nil -> {:error, {:refused, "The project #{slug} is not on #{Instances.name()} any more."}}
      project -> {:ok, project}
    end
  end

  defp words({:refused, why}, _to), do: why
  defp words(:updating, to), do: "#{to} runs an older Ontic. Update it first."
  defp words(_no_answer, to), do: "#{to} did not answer. Try again once it is back."
end
