defmodule Ontic.Projects.AddThere do
  @moduledoc """
  Sets a project up on the machine a thread is about to move to
  (ontic.runtime.session.req.thread_adds_project), with `Ontic.Projects.Setup` on that machine.

  The machine the owner looks from asks and sets up, since it reaches both. So a project of a
  linked machine goes to a third one only when this machine has it too.
  """
  alias Ontic.{Instances, Projects}
  alias Ontic.Fleet.{FactSync, Remote}
  alias Ontic.Projects.Setup

  @typedoc "The project as JSON, so a job can keep it: its slug here, or what its machine says of it."
  @type how :: %{String.t() => String.t() | map()}

  @doc """
  Whether the machine `to` can take the project `slug` of the machine `from`: how to add it, or
  a sentence that says why not. It asks `to`, so call it beside a page.
  """
  @spec offer(String.t(), String.t(), String.t()) :: {:can, how()} | {:cannot, String.t()}
  def offer(from, slug, to) do
    here = Instances.name()

    with {:ok, how} <- how(from, slug, to, here) do
      case ask(how, to) do
        # Made in between is as good.
        answer when answer == :can or elem(answer, 0) == :there -> {:can, how}
        {:cannot, _why} = cannot -> cannot
      end
    end
  end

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

  defp ask(%{"request" => request}, _here), do: Setup.offer(request, domains(request))

  defp ask(%{"own" => slug}, to) do
    case to |> Remote.project_offer(own!(slug)) do
      {:ok, {:there, _project} = there} -> there
      {:ok, can_or_cannot} -> can_or_cannot
      {:error, reason} -> {:cannot, words(reason, to)}
    end
  end

  @doc """
  Sets the project up on `to` and answers its slug there. A second call finds the same one. An
  error that is no text can pass.
  """
  @spec run(how(), String.t()) :: {:ok, String.t()} | {:error, String.t() | atom()}
  def run(%{"request" => request, "from" => from}, _here) do
    case Setup.run(request, domains(request), :owner, from) do
      {:ok, project, _note} ->
        FactSync.soon(from)
        {:ok, project.slug}

      {:refused, why} ->
        {:error, why}
    end
  end

  def run(%{"own" => slug}, to) do
    case Remote.set_up_project(to, own!(slug)) do
      {:ok, there, _note} -> {:ok, there.slug}
      {:error, {:refused, why}} -> {:error, why}
      {:error, reason} -> {:error, reason}
    end
  end

  # That machine told of the project over a link for its domain.
  defp domains(%{"domain" => "work"}), do: [:work]
  defp domains(%{"domain" => "personal"}), do: [:personal]
  defp domains(_unknown), do: []

  defp own!(slug), do: Projects.get_by_slug(slug, as: :owner)

  defp words({:refused, why}, _to), do: why
  defp words(:updating, to), do: "#{to} runs an older Ontic. Update it first."
  defp words(_no_answer, to), do: "#{to} did not answer. Try again once it is back."
end
