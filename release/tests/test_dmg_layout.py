"""Tests for the disk image's window layout (release/dmg/dmg_layout.py, layout.json).

Run from release/ with a Python that has release/dmg/requirements.txt installed:
    ../.venv-release/bin/python -m unittest discover -s tests -t .
Without ds_store / mac_alias the tests that write a .DS_Store are skipped; the pure ones run.
"""
import copy
import importlib.util
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
DMG_DIR = os.path.join(HERE, "..", "dmg")
spec = importlib.util.spec_from_file_location("dmg_layout", os.path.join(DMG_DIR, "dmg_layout.py"))
dmg_layout = importlib.util.module_from_spec(spec)
spec.loader.exec_module(dmg_layout)

try:
    import ds_store  # noqa: F401
    import mac_alias  # noqa: F401
    HAVE_TOOLS = sys.platform == "darwin"
except ImportError:
    HAVE_TOOLS = False

LAYOUT_FILE = os.path.join(DMG_DIR, "layout.json")
LAYOUT = dmg_layout.load_layout(LAYOUT_FILE, "2.0.0")


class LayoutNumbers(unittest.TestCase):
    """layout.json describes a sensible window."""

    def test_names_and_volume(self):
        self.assertEqual(LAYOUT["volumeName"], "DuckDB 2.0.0")
        self.assertEqual(LAYOUT["app"]["name"], "DuckDB.app")
        self.assertEqual(LAYOUT["applications"]["name"], "Applications")
        self.assertEqual(LAYOUT["background"], ".background/background.tiff")

    def test_app_left_applications_right_same_height(self):
        self.assertLess(LAYOUT["app"]["x"], LAYOUT["applications"]["x"])
        self.assertEqual(LAYOUT["app"]["y"], LAYOUT["applications"]["y"])
        self.assertEqual(LAYOUT["app"]["x"] + LAYOUT["applications"]["x"], LAYOUT["window"]["width"])   # symmetric

    def test_icons_and_labels_fit_in_the_window(self):
        half = LAYOUT["iconSize"] / 2
        for item in (LAYOUT["app"], LAYOUT["applications"]):
            self.assertGreaterEqual(item["x"] - half, 20)
            self.assertLessEqual(item["x"] + half, LAYOUT["window"]["width"] - 20)
            self.assertGreaterEqual(item["y"] - half, 20)
            self.assertLessEqual(item["y"] + half + 30, LAYOUT["caption"]["y"])        # label, then the caption
        self.assertLessEqual(LAYOUT["caption"]["y"] + 30, LAYOUT["window"]["height"])

    def test_arrow_sits_between_the_icons(self):
        half = LAYOUT["iconSize"] / 2
        self.assertGreater(LAYOUT["arrow"]["fromX"], LAYOUT["app"]["x"] + half)
        self.assertLess(LAYOUT["arrow"]["toX"], LAYOUT["applications"]["x"] - half)
        self.assertEqual(LAYOUT["arrow"]["y"], LAYOUT["app"]["y"])

    def test_caption(self):
        self.assertEqual(LAYOUT["caption"]["text"], "Drag DuckDB to Applications")


class VolumeName(unittest.TestCase):
    """The volume carries the version, so that two versions mount side by side."""

    def test_name_carries_the_version(self):
        self.assertEqual(dmg_layout.load_layout(LAYOUT_FILE, "2.0.0")["volumeName"], "DuckDB 2.0.0")
        self.assertEqual(dmg_layout.load_layout(LAYOUT_FILE, "0.0.0")["volumeName"], "DuckDB 0.0.0")   # dry runs
        self.assertEqual(dmg_layout.load_layout(LAYOUT_FILE, "1.10.0")["volumeName"], "DuckDB 1.10.0")

    def test_two_versions_get_different_names(self):
        self.assertNotEqual(dmg_layout.load_layout(LAYOUT_FILE, "2.0.1")["volumeName"],
                            dmg_layout.load_layout(LAYOUT_FILE, "2.0.0")["volumeName"])

    def test_the_version_must_be_a_version(self):
        for bad in ("", "latest", "1.0", "v1.0.0", "1.0.0 ", "1.0.0/x", None):
            with self.assertRaises(dmg_layout.LayoutError, msg=repr(bad)):
                dmg_layout.load_layout(LAYOUT_FILE, bad)
        with self.assertRaises(dmg_layout.LayoutError):
            dmg_layout.volume_name("DuckDB", "1.0.0")      # a template without the version

    def test_command_line(self):
        res = subprocess.run([sys.executable, os.path.join(DMG_DIR, "dmg_layout.py"), "volume-name", LAYOUT_FILE, "2.0.0"],
                             capture_output=True, text=True)
        self.assertEqual((res.returncode, res.stdout), (0, "DuckDB 2.0.0\n"))


