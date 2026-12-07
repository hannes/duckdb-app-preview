"""Unit tests for release manifests and the appcast writer (release/appcast.py). Standard library only (system Python 3.9).

Run from release/:  python3 -m unittest discover -s tests -t .
"""
import os
import sys
import unittest
import xml.etree.ElementTree as ET

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))

import appcast  # noqa: E402

NS = {"sparkle": appcast.SPARKLE_NS}
SIG = "A" * 86 + "=="


def manifest(version="0.1.0", build=18, **over):
    """A release: its own version and a build number. old() is one of the scheme before."""
    m = {"version": version, "build": str(build), "file": "DuckDB-%s-macos.zip" % version,
         "length": 1234, "edSignature": SIG, "minimumSystemVersion": "13.0",
         "releaseNotes": "Fixes & <b>things</b>", "publishedAt": 1794000000000}
    m.update(over)
    return m


def old(version="2.0.0", counter=1, **over):
    return manifest(version, "%s.%d" % (version, counter), **over)


def feed(*manifests):
    items = sorted((appcast.validate_manifest(m) for m in manifests), key=lambda i: appcast.build_key(i["build"]), reverse=True)
    return appcast.build_appcast(items, lambda i: "https://h/" + i["file"])


class Manifests(unittest.TestCase):
    def test_versions_are_strict_and_compare_numerically(self):
        self.assertEqual(sorted(["0.9.0", "0.10.0", "1.0.0"], key=appcast.version_key), ["0.9.0", "0.10.0", "1.0.0"])
        for bad in ("latest", "01.2.0", "1.2", "1.2.3.4", "1.2.x", "v1.2.3", "", None, 3):
            self.assertIsNone(appcast.version_key(bad), bad)

    def test_a_build_is_one_running_number(self):
        self.assertEqual(appcast.build_key("18"), (18,))
        self.assertEqual(sorted(["100", "19", "18", "99"], key=appcast.build_key), ["18", "19", "99", "100"])
        for bad in ("0", "018", "18.0", "0.1.0", "0.1.0.18", "18a", "1234567", "", " 18", None, 18):
            self.assertIsNone(appcast.build_key(bad), bad)

    def test_the_builds_of_the_old_scheme_are_still_read_and_come_first(self):
        """Up to 2.0.1.17 a build was the DuckDB version and a counter. Sparkle compares number
        by number from the left, so every plain number from 3 is newer than all of them
        (release/sparkle-compare.swift asks Sparkle: 2.0.1.17 < 18, 18 < 19, not 18 < 2.0.1.17)."""
        self.assertEqual(appcast.build_key("2.0.0.1"), (2, 0, 0, 1))
        self.assertEqual(sorted(["18", "2.0.1.1", "19", "2.0.0.10", "2.0.1.17", "2.0.0.2"], key=appcast.build_key),
                         ["2.0.0.2", "2.0.0.10", "2.0.1.1", "2.0.1.17", "18", "19"])
        self.assertTrue(appcast.is_newer("18", "2.0.1.17"))
        self.assertTrue(appcast.is_newer("19", "18"))
        self.assertFalse(appcast.is_newer("2.0.1.17", "18"))
        self.assertFalse(appcast.is_newer("18", "18"))
        self.assertTrue(appcast.is_old_build("2.0.1.17") and not appcast.is_old_build("18"))
        # The app's version with the build behind it would have been OLDER than what is installed.
        self.assertFalse(appcast.is_newer("0.1.0.18", "2.0.1.17"))
        for bad in ("2.0.0", "2.0.0.01", "2.0.0.x", "2.0.0.1.1", "18.0.0.1", "3.0.0.1", "1.9.0.1", "", None, 2):
            self.assertIsNone(appcast.build_key(bad), bad)
            self.assertIsNone(appcast.is_newer("18", bad), bad)

    def test_valid(self):
        item = appcast.validate_manifest(manifest())
        self.assertEqual(item["file"], "DuckDB-0.1.0-macos.zip")
        self.assertEqual((item["version"], item["build"], item["buildNumber"]), ("0.1.0", "18", "18"))
        self.assertEqual(item["length"], 1234)
        # The version is the app's own: it says nothing about the build, and may be anything X.Y.Z.
        self.assertEqual(appcast.validate_manifest(manifest("3.2.1", 19))["build"], "19")
        item = appcast.validate_manifest(old("2.0.1", 17))
        self.assertEqual((item["version"], item["build"], item["buildNumber"]), ("2.0.1", "2.0.1.17", "17"))

    def test_rejects(self):
        bad = [manifest(version="latest"), manifest(file="../../secret.zip"), manifest(file="..zip"),
               manifest(file="a/b.zip"), manifest(file="DuckDB.dmg"), manifest(length=0),
               manifest(length="12"), manifest(length=True), manifest(edSignature="short"),
               manifest(edSignature=SIG + '" x="'), manifest(minimumSystemVersion="14; rm"),
               manifest(build="12a"), manifest(build="0.1.0"), manifest(build="0.1.0.18"), dict(manifest(), build=18),
               manifest(build="0"), manifest("2.0.0", "2.0.1.1"), [], None]
        for m in bad:
            self.assertIsNone(appcast.validate_manifest(m), m)

    def test_notes_optional_and_capped(self):
        self.assertEqual(appcast.validate_manifest(manifest(releaseNotes=None))["releaseNotes"], "")
        item = appcast.validate_manifest(manifest(releaseNotes="x\x00y" + "z" * 50000))
        self.assertTrue(item["releaseNotes"].startswith("xyz"))
        self.assertEqual(len(item["releaseNotes"]), appcast.MAX_NOTES)


