"""Unit tests for the appcast generator (release/make-appcast.py). Standard library only.

Run from release/:  python3 -m unittest discover -s tests -t .
"""
import importlib.util
import os
import subprocess
import sys
import tempfile
import json
import unittest
import xml.etree.ElementTree as ET

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.join(HERE, "..", "make-appcast.py")
spec = importlib.util.spec_from_file_location("make_appcast", SCRIPT)
make_appcast = importlib.util.module_from_spec(spec)
spec.loader.exec_module(make_appcast)

NS = {"s": "http://www.andymatuschak.org/xml-namespaces/sparkle"}
S = "{%s}" % NS["s"]
SIG = "A" * 86 + "=="
GITHUB = "https://github.com/hannes/duckdb-app-preview/releases/download/{tag}/{file}"
FLAT = "https://install.duckdb.org/app/macos/{file}"


def manifest(version, build=None, **over):
    """A release. Without a build: one of the old scheme (build <version>.1), which had a
    release per DuckDB version; with one: the app's own version and its build number."""
    m = {"version": version, "build": str(build) if build is not None else version + ".1", "file": "DuckDB-%s-macos.zip" % version,
         "length": 1000 + len(version), "edSignature": SIG, "sha256": "0" * 64, "minimumSystemVersion": "13.0",
         "releaseNotes": "Notes for %s & <more>" % version, "publishedAt": 1794000000000}
    m.update(over)
    return m


def pairs(*manifests):
    return [("m%d" % i, m) for i, m in enumerate(manifests)]


