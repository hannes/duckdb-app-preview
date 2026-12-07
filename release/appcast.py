"""The update feed of DuckDB.app: what a release manifest must look like, and the Sparkle appcast
written from manifests. Used by release/make-appcast.py.

Nothing here is trusted by the app for integrity: Sparkle verifies the EdDSA signature of
every archive against SUPublicEDKey baked into the installed app.

Versions. The app's version is its own (X.Y.Z, shown to people, APP_VERSION in release.env) and
plays no part in what is newer. Its build is one running number (N, APP_BUILD), which is what
Sparkle compares. Up to build 17 the version was the DuckDB version and the build was
<that version>.<counter> (2.0.1.17); such a manifest is still read, and orders before every
plain number, as it does in Sparkle (which compares number by number from the left: 18 > 2).

Standard library only (system Python 3.9).
"""
import re
import xml.etree.ElementTree as ET
from email.utils import formatdate

SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
MAX_NOTES = 20000

_NUM = r"(0|[1-9][0-9]{0,5})"
_VERSION_RE = re.compile(r"^%s\.%s\.%s$" % (_NUM, _NUM, _NUM))
_BUILD_RE = re.compile(r"^[1-9][0-9]{0,5}$")
_OLD_BUILD_RE = re.compile(r"^%s\.%s\.%s\.%s$" % (_NUM, _NUM, _NUM, _NUM))
# The old scheme was only ever used with DuckDB 2 (2.0.0.1 to 2.0.1.17): its first number is
# below every build number that is given out now (18 and up), which is what makes "number by
# number from the left" put it first.
_OLD_BUILD_MAJOR = 2
_FILE_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,100}\.zip$")
_SIG_RE = re.compile(r"^[A-Za-z0-9+/]{86}==$")  # base64 of a 64 byte Ed25519 signature
_MIN_OS_RE = re.compile(r"^[0-9]{1,3}(\.[0-9]{1,3}){0,2}$")

ET.register_namespace("sparkle", SPARKLE_NS)


# ---------------------------------------------------------------- manifests

def version_key(version):
    """(major, minor, patch) for a strict X.Y.Z version, else None."""
    if not isinstance(version, str):
        return None
    m = _VERSION_RE.match(version)
    return tuple(int(p) for p in m.groups()) if m else None


def build_key(build):
    """What a build orders by, as Sparkle's standard comparator orders it: (N,) for a build
    number, (major, minor, patch, counter) for a build of the old scheme, else None."""
    if not isinstance(build, str):
        return None
    if _BUILD_RE.match(build):
        return (int(build),)
    m = _OLD_BUILD_RE.match(build)
    if m and int(m.group(1)) == _OLD_BUILD_MAJOR:
        return tuple(int(p) for p in m.groups())
    return None


def is_old_build(build):
    """Whether this is a build of the old scheme (2.0.1.17)."""
    key = build_key(build)
    return key is not None and len(key) == 4


def is_newer(build, than):
    """Whether Sparkle would take `build` for an update of `than`. None if either is not a build."""
    a, b = build_key(build), build_key(than)
    if a is None or b is None:
        return None
    return a > b


def validate_manifest(manifest):
    """Return a cleaned manifest or None. Nothing from the manifest can name a file outside
    the release's own folder or inject markup."""
    if not isinstance(manifest, dict):
        return None
    version = manifest.get("version")
    build = manifest.get("build")
    file_name = manifest.get("file")
    length = manifest.get("length")
    signature = manifest.get("edSignature")
    min_os = manifest.get("minimumSystemVersion")
    if version_key(version) is None or build_key(build) is None:
        return None
    if is_old_build(build) and build_key(build)[:3] != version_key(version):      # old scheme: 2.0.0.N belongs to 2.0.0
        return None
    if not isinstance(file_name, str) or not _FILE_RE.match(file_name) or ".." in file_name:
        return None
    if isinstance(length, bool) or not isinstance(length, int) or length <= 0:
        return None
    if not isinstance(signature, str) or not _SIG_RE.match(signature):
        return None
    if not isinstance(min_os, str) or not _MIN_OS_RE.match(min_os):
        return None
    notes = manifest.get("releaseNotes")
    published = manifest.get("publishedAt")
    return {
        "version": version,
        "build": build,
        "buildNumber": str(build_key(build)[-1]),
        "file": file_name,
        "length": length,
        "edSignature": signature,
        "minimumSystemVersion": min_os,
        "releaseNotes": _xml_safe(notes)[:MAX_NOTES] if isinstance(notes, str) else "",
        "publishedAt": published if isinstance(published, (int, float))
        and not isinstance(published, bool) else None,
    }


