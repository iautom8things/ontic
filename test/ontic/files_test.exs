defmodule Ontic.FilesTest do
  # Ontic.Files.realpath/1 and allowed?/2, the checks /files runs before it
  # serves a byte, over real symlinks in this run's tmp root, and the roots
  # a project's repo nodes give it. The catalog is one ETS table, so this
  # runs alone.
  use Ontic.DataCase, async: true

  @moduletag :web_threads

  alias Ontic.Files

  setup do
    tmp = Ontic.TestTmp.dir!("files")
    {:ok, tmp} = Files.realpath(tmp)
    vault = Path.join(tmp, "vault")
    config = Path.join(tmp, "config")
    File.mkdir_p!(Path.join(vault, "field-notes"))
    File.mkdir_p!(config)
    File.write!(Path.join(vault, "field-notes/triage.html"), "<p>notes</p>")
    File.write!(Path.join(config, "ops.key"), "not for /files")
    %{tmp: tmp, vault: vault, config: config}
  end

  @tag spec: "ontic.web.project.req.files_allowlist"
  test "'..' and symlinks resolve to the real path before the roots are checked", ctx do
    roots = [ctx.vault]
    inside = Path.join(ctx.vault, "field-notes/triage.html")
    key = Path.join(ctx.config, "ops.key")

    assert {:ok, ^inside} = Files.realpath(inside)
    assert Files.allowed?(inside, roots)

    assert {:ok, ^key} = Files.realpath(Path.join(ctx.vault, "../config/ops.key"))
    refute Files.allowed?(key, roots)

    link = Path.join(ctx.vault, "link.txt")
    File.ln_s!(key, link)
    assert {:ok, ^key} = Files.realpath(link)

    # A relative link inside a linked directory still lands outside.
    File.ln_s!("../config", Path.join(ctx.vault, "cfg"))
    assert {:ok, ^key} = Files.realpath(Path.join(ctx.vault, "cfg/ops.key"))

    # The root itself and a sibling that shares its prefix are not inside it.
    refute Files.allowed?(ctx.vault, roots)
    File.mkdir_p!(ctx.vault <> "-shadow")
    refute Files.allowed?(Path.join(ctx.vault <> "-shadow", "x.txt"), roots)

    assert {:error, :enoent} = Files.realpath(Path.join(ctx.vault, "nope/triage.html"))
    a = Path.join(ctx.tmp, "a")
    b = Path.join(ctx.tmp, "b")
    File.ln_s!(b, a)
    File.ln_s!(a, b)
    assert {:error, :eloop} = Files.realpath(a)
  end
end