class Records(unittest.TestCase):
    """What is written into .DS_Store, without touching a disk."""

    def test_deterministic(self):
        a = dmg_layout.records(LAYOUT, b"alias-bytes")
        b = dmg_layout.records(copy.deepcopy(LAYOUT), b"alias-bytes")
        self.assertEqual(a, b)

    def test_positions_and_sizes(self):
        r = dmg_layout.records(LAYOUT, b"alias")
        self.assertEqual(r["DuckDB.app"]["Iloc"], (165, 180))
        self.assertEqual(r["Applications"]["Iloc"], (495, 180))
        self.assertEqual(sorted(r), [".", "Applications", "DuckDB.app"])
        view = r["."]["icvp"]
        self.assertEqual(view["iconSize"], 128.0)
        self.assertEqual(view["textSize"], 13.0)
        self.assertEqual(view["arrangeBy"], "none")
        self.assertTrue(view["labelOnBottom"])

    def test_background_is_a_picture_and_referenced(self):
        view = dmg_layout.records(LAYOUT, b"the-alias")["."]["icvp"]
        self.assertEqual(view["backgroundType"], 2)
        self.assertEqual(view["backgroundImageAlias"], b"the-alias")

    def test_no_bookmark_record(self):
        """Finder of macOS 26.2+ shows no background when .DS_Store has a pBBk record next to the
        alias. A disk image that has one opens with a white window."""
        root = dmg_layout.records(LAYOUT, b"a")["."]
        self.assertNotIn("pBBk", root)
        self.assertEqual(sorted(root), ["bwsp", "icvl", "icvp", "vSrn"])

    def test_window_has_no_toolbar_sidebar_status_or_path_bar(self):
        window = dmg_layout.records(LAYOUT, b"a")["."]["bwsp"]
        for key in ("ShowToolbar", "ShowSidebar", "ContainerShowSidebar", "ShowStatusBar", "ShowPathbar", "ShowTabView"):
            self.assertIs(window[key], False, key)
        # the content is 660 x 400; Finder's bounds include the title bar
        self.assertEqual(window["WindowBounds"], "{{200, 120}, {660, 428}}")
        self.assertEqual(dmg_layout.records(LAYOUT, b"a")["."]["icvl"], ("type", b"icnv"))


def make_volume(root, link_target="/Applications", background=True, app=True):
    if app:
        os.makedirs(os.path.join(root, "DuckDB.app", "Contents"))
    os.symlink(link_target, os.path.join(root, "Applications"))
    if background:
        os.makedirs(os.path.join(root, ".background"))
        with open(os.path.join(root, ".background", "background.tiff"), "wb") as handle:
            handle.write(b"II*\x00")


def mount_hfs_volume(tmp):
    """A small HFS+ volume named like the real one, or None. The alias record that Finder wants
    holds 32 bit file ids, which APFS (the temp folder) does not have: one more reason the
    disk image is HFS+, and why these tests need a volume of their own."""
    image = os.path.join(tmp, "scratch.dmg")
    mount = os.path.join(tmp, "mount point")      # a space, as in the volume's name
    os.mkdir(mount)
    try:
        subprocess.run(["hdiutil", "create", "-quiet", "-size", "4m", "-fs", "HFS+", "-volname", "DuckDB 2.0.0", image],
                       check=True, capture_output=True, timeout=120)
        subprocess.run(["hdiutil", "attach", image, "-nobrowse", "-noverify", "-noautoopen", "-mountpoint", mount],
                       check=True, capture_output=True, timeout=120)
    except (OSError, subprocess.SubprocessError):
        return None
    return mount


