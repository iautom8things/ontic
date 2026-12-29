defmodule Ontic.Identity do
  @moduledoc """
  Presentation and host preferences for the single owner. The release reads
  identity.json in its config directory at boot if present. A name never
  authorizes a caller. The ledger and the inbox name the owner `:owner`.
  """

  @keys ~w(display_name mark house_speaker board_labels hidden_skills vault downloads diagnose_repo)a

  def read!(dir) do
    case File.read(Path.join(dir, "identity.json")) do
      {:error, :enoent} ->
        []

      {:error, reason} ->
        raise File.Error, reason: reason, action: "read", path: Path.join(dir, "identity.json")

      {:ok, text} ->
        parse!(Jason.decode!(text))
    end
  end

  defp parse!(map) when is_map(map) do
    for {name, value} <- map do
      key = Enum.find(@keys, &(Atom.to_string(&1) == name))

      unless key && valid?(key, value),
        do: raise(ArgumentError, "Invalid identity.json field #{name}")

      {key, value}
    end
  end

  defp parse!(_), do: raise(ArgumentError, "identity.json must contain a JSON object")

  defp valid?(key, values) when key in [:board_labels, :hidden_skills] do
    is_list(values) and (key == :hidden_skills or values != []) and
      Enum.all?(values, &(is_binary(&1) and Regex.match?(~r/\A[\w.-]+\z/u, &1)))
  end

  defp valid?(key, value) when key in [:vault, :downloads, :diagnose_repo],
    do: is_binary(value) and Path.type(value) == :absolute

  defp valid?(key, value) do
    is_binary(value) and String.trim(value) != "" and
      (key != :display_name or String.trim_leading(value) == value) and
      String.length(value) <= if(key == :mark, do: 2, else: 60) and
      not Regex.match?(~r/[\[\]\p{Cc}]|\R/u, value)
  end

  def display_name,
    do: get(:display_name, if(starter?(), do: "Owner", else: Ontic.Compat.HostDefaults.owner()))

  def reference, do: get(:display_name, "the owner")
  def mark, do: get(:mark, display_name() |> String.first() |> String.upcase())
  def project_example, do: if(starter?(), do: "my-app", else: Ontic.Compat.HostDefaults.project())
  def pm_label, do: if(starter?(), do: "project PM", else: "Triage PM")

  def work_profile_example,
    do: if(starter?(), do: "work", else: Ontic.Compat.HostDefaults.profile())

  def jira_profile do
    cond do
      starter?() -> "an authorized work profile"
      profileless?() -> "a login marked Work"
      true -> "a #{Ontic.Compat.HostDefaults.profile()} profile"
    end
  end

  def archive_source,
    do:
      if(starter?(),
        do: "Copied into Downloads",
        else: "#{Ontic.Compat.HostDefaults.remote()}, copied into Downloads"
      )

  def backfill_profile,
    do:
      if(starter?() or profileless?(),
        do: "Claude",
        else: "Claude #{Ontic.Compat.HostDefaults.profile()}"
      )

  def archive_guidance(from) do
    if starter?() do
      "Copy #{from}'s session files (.jsonl) into Downloads on this machine, for example by AirDrop. Ontic reads only the local copies."
    else
      "Copy #{from}'s session files (.jsonl) from #{Ontic.Compat.HostDefaults.remote()} into Downloads on this machine, for example by AirDrop. Ontic does not connect to #{Ontic.Compat.HostDefaults.remote()}."
    end
  end

  def jira_refusal do
    cond do
      starter?() ->
        "Use an authorized work profile to access Jira."

      profileless?() ->
        "Use a login marked Work to access Jira."

      true ->
        "Use a #{Ontic.Compat.HostDefaults.profile()} profile to access Jira."
    end
  end

  def house_speaker, do: get(:house_speaker, display_name())

  def board_labels,
    do:
      get(
        :board_labels,
        if(starter?(), do: ["human"], else: [Ontic.Compat.HostDefaults.label(), "human"])
      )

  def board_label, do: hd(board_labels())

  def hidden_skills,
    do:
      get(
        :hidden_skills,
        if(starter?(),
          do: [],
          else: Ontic.Env.get(:hidden_skills, Ontic.Compat.HostDefaults.hidden_skills())
        )
      )

  def file_roots, do: Keyword.take(settings(), [:downloads, :vault])
  def diagnose_repo(default), do: get(:diagnose_repo, if(starter?(), do: nil, else: default))

  def owner_name?(name) when is_binary(name),
    do: String.downcase(name) in ["owner", "you", String.downcase(display_name())]

  def owner_name?(_), do: false

  defp starter?, do: Ontic.Instances.starter?()
  defp profileless?, do: Ontic.Runtime.Profiles.profileless?()
  defp settings, do: Ontic.Env.get(__MODULE__, [])
  defp get(key, default), do: Keyword.get(settings(), key, default)
end
