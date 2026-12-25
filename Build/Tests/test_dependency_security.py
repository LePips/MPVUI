"""Exercise warm Android builds and native update verification without external services."""

import hashlib
import io
import json
from pathlib import Path
import re
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import Mock, patch
from urllib.request import Request

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from Android import build
from native_inputs import LOCK_PATH, load
import update_dependencies as updates

ROOT = Path(__file__).resolve().parents[2]


class DependencySecurityTests(unittest.TestCase):
    def test_warm_build_uses_verified_archive_even_when_a_previous_extraction_exists(self):
        with (
            tempfile.TemporaryDirectory() as temporary,
            patch.object(build, "checkout"),
            patch.object(build.subprocess, "check_output", return_value=b""),
            patch.object(build, "WORK", Path(temporary)),
        ):
            work = Path(temporary)
            (work / "upstream/buildscripts/scripts").mkdir(parents=True)
            (work / "downloads").mkdir()
            lock = {"archives": {}, "sources": [], "git": {}, "recipe": "fixture", "minimumAPI": 24}
            archive = work / "downloads/fixture.tar.gz"
            source = work / "upstream/buildscripts/deps/fixture"
            source.mkdir(parents=True)
            (source / "stale").touch()
            for content in (b"original", b"patched"):
                with tarfile.open(archive, "w:gz") as bundle:
                    member = tarfile.TarInfo("fixture/version")
                    member.size = len(content)
                    bundle.addfile(member, io.BytesIO(content))
                lock["archives"]["fixture"] = {"url": "https://example.invalid/" + archive.name, "sha256": build.digest(archive)}
                build.prepare(lock, work, work)
                self.assertEqual((source / "version").read_bytes(), content)
                self.assertFalse((source / "stale").exists())
                with patch.object(tarfile, "open", side_effect=AssertionError("extracted an unchanged dependency")):
                    build.prepare(lock, work, work)

    def test_failed_checksum_does_not_replace_the_download_cache(self):
        with tempfile.TemporaryDirectory() as temporary, patch.object(build, "WORK", Path(temporary)):
            cache = Path(temporary) / "downloads/library.tar.gz"
            cache.parent.mkdir()
            cache.write_bytes(b"previous")

            def download(*args):
                self.assertIn("=https", args)
                args[-1].write_bytes(b"incomplete")

            with patch.object(build, "run", side_effect=download), self.assertRaisesRegex(RuntimeError, "Checksum mismatch"):
                build.download({"url": "https://example.org/library.tar.gz", "sha256": "a" * 64})
            self.assertEqual(cache.read_bytes(), b"previous")
            self.assertEqual(list(cache.parent.iterdir()), [cache])

    def test_source_extraction_keeps_local_links_and_build_timestamps_but_strips_privileged_modes(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            target = root / "deps/library"
            archive = root / "library.tar"
            with tarfile.open(archive, "w") as bundle:
                script = tarfile.TarInfo("library/configure")
                script.mode = 0o6755
                script.mtime = 1000000000
                bundle.addfile(script)
                link = tarfile.TarInfo("library/build")
                link.type = tarfile.SYMTYPE
                link.linkname = "configure"
                bundle.addfile(link)
            build.extract_archive(target, archive, build.digest(archive))
            self.assertEqual((target / "build").readlink(), Path("configure"))
            self.assertEqual((target / "configure").stat().st_mode & 0o7777, 0o755)
            self.assertEqual((target / "configure").stat().st_mtime, script.mtime)

    def test_failed_archive_does_not_escape_staging_or_replace_good_sources(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            target = root / "deps/library"
            target.mkdir(parents=True)
            (target / "original").touch()
            archive = root / "archive.tar"
            for name, link in (("library/../../outside", ""), ("library/link", "../../outside")):
                with tarfile.open(archive, "w") as bundle:
                    member = tarfile.TarInfo(name)
                    if link:
                        member.type = tarfile.SYMTYPE
                        member.linkname = link
                    bundle.addfile(member)
                with self.assertRaisesRegex(ValueError, "Unsafe archive"):
                    build.extract_archive(target, archive, build.digest(archive))
                self.assertTrue((target / "original").is_file())
                self.assertFalse((root / "outside").exists())
                self.assertFalse((root / ".mpvui-archives/library").exists())

    def test_all_includes_each_android_dependency_and_apple_source_exactly_once(self):
        lock = load(ROOT)
        components = updates.components(lock)
        for section in ("archives", "git"):
            for name in lock["android"][section]:
                self.assertEqual(components.count("android-" + name), 1)
        for name in ("gnutls", "libtasn1"):
            self.assertEqual(components.count("apple-" + name), 1)
        for group in updates.sdk_groups(lock).values():
            self.assertTrue(all(item["kind"] == "prebuilt-sdk" for item in group))

    def test_archive_update_stays_on_the_locked_tls_api_line_and_verifies_asset(self):
        def release(version):
            name = f"mbedtls-{version}.tar.bz2"
            url = f"https://github.com/Mbed-TLS/mbedtls/releases/download/mbedtls-{version}/{name}"
            asset = {"name": name, "browser_download_url": url, "digest": "sha256:" + "a" * 64}
            return {"tag_name": f"mbedtls-{version}", "draft": False, "prerelease": False, "assets": [asset]}

        upstream = Mock()
        candidate = release("3.6.99")
        upstream.releases.return_value = [release("4.0.0"), candidate]
        upstream.asset_digest.return_value = "a" * 64
        outputs, changes = updates.prepare_update(ROOT, "android-mbedtls", upstream)
        self.assertEqual(changes[0].version, "3.6.99")
        expected = load(ROOT)
        expected["android"]["archives"]["mbedtls"].update(url=changes[0].link, sha256="a" * 64)
        self.assertEqual(json.loads(outputs[LOCK_PATH]), expected)
        upstream.asset_digest.assert_called_once_with(candidate["assets"][0])
        candidate["assets"][0]["browser_download_url"] = "https://example.invalid/archive"
        with self.assertRaisesRegex(ValueError, "Unexpected asset"):
            updates.prepare_update(ROOT, "android-mbedtls", upstream)
        upstream.asset_digest.assert_called_once()

    def test_directory_updates_retain_the_original_host_and_ignore_prereleases(self):
        archive = {"version": "3.8.14", "url": "https://example.org/v3.8/gnutls-3.8.14.tar.xz"}
        upstream = Mock()
        upstream.filenames.return_value = ["gnutls-3.8.15.tar.xz", "gnutls-3.8.16-rc.tar.xz", "gnutls-3.9.1.tar.xz"]
        upstream.asset_digest.return_value = "d" * 64
        updates.update_archive("apple-gnutls", archive, upstream)
        self.assertEqual(archive["version"], "3.8.15")
        self.assertEqual(archive["url"], "https://example.org/v3.8/gnutls-3.8.15.tar.xz")
        self.assertEqual(archive["sha256"], "d" * 64)

    def test_android_release_tags_are_component_specific_and_peel_annotated_tags(self):
        upstream = updates.Upstream()
        tags = {"2.3.5": "a" * 40, "libdovi-3.4.0": "b" * 40, "VER-2-15-0": "c" * 40, "VER-2-15-0^{}": "d" * 40}
        with patch.object(upstream, "tags", return_value=tags):
            self.assertEqual(upstream.source_release({"id": "libdovi", "url": "fixture"}), ("libdovi-3.4.0", "b" * 40))
            self.assertEqual(upstream.source_release({"id": "freetype2", "url": "fixture"}), ("VER-2-15-0", "d" * 40))

    def test_git_updates_skip_non_descendants_and_check_android_patches(self):
        upstream = Mock()
        upstream.source_release.return_value = ("v7.999.0", "d" * 40)
        upstream.descends_from.return_value = False
        self.assertEqual(updates.prepare_update(ROOT, "android-libplacebo", upstream), ({}, []))
        upstream.descends_from.return_value = True
        with patch.object(updates, "verify_patches") as verify:
            outputs, changes = updates.prepare_update(ROOT, "android-libplacebo", upstream)
        updated = json.loads(outputs[LOCK_PATH])["android"]["git"]["libplacebo"]
        self.assertEqual(updated["commit"], "d" * 40)
        self.assertEqual(changes[0].version, "v7.999.0")
        verify.assert_called_once_with(ROOT, {"id": "libplacebo", **updated}, {"android": updated["patches"]})

    def test_release_download_rejects_tampering_and_insecure_redirects(self):
        payload = b"BZharchive"
        response = io.BytesIO(payload)
        response.headers = {}
        asset = {
            "browser_download_url": "https://example.org/library.tar.bz2",
            "name": "library.tar.bz2",
            "digest": "sha256:" + hashlib.sha256(b"expected").hexdigest(),
            "size": len(payload),
        }
        with patch.object(updates, "download", return_value=response), self.assertRaisesRegex(ValueError, "checksum mismatch"):
            updates.Upstream().asset_digest(asset)
        with self.assertRaisesRegex(ValueError, "Insecure"):
            updates.SecureRedirects().redirect_request(Request(asset["browser_download_url"]), None, 302, "", {}, "http://example.org")

    def test_release_api_token_does_not_follow_redirects(self):
        with patch.dict("os.environ", {"GH_TOKEN": "fixture"}), patch.object(updates, "download", return_value=io.BytesIO(b"[]")) as api:
            updates.Upstream().releases("example/library")
        request = api.call_args.args[0]
        self.assertEqual(request.get_header("Authorization"), "Bearer fixture")
        redirected = updates.SecureRedirects().redirect_request(request, None, 302, "", {}, "https://example.org")
        self.assertIsNone(redirected.get_header("Authorization"))

    def test_dependency_workflow_separates_update_checks_from_write_permissions(self):
        workflow = (ROOT / ".github/workflows/dependency-updates.yml").read_text()
        resolve, propose = workflow.split("\n  propose:")
        self.assertIn('just update -- --component "$component"', resolve)
        self.assertNotIn(": write", resolve)
        self.assertNotIn("just update", propose)
        self.assertIn("add-paths: Build/Inputs.lock.json", propose)
        actions = re.findall(r"uses: (\S+)", workflow)
        self.assertTrue(actions)
        for action in actions:
            self.assertRegex(action, r"@[a-f0-9]{40}$")
        self.assertEqual(workflow.count("persist-credentials: false"), workflow.count("actions/checkout@"))
