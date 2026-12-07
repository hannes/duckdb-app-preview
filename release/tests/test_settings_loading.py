"""The scripts that read release/release.env stop when it cannot be read.

They read it through release/load-env.sh, which refuses a file with an unknown key. A refusal
must end the script: carrying on with whatever was read before the bad line (or with nothing)
would build with the defaults, in particular with APP_BUILD=1, a build older than the ones
that are published.

Each script runs in a copy of its own folder layout, in a temporary directory, with a broken
release.env; none of them gets far enough to build, sign or download anything.
"""
import os
import shutil
import subprocess
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
RELEASE = os.path.dirname(HERE)
ROOT = os.path.dirname(RELEASE)

GOOD = """PUBLIC_FEED_URL=https://example.org/feed/appcast-macos.xml
PUBLIC_DOWNLOAD_URL_TEMPLATE=https://example.org/{tag}/{file}
SPARKLE_PUBLIC_ED_KEY=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=
CODESIGN_IDENTITY=Developer ID Application: Nobody (0000000000)
APP_VERSION=0.1.0
"""
FEED = """<?xml version="1.0" encoding="utf-8"?>
<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0"><channel><title>DuckDB</title>
<item><title>DuckDB %(version)s</title><sparkle:version>%(build)s</sparkle:version>
<sparkle:shortVersionString>%(version)s</sparkle:shortVersionString></item></channel></rss>
"""