class Build(unittest.TestCase):
    def items(self, xml):
        return ET.fromstring(xml).findall("channel/item")

    def test_newest_first_by_build_with_public_urls(self):
        # The build decides, not the version (which is for people: 0.9.0 was released last here).
        xml = make_appcast.build(pairs(manifest("0.1.0", 18), manifest("0.9.0", 100), manifest("0.10.0", 99)), GITHUB)
        items = self.items(xml)
        self.assertEqual([i.find("s:version", NS).text for i in items], ["100", "99", "18"])
        self.assertEqual([i.find("s:shortVersionString", NS).text for i in items], ["0.9.0", "0.10.0", "0.1.0"])
        first = items[0]
        enc = first.find("enclosure")
        self.assertEqual(enc.get("url"),
                         "https://github.com/hannes/duckdb-app-preview/releases/download/v0.9.0/DuckDB-0.9.0-macos.zip")
        self.assertNotIn("?", enc.get("url"))
        self.assertEqual(enc.get("length"), str(1000 + len("0.9.0")))
        self.assertEqual(enc.get(S + "edSignature"), SIG)
        self.assertEqual(first.find("s:minimumSystemVersion", NS).text, "13.0")
        desc = first.find("description")
        self.assertEqual(desc.text, "Notes for 0.9.0 & <more>")
        self.assertEqual(desc.get(S + "format"), "plain-text")

    def test_the_first_build_with_its_own_version_is_newer_than_the_old_scheme(self):
        """2.0.1.17 was the last build named after DuckDB; 0.1.0 (build 18) comes after it."""
        xml = make_appcast.build(pairs(manifest("2.0.1", "2.0.1.17"), manifest("0.1.0", 18), manifest("2.0.0")), GITHUB, expect_newest="18")
        items = self.items(xml)
        self.assertEqual([i.find("s:version", NS).text for i in items], ["18", "2.0.1.17", "2.0.0.1"])
        self.assertEqual([i.find("s:shortVersionString", NS).text for i in items], ["0.1.0", "2.0.1", "2.0.0"])
        self.assertTrue(items[0].find("enclosure").get("url").endswith("/download/v0.1.0/DuckDB-0.1.0-macos.zip"))
        # The old releases keep the addresses they were published at, when their template is given.
        xml = make_appcast.build(pairs(manifest("2.0.1", "2.0.1.17")), GITHUB, "v{version}-{build}")
        self.assertTrue(self.items(xml)[0].find("enclosure").get("url").endswith("/download/v2.0.1-17/DuckDB-2.0.1-macos.zip"))

    def test_the_download_address_is_independent_of_the_feed(self):
        """The feed can be on duckdb.org and the archives elsewhere: only the template counts."""
        xml = make_appcast.build(pairs(manifest("0.1.0", 18)), FLAT)
        self.assertEqual(self.items(xml)[0].find("enclosure").get("url"),
                         "https://install.duckdb.org/app/macos/DuckDB-0.1.0-macos.zip")
        xml = make_appcast.build(pairs(manifest("0.1.0", 18)), "https://example.org/{version}/{build}/{file}", "r{build}")
        self.assertEqual(self.items(xml)[0].find("enclosure").get("url"),
                         "https://example.org/0.1.0/18/DuckDB-0.1.0-macos.zip")

    def test_expect_newest(self):
        make_appcast.build(pairs(manifest("0.1.0", 18), manifest("0.1.1", 19)), GITHUB, expect_newest="19")
        with self.assertRaises(make_appcast.AppcastError):
            make_appcast.build(pairs(manifest("0.1.0", 18), manifest("0.1.1", 19)), GITHUB, expect_newest="18")
        with self.assertRaises(make_appcast.AppcastError):
            make_appcast.build(pairs(manifest("0.1.0", 18)), GITHUB, expect_newest="19")
        with self.assertRaises(make_appcast.AppcastError):       # what the old scheme would have said
            make_appcast.build(pairs(manifest("0.1.0", 18)), GITHUB, expect_newest="0.1.0.18")

    def test_one_bad_manifest_stops_everything(self):
        bad = [manifest("2.0.1", file="../../evil.zip"), manifest("2.0.1", edSignature="x"),
               manifest("2.0.1", length=0), manifest("2.0.1", build="latest"), {"version": None}, [], "x"]
        for m in bad:
            with self.assertRaises(make_appcast.AppcastError, msg=repr(m)):
                make_appcast.build(pairs(manifest("2.0.0"), m), GITHUB)

    def test_duplicates_and_empty_are_refused(self):
        with self.assertRaises(make_appcast.AppcastError):
            make_appcast.build(pairs(manifest("2.0.0"), manifest("2.0.0")), GITHUB)
        with self.assertRaises(make_appcast.AppcastError):       # one build number, two versions
            make_appcast.build(pairs(manifest("0.1.0", 18), manifest("0.1.1", 18)), GITHUB)
        with self.assertRaises(make_appcast.AppcastError):
            make_appcast.build([], GITHUB)

    def test_the_template_must_be_a_plain_https_address_ending_in_the_file(self):
        for template in ("http://install.duckdb.org/app/{file}", "https://install.duckdb.org/app/", "https://install.duckdb.org/app",
                         "https://install.duckdb.org/{file}?x=1", "install.duckdb.org/{file}", "https://user@install.duckdb.org/{file}",
                         "https://install.duckdb.org/{nonsense}/{file}", "https://install.duckdb.org/{file}/more",
                         "http://127.0.0.1:8000/{file}", "", None):
            with self.assertRaises(make_appcast.AppcastError, msg=repr(template)):
                make_appcast.build(pairs(manifest("2.0.0")), template)
        for tag in ("v{version}/{build}", "{nonsense}", "", None):
            with self.assertRaises(make_appcast.AppcastError, msg=repr(tag)):
                make_appcast.build(pairs(manifest("2.0.0")), GITHUB, tag)

    def test_a_local_address_only_when_asked_for(self):
        """release/test-update-local.sh serves the archive from this Mac; nothing else may."""
        xml = make_appcast.build(pairs(manifest("2.0.0")), "http://127.0.0.1:8123/{file}", allow_local=True)
        self.assertEqual(self.items(xml)[0].find("enclosure").get("url"), "http://127.0.0.1:8123/DuckDB-2.0.0-macos.zip")
        for template in ("http://example.org/{file}", "http://localhost.example.org:80/{file}", "http://127.0.0.1/{file}"):
            with self.assertRaises(make_appcast.AppcastError, msg=repr(template)):
                make_appcast.build(pairs(manifest("2.0.0")), template, allow_local=True)


class CommandLine(unittest.TestCase):
    def run_script(self, *args):
        return subprocess.run([sys.executable, SCRIPT, *args], capture_output=True, text=True)

    def test_writes_the_file(self):
        with tempfile.TemporaryDirectory() as tmp:
            paths = []
            for version, build in (("2.0.1", "2.0.1.17"), ("0.1.0", 18)):
                path = os.path.join(tmp, version + ".json")
                with open(path, "w") as handle:
                    json.dump(manifest(version, build), handle)
                paths.append(path)
            out = os.path.join(tmp, "appcast-macos.xml")
            res = self.run_script("--download-url-template", GITHUB, "--expect-newest", "18", "--out", out, *paths)
            self.assertEqual(res.returncode, 0, res.stderr)
            root = ET.parse(out).getroot()
            self.assertEqual(root.tag, "rss")
            self.assertEqual(len(root.findall("channel/item")), 2)

    def test_failure_writes_nothing(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "bad.json")
            with open(path, "w") as handle:
                handle.write("not json")
            out = os.path.join(tmp, "appcast-macos.xml")
            res = self.run_script("--download-url-template", GITHUB, "--out", out, path)
            self.assertEqual(res.returncode, 1)
            self.assertIn("error:", res.stderr)
            self.assertFalse(os.path.exists(out))


if __name__ == "__main__":
    unittest.main()
