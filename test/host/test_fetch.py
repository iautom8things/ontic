"""What bin/ontic-fetch refuses: python3 -B test/host/test_fetch.py."""
from datetime import datetime, timedelta, timezone
import hashlib
from importlib.machinery import SourceFileLoader
from importlib.util import module_from_spec, spec_from_loader
import io
import json
import os
from pathlib import Path
import tarfile
import tempfile
import unittest
from unittest.mock import patch

TREE = Path(__file__).resolve().parents[2]
loader = SourceFileLoader("ontic_fetch", str(TREE / "bin/ontic-fetch"))
fetcher = module_from_spec(spec_from_loader("ontic_fetch", loader))
loader.exec_module(fetcher)

FEED = fetcher.feed
OLD, NEW = "a" * 40, "b" * 40
NAME = "ontic-0.2.43-linux-arm64-sqlite.tar.gz"

# Checks the digest as gh does, and stops when a login would reach it.
GH = """#!/usr/bin/env python3
import hashlib, json, os, sys
assert "GH_TOKEN" not in os.environ and not os.listdir(os.environ["GH_CONFIG_DIR"])
archive, bundle = sys.argv[3], sys.argv[5]
result = json.load(open(bundle))
digest = hashlib.sha256(open(archive, "rb").read()).hexdigest()
if digest not in [s["digest"]["sha256"] for s in result["statement"]["subject"]]:
    sys.exit("no attestation matches")
print(json.dumps([dict(verificationResult=result)]))
"""


def pack():
    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode="w:gz") as tar:
        member = tarfile.TarInfo("release/bin/ontic")
        member.size = 2
        tar.addfile(member, io.BytesIO(b"ok"))
    return buffer.getvalue()


class FetchTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.into = self.root / "builds"
        (self.root / "gh").write_text(GH)
        (self.root / "gh").chmod(0o755)
        self.archive = pack()
        # gzip stamps the second, so a second pack() can differ from the first.
        self.digest = hashlib.sha256(self.archive).hexdigest()
        self.certificate = dict(
            sourceRepositoryURI=fetcher.SOURCE, sourceRepositoryRef="refs/heads/main", sourceRepositoryDigest=NEW,
            buildSignerURI=fetcher.SIGNER, buildConfigURI=fetcher.CALLER, runnerEnvironment="github-hosted")
        self.subject = NAME
        self.releases = [self.release("0.2.43", NAME)]
        self.trees = {OLD: {"packaging/verify.py": "1", "lib/a.ex": "1"},
                      NEW: {"packaging/verify.py": "1", "lib/a.ex": "2"}}
        self.compared = "ahead"
        self.downloads, self.asked = [], []
        for change in (patch.dict(os.environ, PATH=f"{self.root}:{os.environ['PATH']}", GH_TOKEN=NEW),
                       patch.object(fetcher, "this_platform", return_value="linux-arm64"),
                       patch.object(fetcher, "feed", self.feed), patch.object(fetcher, "published", self.published),
                       patch.object(fetcher, "api", self.api), patch.object(fetcher, "download", self.download)):
            change.start()
            self.addCleanup(change.stop)

    def release(self, version, *names, draft=False, published="2026-01-01T00:00:00Z"):
        return dict(tag_name="v" + version, draft=draft, prerelease=True, published_at=None if draft else published,
                    assets=[dict(name=name, browser_download_url=name) for name in (*names, fetcher.PROOF)])

    def feed(self, after=None):
        raise OSError("no feed")

    def published(self, url):
        tag, name = url.split("/")[-2:]
        return any(r["tag_name"] == tag and name in [a["name"] for a in r["assets"]] for r in self.releases)

    def api(self, path):
        self.asked.append(path.split("?")[0])
        if path.startswith("releases"):
            return self.releases
        if path.startswith("compare/"):
            return dict(status=self.compared, base_commit=dict(sha=OLD))
        files = self.trees[path.split("/")[-1].split("?")[0]]
        return dict(truncated=False, tree=[dict(path=p, mode="100644", type="blob", sha=s) for p, s in files.items()])

    def download(self, url, file):
        url = url.rpartition("/")[2]
        self.downloads.append(url)
        subject = [dict(name=self.subject, digest=dict(sha256=self.digest))]
        proof = dict(signature=dict(certificate=self.certificate), statement=dict(subject=subject))
        file.write_bytes(json.dumps(proof).encode() if url == fetcher.PROOF else self.archive)

    def fetch(self, **options):
        return fetcher.fetch("sqlite", into=self.into, **options)

    def refused(self, words, error=fetcher.Refused, **options):
        with self.assertRaisesRegex(error, words) as raised:
            self.fetch(**options)
        self.assertIs(type(raised.exception), error)

    def installed(self, build):
        folder = self.root / "installed"
        (folder / "release").mkdir(parents=True, exist_ok=True)
        (folder / "proof.json").write_text(json.dumps(dict(build=build, commit=OLD)))
        return str(folder / "release")

    def test_unpacks_the_newest_build_and_records_what_was_proven(self):
        self.releases += [self.release("0.2.9", NAME.replace("43", "9")), self.release("0.2.50", draft=True),
                          self.release("0.2.51", NAME.replace("43", "51").replace("sqlite", "postgres"))]
        folder = self.fetch(installed=self.installed(42))
        self.assertEqual(folder, self.into / NAME.removesuffix(".tar.gz"))
        self.assertEqual((folder / "release/bin/ontic").read_text(), "ok")
        proof = json.loads((folder / "proof.json").read_text())
        self.assertEqual((proof["build"], proof["commit"], proof["database"]), (43, NEW, "sqlite"))
        self.assertEqual(self.fetch(), folder)
        self.assertEqual(self.downloads, [fetcher.PROOF, NAME])
        self.assertEqual([file for file in self.into.iterdir() if file.name != fetcher.KEPT], [folder])

    def test_passes_over_a_build_that_is_too_young(self):
        young = f"{datetime.now(timezone.utc) - timedelta(minutes=50):%Y-%m-%dT%H:%M:%SZ}"
        self.releases += [self.release("0.2.44", NAME.replace("43", "44"), published=young),
                          self.release("0.2.50", draft=True)]
        self.assertEqual(self.fetch(min_age=60).name, NAME.removesuffix(".tar.gz"))
        self.refused("is the newest", fetcher.NothingNewer, installed=self.installed(43), min_age=60)
        self.refused("The proof is for", installed=self.installed(43), min_age=40)
        self.releases = self.releases[1:]
        self.refused("No published build for linux-arm64 on sqlite is 60 minutes old", min_age=60)

    def test_refuses_changed_bytes(self):
        self.archive += b"x"
        self.refused("proof does not hold")
        self.assertEqual(list(self.into.iterdir()), [])

    def test_refuses_another_source(self):
        workflows = fetcher.SOURCE + "/.github/workflows/"
        for field, value in (("sourceRepositoryURI", "https://github.com/someone/ontic"),
                             ("buildSignerURI", workflows + "other.yml@refs/heads/main"),
                             ("buildConfigURI", workflows + "other.yml@refs/heads/main"),
                             ("runnerEnvironment", "self-hosted"),
                             ("sourceRepositoryRef", "refs/pull/7/merge")):
            with self.subTest(field), patch.dict(self.certificate, {field: value}):
                self.refused("The proof says " + field)
                self.assertEqual(list(self.into.iterdir()), [])

    def test_refuses_a_build_for_another_machine_or_database(self):
        for other in (NAME.replace("linux", "darwin"), NAME.replace("sqlite", "postgres"), NAME.replace("43", "9")):
            self.subject = other
            self.refused(f"The proof is for {other}")
        self.releases = [self.release("0.2.43", NAME.replace("sqlite", "postgres"))]
        self.refused("No published build for linux-arm64 on sqlite")

    def test_takes_the_intel_mac_build_only_from_its_own_workflow(self):
        self.subject = NAME.replace("linux-arm64", "darwin-x86_64")
        self.releases.append(self.release("0.2.43-darwin-x86_64", self.subject))
        with patch.object(fetcher, "this_platform", return_value="darwin-x86_64"):
            self.refused("The proof says buildConfigURI")
            self.certificate["buildConfigURI"] = fetcher.INTEL_MAC_CALLER
            self.assertEqual(self.fetch().name, self.subject.removesuffix(".tar.gz"))
        self.subject = NAME
        self.refused("The proof says buildConfigURI")

    def test_a_candidate_becomes_stable_when_it_loses_its_label(self):
        candidate = dict(self.release("0.2.43", NAME), tag_name="stable-0.2.43")
        self.releases = [self.release("0.2.44", NAME.replace("43", "44")), candidate]
        self.refused("No published stable build", channel="stable")
        # A file main published keeps its proof.
        folder = self.fetch(channel="candidate")
        self.assertEqual(folder.name, NAME.removesuffix(".tar.gz") + "-stable")
        candidate["prerelease"] = False
        self.assertEqual(self.fetch(channel="stable"), folder)
        self.refused("is the newest", fetcher.NothingNewer, channel="stable", installed=self.installed(43))
        self.refused("The proof is for")

    def test_takes_a_stable_branch_only_from_its_own_workflow_and_line(self):
        self.releases = [dict(self.release("0.2.43", NAME), tag_name="stable-0.2.43", prerelease=False),
                         self.release("0.2.43", NAME)]
        workflow = f"{fetcher.SOURCE}/.github/workflows/stable.yml@refs/heads/stable/"
        for line, refused in (("0.3", "sourceRepositoryRef"), ("0.2", None)):
            self.certificate.update(sourceRepositoryRef="refs/heads/stable/" + line,
                                    buildSignerURI=workflow + line, buildConfigURI=workflow + line)
            self.refused("The proof says sourceRepositoryRef")
            if refused:
                self.refused("The proof says " + refused, channel="stable")
        with patch.dict(self.certificate, buildSignerURI=fetcher.SIGNER):
            self.refused("The proof says buildSignerURI", channel="stable")
        self.assertTrue(self.fetch(channel="stable").is_dir())

    def test_refuses_a_build_that_is_not_newer(self):
        for build in (43, 44):
            self.refused("is the newest", fetcher.NothingNewer, installed=self.installed(build))
        self.assertEqual(self.downloads, [])
        self.compared = "identical"
        self.refused("is the newest", fetcher.NothingNewer, installed=OLD)
        for self.compared in ("behind", "diverged"):
            self.refused("does not come after", installed=OLD)

    def test_asks_before_a_change_of_the_release_files(self):
        self.trees[NEW]["packaging/verify.py"] = "2"
        self.trees[OLD]["bin/ontic-fetch"] = "1"
        for installed in (self.installed(42), OLD):
            for approved in (None, OLD):
                self.refused("changed: bin/ontic-fetch, packaging/verify.py", fetcher.NeedsApproval,
                             installed=installed, approved=approved)
            self.assertTrue(self.fetch(installed=installed, approved=NEW).is_dir())

    def test_an_approval_holds_while_the_release_files_stay_as_they_were_read(self):
        read = "c" * 40
        self.trees[NEW]["packaging/verify.py"] = "2"
        self.trees[read] = {"packaging/verify.py": "2", "lib/a.ex": "1"}
        self.assertTrue(self.fetch(installed=OLD, approved=read).is_dir())
        self.trees[NEW]["packaging/verify.py"] = "3"
        (self.into / fetcher.KEPT).unlink()
        self.refused("changed: packaging/verify.py", fetcher.NeedsApproval, installed=OLD, approved=read)

    def test_asks_for_the_files_of_a_commit_once(self):
        installed = self.installed(42)
        self.fetch(installed=installed)
        self.assertEqual([path for path in self.asked if "trees" in path], [f"git/trees/{OLD}", f"git/trees/{NEW}"])
        self.asked.clear()
        self.fetch(installed=installed)
        self.assertNotIn("trees", str(self.asked))

    def test_asks_again_when_what_it_kept_is_of_no_use(self):
        installed = self.installed(42)
        kept = self.into / fetcher.KEPT
        self.fetch(installed=installed)
        good = kept.read_text()
        for bad in ("", "{", "[]", "null", '"x"', good[:-20], good.replace("packaging/", "other/", 1),
                    json.dumps(dict(watched=fetcher.RELEASE_FILES, commits={OLD: {"bin/ontic": "1"}})),
                    json.dumps(dict(watched=fetcher.RELEASE_FILES, commits=[OLD]))):
            with self.subTest(bad):
                kept.write_text(bad)
                self.asked.clear()
                self.assertTrue(self.fetch(installed=installed).is_dir())
                self.assertIn(f"git/trees/{OLD}", self.asked)
                self.assertEqual(kept.read_text(), good)
        kept.unlink()
        kept.mkdir()
        self.assertTrue(self.fetch(installed=installed).is_dir())

    def test_a_change_still_needs_a_person_from_what_it_kept(self):
        self.trees[NEW]["packaging/verify.py"] = "2"
        for _ in range(2):
            self.refused("changed: packaging/verify.py", fetcher.NeedsApproval, installed=self.installed(42))
        self.assertEqual(self.asked.count(f"git/trees/{NEW}"), 1)

    def test_the_watched_release_files_exist(self):
        for file in fetcher.RELEASE_FILES:
            self.assertTrue((TREE / file).exists(), file)


