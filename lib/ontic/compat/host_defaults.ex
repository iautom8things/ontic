defmodule Ontic.Compat.HostDefaults do
  @moduledoc """
  What this build assumes about its host: nothing private. This host's own
  values come from its `host.json` (`Ontic.Compat.HostFile`), read at start.
  A module body that calls one, however indirectly, does not compile, since it
  would fix the public value on every host.
  """
  def hidden_skills, do: value(:hidden_skills, [])
  def secret_scanner, do: value(:secret_scanner, Ontic.Secrets.Builtin)
  def terminal_runners, do: value(:terminal_runners, ~w(hc))
  # The backend that new terminals prefer (Ontic.Terminals), when it is there.
  def terminals, do: value(:terminals, %{backend: nil})
  def default_seed_set, do: value(:default_seed_set, :starter)

  # The slugs of the templates that a Starter host makes in Run free, not in Ask me.
  def starter_run_free, do: value(:starter_run_free, [])

  # A Home host can seed one project with its own project manager
  # (Ontic.Ontology.Seeds). A map with :project and :lead, or nil for none. Its
  # instructions may name {{owner}} and {{review_label}}.
  def seed_project do
    with %{lead: lead} = seed <- value(:seed_project, nil) do
      instructions =
        lead.instructions
        |> String.replace("{{owner}}", Ontic.Identity.display_name())
        |> String.replace("{{review_label}}", Ontic.Identity.board_label())

      put_in(seed.lead.instructions, instructions)
    end
  end

  def services, do: value(:services, %{})
  def work_mounts, do: value(:work_mounts, [])
  def work_skills, do: value(:work_skills, [])
  def mcpd_approved, do: value(:mcpd_approved, [])
  def mcpd_lifecycle, do: value(:mcpd_lifecycle, %{})
  def ship_label, do: value(:ship_label, "io.ontic.ship")
  def project_label, do: value(:project_label, "My app")
  def prompt_examples, do: value(:prompt_examples, %{})

  def v1_home_row, do: value(:v1_home_row, "the home row")
  def plain_v1, do: value(:plain_v1, nil)

  def owner, do: value(:owner, "Owner")
  def label, do: value(:label, "needs-owner")

  @doc "The login work runs on by name: `default` on a host without profiles, whatever its file says."
  def profile do
    if Ontic.Runtime.Profiles.profileless?(), do: "default", else: value(:profile, "work")
  end

  def mcp_profile, do: value(:mcp_profile, "ontic-work")
  def project, do: value(:project, "my-app")
  def remote, do: value(:remote, "the other computer")
  def github_account, do: value(:github_account, nil)
  def known_hosts, do: value(:known_hosts, [])
  def work_owners, do: value(:work_owners, [])
  def vault_folder, do: value(:vault_folder, "notes")
  def registry, do: value(:registry, "ontic")
  def diagnose, do: value(:diagnose, "src/ontic")
  def boards, do: value(:boards, [])
  def shim_dir, do: value(:shim_dir, ".local/bin")
  def shim(name), do: "#{shim_dir()}/#{name}"

  # A path in the file starts at the home folder, unless it is absolute.
  def repos(home) do
    %{roots: roots, domain_rules: rules} = value(:repos, %{roots: [], domain_rules: []})

    [
      roots: Enum.map(roots, &Path.expand(&1, home)),
      domain_rules: for({path, domain} <- rules, do: {Path.expand(path, home), domain}),
      work_owners: work_owners()
    ]
  end

  def profiles, do: value(:profiles, [])

  defp value(key, default) do
    if Code.can_await_module_compilation?(),
      do: raise("HostDefaults.#{key} is read at start. Call it from a function.")

    Map.get(Ontic.Env.get(:host_file, %{}), key, default)
  end
end