@unittest.skipUnless(HAVE_TOOLS, "needs macOS and release/dmg/requirements.txt")
class WriteAndReadBack(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        cls.mount = mount_hfs_volume(os.path.realpath(cls.tmp.name))
        if cls.mount is None:
            cls.tmp.cleanup()
            raise unittest.SkipTest("could not create and mount a scratch HFS+ image with hdiutil")
        cls.counter = 0

    @classmethod
    def tearDownClass(cls):
        subprocess.run(["hdiutil", "detach", cls.mount, "-force"], capture_output=True, timeout=120)
        cls.tmp.cleanup()

    def empty_root(self):
        """The volume's root, emptied: the layout and the background reference are about the
        root of a volume, so every test uses the real root."""
        type(self).counter += 1
        for name in os.listdir(self.mount):
            path = os.path.join(self.mount, name)
            if name in (".fseventsd", ".Trashes", ".HFS+ Private Directory Data\r", ".journal", ".journal_info_block"):
                continue
            if os.path.isdir(path) and not os.path.islink(path):
                shutil.rmtree(path)
            else:
                os.remove(path)
        return self.mount

    def volume(self, **kwargs):
        root = self.empty_root()
        make_volume(root, **kwargs)
        return root

    def layout_for(self, root):
        layout = copy.deepcopy(LAYOUT)
        dmg_layout.write(layout, root)
        return layout

    def test_round_trip(self):
        root = self.volume()
        layout = self.layout_for(root)
        stored = dmg_layout.read(root)
        self.assertEqual(stored["icons"], {"DuckDB.app": (165, 180), "Applications": (495, 180)})
        self.assertEqual(stored["window"]["WindowBounds"], "{{200, 120}, {660, 428}}")
        self.assertIs(stored["window"]["ShowToolbar"], False)
        self.assertIs(stored["window"]["ShowSidebar"], False)
        self.assertEqual(stored["viewStyle"], "icnv")
        self.assertEqual(stored["view"]["iconSize"], 128.0)
        self.assertEqual(stored["background"]["file"], "background.tiff")
        self.assertEqual(stored["background"]["volume"], "DuckDB 2.0.0")
        self.assertNotIn("hasBookmark", stored)
        # the reference names the picture by its real file ids, not by anything of this machine
        picture = os.path.join(root, ".background", "background.tiff")
        self.assertEqual(stored["background"]["fileId"], os.stat(picture).st_ino)
        self.assertEqual(stored["background"]["folderId"], os.stat(os.path.dirname(picture)).st_ino)
        self.assertEqual(dmg_layout.problems(layout, root), [])

    def test_a_bookmark_record_is_a_problem(self):
        """What goes wrong on those systems: the same layout plus pBBk. The check must refuse it."""
        from ds_store import DSStore
        from mac_alias import Bookmark
        root = self.volume()
        layout = self.layout_for(root)
        self.assertEqual(dmg_layout.problems(layout, root), [])
        with DSStore.open(os.path.join(root, ".DS_Store"), "r+") as store:
            store["."]["pBBk"] = Bookmark.for_file(os.path.join(root, ".background", "background.tiff"))
        self.assertTrue(any("bookmark record" in p for p in dmg_layout.problems(layout, root)))

    def test_a_reference_made_through_a_symlinked_path_is_a_problem(self):
        """The alias must be made from the real mounted path."""
        root = self.volume()
        link = os.path.join(self.tmp.name, "link-%d" % self.counter)
        os.symlink(root, link)
        layout = copy.deepcopy(LAYOUT)
        dmg_layout.write(layout, link)
        stored = dmg_layout.read(root)
        if stored["background"]["path"] != "/.background/background.tiff":
            self.assertTrue(any("background reference" in p for p in dmg_layout.problems(layout, root)))

    def test_writing_twice_gives_the_same_layout(self):
        root = self.volume()
        self.layout_for(root)
        first = dmg_layout.read(root)
        dmg_layout.write(LAYOUT, root)
        self.assertEqual(dmg_layout.read(root), first)

    def test_applications_must_link_to_slash_applications(self):
        root = self.volume(link_target="/tmp")
        layout = self.layout_for(root)
        self.assertTrue(any("symbolic link to /Applications" in p for p in dmg_layout.problems(layout, root)))

    def test_problems_are_found(self):
        root = self.volume()
        layout = self.layout_for(root)
        with open(os.path.join(root, "README.txt"), "w") as handle:
            handle.write("stray")
        self.assertTrue(any("visible items" in p for p in dmg_layout.problems(layout, root)))
        os.remove(os.path.join(root, "README.txt"))
        moved = copy.deepcopy(layout)
        moved["app"]["x"] = 100
        self.assertTrue(any("icon positions" in p for p in dmg_layout.problems(moved, root)))
        other = copy.deepcopy(layout)
        other["volumeName"] = "Other"
        self.assertTrue(any("volume" in p for p in dmg_layout.problems(other, root)))
        os.remove(os.path.join(root, ".background", "background.tiff"))
        self.assertTrue(any("missing" in p for p in dmg_layout.problems(layout, root)))

    def test_write_refuses_an_incomplete_volume(self):
        for kwargs in ({"background": False}, {"app": False}):
            root = self.volume(**kwargs)
            with self.assertRaises(dmg_layout.LayoutError):
                dmg_layout.write(LAYOUT, root)

    def test_no_layout_at_all(self):
        self.assertEqual(len(dmg_layout.problems(LAYOUT, self.empty_root())), 1)


if __name__ == "__main__":
    unittest.main()