class FeedTests(FetchTests):
    """All of the above again, with the releases from the feed."""

    def feed(self, after=None):
        tags = [(r["tag_name"], r["published_at"]) for r in self.releases if not r["draft"]]
        start = [tag for tag, _ in tags].index(after) + 1 if after else 0
        return tags[start:start + 10]

    def test_a_look_that_finds_nothing_newer_asks_the_api_nothing(self):
        self.refused("is the newest", fetcher.NothingNewer, installed=self.installed(43))
        self.assertEqual(self.asked, [])

    def test_goes_on_to_older_releases_of_the_feed(self):
        others = [self.release(f"0.2.{n}", NAME.replace("43", str(n)).replace("arm64", "x86_64")) for n in range(60, 44, -1)]
        self.releases = others + self.releases
        self.assertEqual(self.fetch().name, NAME.removesuffix(".tar.gz"))
        self.assertEqual(self.asked, [])

    def test_reads_the_feed_as_github_writes_it(self):
        page = b"""<?xml version="1.0" encoding="UTF-8"?>
<feed xmlns="http://www.w3.org/2005/Atom"><id>tag:github.com,2008:https://github.com/o/r/releases</id>
<updated>2026-01-01T00:00:00Z</updated><entry><id>tag:github.com,2008:Repository/15/v0.2.43</id>
<updated>2026-01-02T03:04:05Z</updated><title>0.2.43</title></entry></feed>"""
        with patch.object(fetcher, "urlopen", lambda *_, **__: io.BytesIO(page)):
            self.assertEqual(FEED(), [("v0.2.43", "2026-01-02T03:04:05Z")])
        for bad in (b"", b"<html><p>", b"{}"):
            with patch.object(fetcher, "feed", FEED), patch.object(fetcher, "urlopen", lambda *_, **__: io.BytesIO(bad)):
                self.asked.clear()
                self.assertTrue(self.fetch().is_dir())
                self.assertEqual(self.asked, ["releases"])


if __name__ == "__main__":
    unittest.main()