class Appcast(unittest.TestCase):
    def test_xml(self):
        items = [appcast.validate_manifest(manifest("0.1.0", 18)),
                 appcast.validate_manifest(old("2.0.1", 17, releaseNotes=""))]
        xml = appcast.build_appcast(items, lambda i: "https://h/" + i["file"] + "?a=1&b=2")
        self.assertTrue(xml.startswith(b'<?xml version="1.0" encoding="utf-8"?>'))
        root = ET.fromstring(xml)
        self.assertEqual(root.tag, "rss")
        self.assertEqual(root.find("channel/title").text, "DuckDB")
        nodes = root.findall("channel/item")
        self.assertEqual(len(nodes), 2)
        first = nodes[0]
        self.assertEqual(first.find("title").text, "DuckDB 0.1.0")
        # Sparkle compares sparkle:version with CFBundleVersion; people see the short version.
        self.assertEqual(first.find("sparkle:version", NS).text, "18")
        self.assertEqual(first.find("sparkle:shortVersionString", NS).text, "0.1.0")
        self.assertEqual(nodes[1].find("sparkle:version", NS).text, "2.0.1.17")
        self.assertEqual(first.find("sparkle:minimumSystemVersion", NS).text, "13.0")
        desc = first.find("description")
        self.assertEqual(desc.text, "Fixes & <b>things</b>")  # round-trips, so it was escaped
        self.assertEqual(desc.get("{%s}format" % appcast.SPARKLE_NS), "plain-text")
        self.assertIn(b"Fixes &amp; &lt;b&gt;things&lt;/b&gt;", xml)
        enc = first.find("enclosure")
        self.assertEqual(enc.get("url"), "https://h/DuckDB-0.1.0-macos.zip?a=1&b=2")
        self.assertEqual(enc.get("length"), "1234")
        self.assertEqual(enc.get("{%s}edSignature" % appcast.SPARKLE_NS), SIG)
        self.assertIn(b"sparkle:edSignature=", xml)
        self.assertIn(b'xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"', xml)
        self.assertTrue(first.find("pubDate").text.endswith("GMT"))
        self.assertIsNone(nodes[1].find("description"))

    def test_empty_feed_is_valid(self):
        root = ET.fromstring(appcast.build_appcast([], lambda i: ""))
        self.assertEqual(root.findall("channel/item"), [])


class Published(unittest.TestCase):
    """What may be released after what the published feed holds (release/check-published.sh)."""

    def test_the_newest_release_of_a_feed(self):
        self.assertEqual(appcast.newest_published(feed(old("2.0.1", 17))), ("2.0.1.17", "2.0.1"))
        self.assertEqual(appcast.newest_published(feed(old("2.0.1", 17), manifest("0.1.0", 18), old("2.0.0", 1))), ("18", "0.1.0"))
        self.assertIsNone(appcast.newest_published(feed()))
        for bad in (b"", b"<html></html>", b"not xml", feed(manifest()).replace(b">18<", b">latest<")):
            with self.assertRaises(ValueError, msg=repr(bad[:40])):
                appcast.newest_published(bad)

    def test_the_first_release_with_a_version_of_its_own(self):
        """After 2.0.1.17: the build number carries on (18), and the version starts where it
        likes (0.1.0 is lower than 2.0.1, and that is not asked about)."""
        last = ("2.0.1.17", "2.0.1")
        self.assertIsNone(appcast.refusal("0.1.0", "18", last))
        self.assertIsNone(appcast.refusal("0.1.0", "40", last))
        for build in ("17", "12", "3"):         # Sparkle would take 12 for newer than 2.0.1.17; the numbers carry on all the same
            self.assertIn("go on from 18", appcast.refusal("0.1.0", build, last), build)
        for build in ("2", "1"):                 # and these it would not even take for newer
            self.assertIn("no installed copy would take it", appcast.refusal("0.1.0", build, last), build)
        self.assertIsNone(appcast.refusal("0.1.0", "18", None))      # nothing published yet

    def test_the_build_must_go_up(self):
        last = ("18", "0.1.0")
        self.assertIsNone(appcast.refusal("0.1.1", "19", last))
        self.assertIsNone(appcast.refusal("0.2.0", "25", last))
        for build in ("18", "17", "1"):
            self.assertIn("Raise APP_BUILD", appcast.refusal("0.1.1", build, last), build)

    def test_a_version_is_released_once(self):
        last = ("18", "0.1.0")
        self.assertIn("Raise APP_VERSION", appcast.refusal("0.1.0", "19", last))     # the same version again
        self.assertIn("Raise APP_VERSION", appcast.refusal("0.0.9", "19", last))     # one that may have been released before
        self.assertIsNone(appcast.refusal("0.1.0", "19", last, tag_has_build=True))  # the tag tells them apart
        self.assertIsNone(appcast.refusal("0.10.0", "19", ("18", "0.9.0")))          # numbers, not text

    def test_what_is_not_a_version_or_a_build_is_refused(self):
        for version, build in (("0.1", "18"), ("0.1.0", "0.1.0.18"), ("0.1.0", "2.0.1.18"), ("latest", "18"), ("0.1.0", "")):
            self.assertIsNotNone(appcast.refusal(version, build, None), (version, build))


if __name__ == "__main__":
    unittest.main()
