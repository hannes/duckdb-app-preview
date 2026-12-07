#!/usr/bin/env python3
"""Writes and reads back the Finder window layout of the DuckDB disk image.

    dmg_layout.py write  <layout.json> <volume root> <version>    writes <volume root>/.DS_Store
    dmg_layout.py verify <layout.json> <volume root> <version>    reads it back and checks the volume
    dmg_layout.py volume-name <layout.json> <version>             prints the volume name, "DuckDB X.Y.Z"

The layout (window size, icon size, where the app and the Applications link sit, which picture
is the background) is data in layout.json. Finder keeps exactly this in the hidden .DS_Store
file of the folder; writing that file directly gives the same result as arranging the window
by hand, with no Finder, no AppleScript and no logged-in session, so it works without
a GUI session.

The only part that needs the real volume is the reference to the background picture: Finder
stores it as an alias record, which names the file by volume and file id. So `write` runs on
the mounted, writable image after the picture has been copied in. The alias record holds 32 bit
file ids, so the volume must be HFS+ (APFS file ids do not fit).

There is deliberately NO bookmark record (`pBBk`) next to the alias. Finder of macOS 26.2 and
later shows no background at all when that record is present (a Finder regression, Apple
FB21405103; dmgbuild 1.6.7 dropped the record for the same reason). An earlier
pipeline wrote the record, and its disk image opened with a plain white window. Without it the background shows on 26 and on
the older systems.

Needs ds_store and mac_alias (release/dmg/requirements.txt).
"""
import json
import os
import re
import sys

APPLICATIONS_TARGET = "/Applications"


class LayoutError(Exception):
    pass


def volume_name(template, version):
    """"DuckDB X.Y.Z": the version is in the volume name, so that two versions can be mounted
    at once and told apart in Finder."""
    if not isinstance(version, str) or not re.match(r"^(0|[1-9][0-9]{0,5})\.(0|[1-9][0-9]{0,5})\.(0|[1-9][0-9]{0,5})$", version):
        raise LayoutError("version must be X.Y.Z, got %r" % (version,))
    if "{version}" not in template:
        raise LayoutError("volumeName in layout.json must contain {version}")
    return template.replace("{version}", version)


def load_layout(path, version):
    """The layout for one version: volumeName is filled in."""
    with open(path, encoding="utf-8") as handle:
        layout = json.load(handle)
    for key in ("volumeName", "window", "iconSize", "textSize", "app", "applications", "background"):
        if key not in layout:
            raise LayoutError("layout.json has no %r" % key)
    layout["volumeName"] = volume_name(layout["volumeName"], version)
    if os.environ.get("DMG_VOLUME_NAME"):       # test images get their own volume name
        layout["volumeName"] = os.environ["DMG_VOLUME_NAME"]
    return layout


def window_bounds(layout):
    """Finder's WindowBounds string: the whole window, title bar included."""
    w = layout["window"]
    return "{{%d, %d}, {%d, %d}}" % (w["x"], w["y"], w["width"], w["height"] + w.get("titleBarHeight", 0))


def icon_positions(layout):
    """{file name: (x, y)} of the icon centres."""
    return {item["name"]: (int(item["x"]), int(item["y"])) for item in (layout["app"], layout["applications"])}