class SettingsLoading(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="duckdb-settings-test-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        os.makedirs(os.path.join(self.tmp, "release"))
        os.makedirs(os.path.join(self.tmp, "scripts"))
        for name in ("load-env.sh", "release-local.sh", "test-update-local.sh", "check-published.sh", "appcast.py"):
            shutil.copy(os.path.join(RELEASE, name), os.path.join(self.tmp, "release", name))
        shutil.copy(os.path.join(ROOT, "scripts", "build-app.sh"), os.path.join(self.tmp, "scripts", "build-app.sh"))

    def settings(self, text):
        with open(os.path.join(self.tmp, "release", "release.env"), "w", encoding="utf-8") as handle:
            handle.write(text)

    def run_script(self, *command, **more):
        env = {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": self.tmp, "SKIP_TESTS": "1"}
        env.update(more)
        return subprocess.run(["/bin/bash"] + list(command), cwd=self.tmp, env=env, capture_output=True, text=True, timeout=120)

    def test_the_loader_refuses_an_unknown_key(self):
        self.settings(GOOD + "APP_BUILD =7\n")
        result = self.run_script("release/load-env.sh")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("unknown key", result.stderr)

    def test_build_app_stops_at_a_broken_settings_file(self):
        # The bad line is the last one: everything before it was read. Carrying on would
        # build with APP_BUILD=1.
        self.settings(GOOD + "APP_BUILD =7\n")
        result = self.run_script("scripts/build-app.sh")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("unknown key", result.stderr)
        self.assertNotIn("==>", result.stdout, "the build went on after release.env was refused")

    def test_release_local_stops_at_a_broken_settings_file(self):
        self.settings("APP_BILD=7\n" + GOOD)
        result = self.run_script("release/release-local.sh", "--dry-run", "--allow-dirty")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("unknown key", result.stderr)
        self.assertNotIn("CODESIGN_IDENTITY", result.stderr, "the release went on after release.env was refused")

    def test_the_update_test_stops_at_a_broken_settings_file(self):
        self.settings("APP_BILD=7\n" + GOOD)
        os.makedirs(os.path.join(self.tmp, "dist"))
        os.makedirs(os.path.join(self.tmp, "build", "DuckDB.app"))
        with open(os.path.join(self.tmp, "dist", "manifest-macos.json"), "w", encoding="utf-8") as handle:
            handle.write('{"file": "DuckDB-0.0.0-macos.zip", "version": "0.0.0"}\n')
        result = self.run_script("release/test-update-local.sh", "prepare")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("unknown key", result.stderr)
        self.assertNotIn("not found", result.stderr, "the script went on after release.env was refused")

    def test_release_local_gets_the_settings_of_a_good_file(self):
        # It gets as far as looking for the signing identity named in the file (which does
        # not exist), and no further.
        self.settings(GOOD + "APP_BUILD=7\n")
        result = self.run_script("release/release-local.sh", "--dry-run", "--allow-dirty")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("the identity 'Developer ID Application: Nobody (0000000000)' is not in a keychain", result.stderr)

    def test_release_local_does_not_take_a_tree_git_cannot_read_for_a_clean_one(self):
        # The copy is not a git repository: `git status` fails and prints nothing, which
        # used to read as "nothing changed", and the release went on as from commit "unknown".
        self.settings(GOOD + "APP_BUILD=7\n")
        result = self.run_script("release/release-local.sh", "--dry-run")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("git cannot say what is being released", result.stderr)
        self.assertNotIn("checking settings", result.stdout, "the release went on without knowing what it releases")
        # Said explicitly, it goes on (as far as the signing identity, which does not exist).
        result = self.run_script("release/release-local.sh", "--dry-run", "--allow-dirty")
        self.assertIn("checking settings", result.stdout)
        self.assertIn("commit unknown (with uncommitted changes)", result.stdout)

    def test_release_local_needs_the_apps_own_version(self):
        # The version is the app's own and is in the file: there is nothing to fall back on.
        self.settings(GOOD.replace("APP_VERSION=0.1.0\n", "") + "APP_BUILD=7\n")
        result = self.run_script("release/release-local.sh", "--dry-run", "--allow-dirty")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("APP_VERSION in release/release.env must be X.Y.Z", result.stderr)
        for bad in ("2.0.1.18", "latest", "0.1"):
            self.settings(GOOD.replace("APP_VERSION=0.1.0", "APP_VERSION=" + bad) + "APP_BUILD=7\n")
            result = self.run_script("release/release-local.sh", "--dry-run", "--allow-dirty")
            self.assertIn("APP_VERSION in release/release.env must be X.Y.Z", result.stderr, bad)

    def published(self, version, build, feed=None, tag=None):
        """release/check-published.sh for this version and build, after a feed with `feed`."""
        self.settings(GOOD + ("RELEASE_TAG_TEMPLATE=%s\n" % tag if tag else ""))
        path = os.path.join(self.tmp, "published.xml")
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(FEED % {"version": feed[0], "build": feed[1]} if feed else "this is not a feed")
        return self.run_script("release/check-published.sh", version, build, PUBLISHED_FEED_FILE=path)

    def test_the_first_release_of_the_new_scheme_follows_the_last_of_the_old(self):
        result = self.published("0.1.0", "18", ("2.0.1", "2.0.1.17"))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("published: version 2.0.1 (build 2.0.1.17); version 0.1.0 (build 18) is newer", result.stdout)
        # The main line's APP_BUILD, left as it is, is not a release.
        result = self.published("0.1.0", "12", ("2.0.1", "2.0.1.17"))
        self.assertEqual(result.returncode, 1)
        self.assertIn("go on from 18", result.stderr)

    def test_a_build_that_is_not_above_the_published_one_is_refused(self):
        self.assertEqual(self.published("0.1.1", "19", ("0.1.0", "18")).returncode, 0)
        for build in ("18", "17"):
            result = self.published("0.1.1", build, ("0.1.0", "18"))
            self.assertEqual(result.returncode, 1, build)
            self.assertIn("Raise APP_BUILD", result.stderr)

    def test_a_version_is_not_released_twice(self):
        result = self.published("0.1.0", "19", ("0.1.0", "18"))
        self.assertEqual(result.returncode, 1)
        self.assertIn("Raise APP_VERSION", result.stderr)
        # With the build in the tag the two releases are told apart.
        self.assertEqual(self.published("0.1.0", "19", ("0.1.0", "18"), tag="v{version}-{build}").returncode, 0)

    def test_a_feed_that_cannot_be_read_is_not_an_answer(self):
        result = self.published("0.1.0", "18")
        self.assertEqual(result.returncode, 3, result.stderr)
        self.assertIn("could not be read", result.stderr)
        result = self.run_script("release/check-published.sh", "0.1.0", "18", PUBLISHED_FEED_FILE=os.path.join(self.tmp, "none.xml"))
        self.assertEqual(result.returncode, 3, result.stderr)

    def test_a_good_settings_file_is_read(self):
        self.settings(GOOD + "APP_BUILD=7\n")
        result = self.run_script("release/load-env.sh")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("APP_BUILD=7", result.stdout.splitlines())


if __name__ == "__main__":
    unittest.main()
