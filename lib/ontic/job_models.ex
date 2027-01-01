defmodule Ontic.JobModels do
  @moduledoc """
  The owner's model for each kind of job and domain (ontic.house.req.pick), for the modules that
  run those jobs: `Ontic.House` for the small ones and `Ontic.StartModels` for new threads and
  workers. They say what Automatic is and which logins they take.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Domains, HostCatalog, Instances, JobModel, Ledger, Logins, Repo}
  alias Ontic.Harness.Models
  alias Ontic.Runtime.Profiles

  @automatic %{harness: nil, model: nil, profile: nil, effort: nil, off: false}

  @typedoc "A pick to save: `{harness, profile, model}`, with an effort where the job takes one."
  @type wanted ::
          :automatic
          | :off
          | {atom() | String.t(), String.t(), String.t()}
          | {atom() | String.t(), String.t(), String.t(), String.t() | atom() | nil}

  @doc "What the owner picked for `job` in `domain`, and `why` that cannot run now."
  @spec saved(atom(), Domains.domain(), Domains.snapshot()) :: map()
  def saved(job, domain, marks) do
    row = Repo.get_by(JobModel, job: job, domain: domain)

    saved =
      if row && row.harness,
        do: row |> Map.take([:harness, :model, :profile, :effort]) |> Map.put(:saved?, true)

    %{
      domain: domain,
      saved: saved,
      why: saved && why_not(saved, domain, marks),
      turned_off?: row != nil and row.off,
      from_before?: row != nil and row.from_before
    }
  end

  defp why_not(%{harness: harness, profile: profile}, domain, marks) do
    login = {harness, profile}
    name = "#{Ontic.Harness.label(harness)} #{Logins.label(login)}"

    cond do
      off = Instances.Harnesses.refusal(harness) ->
        off

      not Domains.enabled?(login) ->
        "#{name} is disabled."

      HostCatalog.signed_out?(HostCatalog.snapshot(), harness, profile) ->
        "#{name} is signed out."

      not offered?(marks, domain, login) ->
        "#{name} is not marked #{domain} any more."

      not Profiles.installed?(harness, profile) ->
        "#{name} is not on this machine any more."

      true ->
        nil
    end
  end

  @doc "Whether `domain` may take `login`: one not marked with the other domain. A machine with one domain marks none."
  @spec offered?(Domains.snapshot(), Domains.domain(), Domains.profile()) :: boolean()
  def offered?(marks, domain, login),
    do:
      Instances.local_domains() == [domain] or
        Domains.mapped_domain(marks, login) in [nil, domain]

  @doc "Those of `logins` that the owner left on, as `%{harness:, profile:, domain:}`."
  @spec choices([Domains.profile()], Domains.snapshot()) :: [map()]
  def choices(logins, marks) do
    for {harness, profile} = login <- logins, not Domains.disabled?(marks, login) do
      %{
        harness: harness,
        profile: profile,
        domain: Domains.mapped_domain(marks, login) || :work
      }
    end
  end

  @doc """
  Saves what the owner picked for `job`, called `name` in the history, as one ledger change. Each
  login must be one that `choices_for` offers the domain.
  """
  @spec save(atom(), String.t(), [{Domains.domain(), wanted()}], (Domains.domain() -> [map()])) ::
          :ok | {:error, String.t()}
  def save(job, name, [_ | _] = picks, choices_for) do
    checked = for {domain, pick} <- picks, do: {domain, checked(pick, domain, choices_for)}
    said = Enum.map_join(checked, ", and ", fn {domain, pick} -> said(name, domain, pick) end)

    with nil <- Enum.find_value(checked, fn {_, pick} -> with({:ok, _} <- pick, do: nil) end),
         {:ok, _saved} <-
           Ledger.transact(:owner, "Set #{said}", fn _change ->
             for {domain, {:ok, attrs}} <- checked, do: write!(job, domain, attrs)
             # The owner has seen what became of the pick for both domains.
             before = from(m in JobModel, where: m.job == ^job and m.from_before)
             Repo.update_all(before, set: [from_before: false])
             {:ok, :saved}
           end) do
      :ok
    else
      {:error, why} when is_binary(why) ->
        {:error, why}

      {:error, reason} ->
        {:error, "The pick did not save. " <> Ontic.Reason.words(reason, "Saving the pick")}
    end
  end

  defp checked(:automatic, _domain, _choices_for),
    do: {:ok, @automatic}

  defp checked(:off, _domain, _choices_for), do: {:ok, %{@automatic | off: true}}

  defp checked({harness, profile, model}, domain, choices_for),
    do: checked({harness, profile, model, nil}, domain, choices_for)

  defp checked({harness, profile, model, effort}, domain, choices_for) do
    model = if is_binary(model), do: String.trim(model), else: ""
    wanted = {to_string(harness), profile}

    cond do
      model == "" ->
        {:error, "Pick a model."}

      choice =
          Enum.find(choices_for.(domain), &({to_string(&1.harness), &1.profile} == wanted)) ->
        pick = %{harness: choice.harness, model: model, profile: profile, off: false}
        with {:ok, effort} <- effort(pick, effort), do: {:ok, Map.put(pick, :effort, effort)}

      true ->
        {:error, "That profile is not one this can run on here for #{domain}."}
    end
  end

  defp effort(_pick, none) when none in [nil, ""], do: {:ok, nil}

  defp effort(pick, effort) do
    if to_string(effort) in Models.efforts(pick.harness, pick.profile, pick.model),
      do: Ecto.Type.cast(JobModel.__schema__(:type, :effort), effort),
      else: {:error, "That model has no such effort level."}
  end

  defp said(name, domain, {:ok, %{off: true}}), do: "#{name} for #{domain} to Off"
  defp said(name, domain, {:ok, %{harness: nil}}), do: "#{name} for #{domain} to Automatic"

  defp said(name, domain, {:ok, pick}) do
    model = "#{Ontic.Harness.label(pick.harness)} #{pick.model} on #{pick.profile}"
    "#{name} for #{domain} to #{model}#{pick.effort && " at #{pick.effort}"}"
  end

  defp said(name, _domain, _refused), do: name

  defp write!(job, domain, attrs) do
    (Repo.get_by(JobModel, job: job, domain: domain) || %JobModel{job: job, domain: domain})
    |> Ecto.Changeset.change(attrs)
    |> Repo.insert_or_update!()
  end
end