def records(layout, background_alias):
    """What goes into .DS_Store, as {file name: {record code: value}}. Pure: the same layout and
    the same background reference always give the same records. No `pBBk` (see the top)."""
    icvp = {
        "viewOptionsVersion": 1,
        "backgroundType": 2,                      # 2 = picture
        "backgroundImageAlias": bytes(background_alias),
        "backgroundColorRed": 1.0, "backgroundColorGreen": 1.0, "backgroundColorBlue": 1.0,
        "gridOffsetX": 0.0, "gridOffsetY": 0.0, "gridSpacing": 100.0,
        "arrangeBy": "none",                      # icons stay where Iloc puts them
        "showIconPreview": False, "showItemInfo": False, "labelOnBottom": True,
        "textSize": float(layout["textSize"]), "iconSize": float(layout["iconSize"]),
        "scrollPositionX": 0.0, "scrollPositionY": 0.0,
    }
    bwsp = {
        "WindowBounds": window_bounds(layout),
        "ShowToolbar": False, "ShowSidebar": False, "ContainerShowSidebar": False, "SidebarWidth": 0,
        "ShowStatusBar": False, "ShowPathbar": False, "ShowTabView": False, "PreviewPaneVisibility": False,
    }
    root = {"vSrn": ("long", 1), "bwsp": bwsp, "icvp": icvp, "icvl": ("type", b"icnv")}   # icnv = icon view
    out = {".": root}
    for name, position in icon_positions(layout).items():
        out[name] = {"Iloc": position}
    return out


def write(layout, volume_root):
    from ds_store import DSStore
    from mac_alias import Alias
    background = os.path.join(volume_root, layout["background"])
    if not os.path.isfile(background):
        raise LayoutError("background picture %s is not on the volume" % background)
    for name in icon_positions(layout):
        if not os.path.lexists(os.path.join(volume_root, name)):
            raise LayoutError("%s is not on the volume" % name)
    entries = records(layout, Alias.for_file(background).to_bytes())
    path = os.path.join(volume_root, ".DS_Store")
    if os.path.exists(path):
        os.remove(path)
    with DSStore.open(path, "w+") as store:
        for name in sorted(entries):
            for code in sorted(entries[name]):
                store[name][code] = entries[name][code]
    return path


def read(volume_root):
    """The layout as stored on a volume, in plain values."""
    from ds_store import DSStore
    from mac_alias import Alias
    path = os.path.join(volume_root, ".DS_Store")
    if not os.path.isfile(path):
        raise LayoutError("%s has no .DS_Store" % volume_root)
    out = {"icons": {}}
    with DSStore.open(path, "r") as store:
        for entry in store:
            if entry.filename == ".":
                if entry.code == b"bwsp":
                    out["window"] = dict(entry.value)
                elif entry.code == b"icvp":
                    options = dict(entry.value)
                    alias = Alias.from_bytes(bytes(options.pop("backgroundImageAlias")))
                    out["background"] = {"volume": alias.volume.name, "file": alias.target.filename,
                                         "path": getattr(alias.target, "posix_path", None),
                                         "fileId": alias.target.cnid, "folderId": alias.target.folder_cnid}
                    out["view"] = options
                elif entry.code == b"icvl":
                    style = entry.value[1] if isinstance(entry.value, tuple) else entry.value
                    out["viewStyle"] = style.decode() if isinstance(style, bytes) else style
                elif entry.code == b"pBBk":
                    out["hasBookmark"] = True
            elif entry.code == b"Iloc":
                out["icons"][entry.filename] = (int(entry.value[0]), int(entry.value[1]))
    return out


