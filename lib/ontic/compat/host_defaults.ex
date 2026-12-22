defmodule Ontic.Compat.HostDefaults do
  @moduledoc """
  What this source distribution assumes about its host: nothing private. A
  private build replaces this file before it compiles.
  """
  def hidden_skills, do: []
  def secret_scanner, do: Ontic.Secrets.Builtin
  def terminal_runners, do: ~w(hc)
  def default_seed_set, do: :starter

  # A Home host can seed one project with its own project manager
  # (Ontic.Ontology.Seeds). A map with :project and :lead, or nil for none.
  def seed_project, do: nil

  def services, do: %{}
  def work_mounts, do: []
  def work_skills, do: []
  def mcpd_approved, do: []
  def mcpd_lifecycle, do: %{}
  def ship_label, do: "io.ontic.ship"
  def project_label, do: "My app"
  def prompt_examples, do: %{}

  def v1_home_row, do: "the home row"
  def plain_v1, do: nil

  def owner, do: "Owner"
  def label, do: "needs-owner"
  def profile, do: "work"
  def mcp_profile, do: "ontic-work"
  def project, do: "my-app"
  def remote, do: "the other computer"
  def github_account, do: nil
  def known_hosts, do: []
  def work_owners, do: []
  def vault_folder, do: "notes"
  def registry, do: "ontic"
  def diagnose, do: "src/ontic"
  def boards, do: []
  def shim_dir, do: ".local/bin"
  def shim(name), do: ".local/bin/#{name}"
  def repos(_home), do: [roots: [], domain_rules: [], work_owners: []]
  def profiles, do: []
end
