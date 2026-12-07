#!/usr/bin/env python3
"""Writes the static Sparkle appcast from release manifests.

    make-appcast.py --download-url-template <template> [--tag-template <template>]
                    --out appcast-macos.xml [--expect-newest N] [--allow-local] manifest.json...

Every manifest is one release (release/make-manifest.sh wrote it). Where the feed itself is
served plays no part here: the address of each archive comes from the download template alone,

    https://github.com/OWNER/REPO/releases/download/{tag}/{file}      (a release per version)
    https://install.duckdb.org/app/macos/{file}                       (one flat folder)

with {file} the archive's name, {version} the app's version (0.1.0), {build} the app's build
number (18), and {tag} the tag template with the same two filled in (default v{version}).
--expect-newest is the build (CFBundleVersion) the newest release in the feed must have.
The addresses are plain public https URLs: no query, no token, no expiry. --allow-local also
accepts http://127.0.0.1:<port>/..., for release/test-update-local.sh only.

Nothing here is trusted by the app for integrity: Sparkle checks each archive's EdDSA signature
against the public key in the installed app.

Standard library only (system Python 3.9).
"""
import argparse
import json
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import appcast  # noqa: E402

DEFAULT_TAG_TEMPLATE = "v{version}"
_TEMPLATE_RE = re.compile(r"^https://[a-z0-9]([a-z0-9.-]{0,251}[a-z0-9])?(/[A-Za-z0-9._~{}-]+)*/\{file\}$")
_LOCAL_TEMPLATE_RE = re.compile(r"^http://127\.0\.0\.1:[0-9]{2,5}(/[A-Za-z0-9._~{}-]+)*/\{file\}$")
_TAG_TEMPLATE_RE = re.compile(r"^[A-Za-z0-9._{}-]{1,80}$")
_PLACEHOLDER_RE = re.compile(r"\{([^{}]*)\}")


class AppcastError(Exception):
    pass


def fill(template, values):
    """The template with its {placeholders} filled in; an unknown placeholder is an error."""
    def one(match):
        name = match.group(1)
        if name not in values:
            raise AppcastError("unknown placeholder {%s} in %r" % (name, template))
        return values[name]
    out = _PLACEHOLDER_RE.sub(one, template)
    if "{" in out or "}" in out:
        raise AppcastError("stray brace in %r" % template)
    return out


def check_templates(download_template, tag_template, allow_local=False):
    if not isinstance(download_template, str) or not (
            _TEMPLATE_RE.match(download_template) or (allow_local and _LOCAL_TEMPLATE_RE.match(download_template))):
        raise AppcastError("the download URL template must be https://<host>/<path>/{file}, without a query")
    if not isinstance(tag_template, str) or not _TAG_TEMPLATE_RE.match(tag_template):
        raise AppcastError("the tag template may hold letters, digits, '.', '_', '-' and placeholders")
    # Both must be fillable (no unknown placeholder), whatever the release.
    probe = {"version": "0.0.0", "build": "0"}
    fill(download_template, dict(probe, tag=fill(tag_template, probe), file="x.zip"))


def enclosure_url(item, download_template, tag_template=DEFAULT_TAG_TEMPLATE):
    values = {"version": item["version"], "build": item["buildNumber"]}
    values["tag"] = fill(tag_template, values)
    values["file"] = item["file"]
    return fill(download_template, values)


def load_items(manifests):
    """Validated releases from parsed manifests, newest first. Raises on anything invalid:
    a public feed is written from a complete, clean set or not at all."""
    items = {}
    for source, manifest in manifests:
        item = appcast.validate_manifest(manifest)
        if item is None:
            raise AppcastError("%s: not a valid release manifest" % source)
        if item["build"] in items:
            raise AppcastError("%s: build %s appears twice" % (source, item["build"]))
        items[item["build"]] = item
    if not items:
        raise AppcastError("no manifests: refusing to write an empty feed")
    return [items[b] for b in sorted(items, key=appcast.build_key, reverse=True)]


def build(manifests, download_template, tag_template=DEFAULT_TAG_TEMPLATE, expect_newest=None, allow_local=False):
    """The appcast XML (bytes) for these (source, manifest) pairs."""
    check_templates(download_template, tag_template, allow_local)
    items = load_items(manifests)
    if expect_newest is not None and items[0]["build"] != expect_newest:
        raise AppcastError("newest release in the feed would be %s, expected %s"
                           % (items[0]["build"], expect_newest))
    return appcast.build_appcast(items, lambda item: enclosure_url(item, download_template, tag_template))


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--download-url-template", required=True)
    parser.add_argument("--tag-template", default=DEFAULT_TAG_TEMPLATE)
    parser.add_argument("--out", required=True)
    parser.add_argument("--expect-newest")
    parser.add_argument("--allow-local", action="store_true")
    parser.add_argument("manifests", nargs="+")
    args = parser.parse_args(argv)
    try:
        manifests = []
        for path in args.manifests:
            try:
                with open(path, encoding="utf-8") as handle:
                    manifests.append((path, json.load(handle)))
            except (OSError, ValueError) as exc:
                raise AppcastError("%s: %s" % (path, exc))
        xml = build(manifests, args.download_url_template, args.tag_template, args.expect_newest, args.allow_local)
        newest = load_items(manifests)[0]
    except AppcastError as exc:
        print("error: %s" % exc, file=sys.stderr)
        return 1
    with open(args.out, "wb") as handle:
        handle.write(xml + b"\n")
    print("wrote %s (%d release(s), newest %s, %s)" % (
        args.out, len(manifests), newest["build"],
        enclosure_url(newest, args.download_url_template, args.tag_template)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
