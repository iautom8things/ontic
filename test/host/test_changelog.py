"""What bin/ontic-changelog lists: python3 -B test/host/test_changelog.py."""
from importlib.machinery import SourceFileLoader
from importlib.util import module_from_spec, spec_from_loader
from pathlib import Path
import unittest

loader = SourceFileLoader("ontic_changelog", str(Path(__file__).resolve().parents[2] / "bin/ontic-changelog"))
changelog = module_from_spec(spec_from_loader("ontic_changelog", loader))
loader.exec_module(changelog)

URL = "https://github.com/owner/app"


class ChangelogTests(unittest.TestCase):
    def test_groups_and_numbers_what_merged(self):
        pulls = {
            7: dict(title="fix(home)!: keep the page still", url=f"{URL}/pull/7",
                    body="Home no longer jumps.\r\n\r\n- It keeps your place.\r\n\r\n## Checks\r\n\r\nSecret detail"),
            8: dict(title="feat: open a preview", url=f"{URL}/pull/8", body="Open it.\n\nTests use a stand-in."),
        }
        commits = [("a1", "fix: an old title (#7)"), ("a2", "feat: open a preview (#8)"), ("a3", "Tidy up")]
        self.assertEqual(changelog.render(list(changelog.facts(commits, pulls, "owner/app")), "v0.1", "main"), f"""\
# Merged since v0.1, up to main

## New

### F1. feat: open a preview
{URL}/pull/8

> Open it.

## Fixed

### F2. fix(home)!: keep the page still
{URL}/pull/7

> Home no longer jumps.
> 
> - It keeps your place.

## Other

### F3. Tidy up
{URL}/commit/a3
""")


if __name__ == "__main__":
    unittest.main()