def problems(layout, volume_root):
    """Everything wrong with a volume compared to the layout (empty list = as intended)."""
    found = []
    try:
        stored = read(volume_root)
    except LayoutError as exc:
        return [str(exc)]
    window = stored.get("window", {})
    if window.get("WindowBounds") != window_bounds(layout):
        found.append("window bounds are %r, expected %r" % (window.get("WindowBounds"), window_bounds(layout)))
    for key in ("ShowToolbar", "ShowSidebar", "ShowStatusBar", "ShowPathbar"):
        if window.get(key) is not False:
            found.append("%s is not off" % key)
    view = stored.get("view", {})
    if stored.get("viewStyle") != "icnv":
        found.append("the window is not in icon view")
    if view.get("iconSize") != float(layout["iconSize"]):
        found.append("icon size is %r, expected %r" % (view.get("iconSize"), layout["iconSize"]))
    if view.get("textSize") != float(layout["textSize"]):
        found.append("label size is %r, expected %r" % (view.get("textSize"), layout["textSize"]))
    if view.get("arrangeBy") != "none":
        found.append("icons are auto-arranged")
    if view.get("backgroundType") != 2:
        found.append("the background is not a picture")
    if stored.get("icons") != icon_positions(layout):
        found.append("icon positions are %r, expected %r" % (stored.get("icons"), icon_positions(layout)))
    background = stored.get("background") or {}
    if background.get("file") != os.path.basename(layout["background"]):
        found.append("the background reference names %r, expected %r"
                     % (background.get("file"), os.path.basename(layout["background"])))
    if background.get("volume") != layout["volumeName"]:
        found.append("the background reference names volume %r, expected %r"
                     % (background.get("volume"), layout["volumeName"]))
    if stored.get("hasBookmark"):
        found.append("there is a bookmark record (pBBk): Finder of macOS 26.2 and later then shows no background")
    picture = os.path.join(volume_root, layout["background"])
    if not os.path.isfile(picture):
        found.append("%s is missing" % layout["background"])
    else:
        # The alias must name the picture as it is on this volume: by its path from the volume's
        # root and by its file id. (Made on a volume mounted through a symlinked path, it once
        # named a path full of ".." and file ids of the build machine.)
        if background.get("path") != "/" + layout["background"]:
            found.append("the background reference has the path %r, expected %r"
                         % (background.get("path"), "/" + layout["background"]))
        if background.get("fileId") != os.stat(picture).st_ino or \
                background.get("folderId") != os.stat(os.path.dirname(picture)).st_ino:
            found.append("the background reference names file id %r in folder %r, the picture is %r in %r"
                         % (background.get("fileId"), background.get("folderId"),
                            os.stat(picture).st_ino, os.stat(os.path.dirname(picture)).st_ino))
    link = os.path.join(volume_root, layout["applications"]["name"])
    if not os.path.islink(link) or os.readlink(link) != APPLICATIONS_TARGET:
        found.append("%s is not a symbolic link to %s" % (layout["applications"]["name"], APPLICATIONS_TARGET))
    app = os.path.join(volume_root, layout["app"]["name"])
    if not os.path.isdir(app) or os.path.islink(app):
        found.append("%s is missing" % layout["app"]["name"])
    visible = sorted(name for name in os.listdir(volume_root) if not name.startswith("."))
    if visible != sorted(icon_positions(layout)):
        found.append("visible items are %r, expected only %r" % (visible, sorted(icon_positions(layout))))
    return found


def main(argv=None):
    argv = sys.argv[1:] if argv is None else argv
    try:
        if len(argv) == 3 and argv[0] == "volume-name":
            print(load_layout(argv[1], argv[2])["volumeName"])
            return 0
        if len(argv) != 4 or argv[0] not in ("write", "verify"):
            print(__doc__.split("\n\n")[1], file=sys.stderr)
            return 2
        layout = load_layout(argv[1], argv[3])
        if argv[0] == "write":
            print("wrote %s" % write(layout, argv[2]))
            return 0
        found = problems(layout, argv[2])
        stored = read(argv[2])
        print("window %s, view %s, icons %d pt, labels %d pt, toolbar %s, sidebar %s" % (
            stored["window"].get("WindowBounds"), stored.get("viewStyle"), stored["view"].get("iconSize"),
            stored["view"].get("textSize"), stored["window"].get("ShowToolbar"), stored["window"].get("ShowSidebar")))
        for name, position in sorted(stored["icons"].items()):
            print("  %-16s at %s" % (name, position))
        print("  background       %s on volume %s, bookmark record: %s" % (
            stored["background"].get("path"), stored["background"].get("volume"),
            "PRESENT" if stored.get("hasBookmark") else "none"))
        for problem in found:
            print("error: %s" % problem, file=sys.stderr)
        if not found:
            print("layout is as intended")
        return 1 if found else 0
    except LayoutError as exc:
        print("error: %s" % exc, file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