def _xml_safe(text):
    """Drop characters XML 1.0 cannot carry (ElementTree escapes the rest)."""
    return "".join(ch for ch in text if ch in "\t\n\r" or 0x20 <= ord(ch) <= 0xD7FF
                   or 0xE000 <= ord(ch) <= 0xFFFD or 0x10000 <= ord(ch) <= 0x10FFFF)


# ---------------------------------------------------------------- appcast

def build_appcast(items, url_for):
    """Sparkle appcast XML (bytes). items = validated manifests, newest first.
    url_for(item) returns the enclosure URL."""
    rss = ET.Element("rss", {"version": "2.0"})
    channel = ET.SubElement(rss, "channel")
    ET.SubElement(channel, "title").text = "DuckDB"
    for item in items:
        node = ET.SubElement(channel, "item")
        ET.SubElement(node, "title").text = "DuckDB " + item["version"]
        if item["publishedAt"] is not None:
            ET.SubElement(node, "pubDate").text = formatdate(item["publishedAt"] / 1000.0, usegmt=True)
        ET.SubElement(node, "{%s}version" % SPARKLE_NS).text = item["build"]
        ET.SubElement(node, "{%s}shortVersionString" % SPARKLE_NS).text = item["version"]
        ET.SubElement(node, "{%s}minimumSystemVersion" % SPARKLE_NS).text = item["minimumSystemVersion"]
        if item["releaseNotes"]:
            # Inline and plain text: no second request, no HTML.
            desc = ET.SubElement(node, "description", {"{%s}format" % SPARKLE_NS: "plain-text"})
            desc.text = item["releaseNotes"]
        ET.SubElement(node, "enclosure", {
            "url": url_for(item),
            "length": str(item["length"]),
            "type": "application/octet-stream",
            "{%s}edSignature" % SPARKLE_NS: item["edSignature"],
        })
    return b'<?xml version="1.0" encoding="utf-8"?>\n' + ET.tostring(rss, encoding="utf-8")


# ---------------------------------------------------------------- what is published

def newest_published(xml):
    """(build, version) of the newest release in a published feed (bytes), or None if the feed
    has no release. Raises ValueError for anything that is not a feed of this app."""
    try:
        root = ET.fromstring(xml)
    except ET.ParseError as exc:
        raise ValueError("not XML: %s" % exc)
    if root.tag != "rss":
        raise ValueError("not a feed")
    found = []
    for node in root.findall("channel/item"):
        build = node.findtext("{%s}version" % SPARKLE_NS)
        version = node.findtext("{%s}shortVersionString" % SPARKLE_NS)
        if build_key(build) is None or version_key(version) is None:
            raise ValueError("a release in the feed has the build %r and the version %r" % (build, version))
        found.append((build, version))
    return max(found, key=lambda pair: build_key(pair[0])) if found else None


def refusal(version, build, published, tag_has_build=False):
    """Why this version and build must not be released after `published` (newest_published's
    answer), or None if they may.

    The build must be an update for every installed copy: above the published one (after a
    build of the old scheme, 2.0.1.17: above its counter, so that the numbers carry on). And unless
    the release tag carries the build, the version names the release (tag, file names), so it
    must be new as well: above the published one, which makes every earlier one impossible too.
    That half is not asked of the first release after the old scheme, whose versions were
    DuckDB's (0.1.0 follows 2.0.1)."""
    if version_key(version) is None or build_key(build) is None or is_old_build(build):
        return "%r (build %r) is not a version X.Y.Z with a build number" % (version, build)
    if published is None:
        return None
    last_build, last_version = published
    if not is_newer(build, last_build):
        return ("build %s is not above the published build %s: no installed copy would take it for an update. "
                "Raise APP_BUILD in release/release.env" % (build, last_build))
    if int(build) <= build_key(last_build)[-1]:
        return ("build %s does not carry on from the published build %s: the build numbers go on from %d. "
                "Raise APP_BUILD in release/release.env" % (build, last_build, build_key(last_build)[-1] + 1))
    if not tag_has_build and not is_old_build(last_build) and version_key(version) <= version_key(last_version):
        return ("version %s is not above the published version %s: it would be released a second time, under the same "
                "tag and file names. Raise APP_VERSION in release/release.env" % (version, last_version))
    return None

