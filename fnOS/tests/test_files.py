import os
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "PaneDeskLocal/app"))
from files import NameConflict, Folders, TRASH, STAGE, open_root


class FileTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.a, self.b = [Path(self.tmp.name) / name for name in ("资料", "归档")]
        self.a.mkdir()
        self.b.mkdir()
        self.fs = Folders([str(self.a), str(self.b)])
        for fd in self.fs.roots:
            self.addCleanup(os.close, fd)
        self.left = {"root": 0, "parts": []}
        self.right = {"root": 1, "parts": []}

    def change(self, op, name, **kwargs):
        self.fs.change(op, {"from": self.left, "name": name, "to": self.right, **kwargs})

    def test_copy_reports_bytes_for_each_file(self):
        folder = self.a / "素材"
        folder.mkdir()
        data = b"a" * (2 * 1024 * 1024 + 19)
        (folder / "video.bin").write_bytes(data)
        (folder / "empty").touch()
        updates = []
        self.fs.change("copy", {"from": self.left, "to": self.right, "name": folder.name},
                       report=lambda *values: updates.append(values))
        sizes = [done for name, done, total in updates if name == "video.bin" and total == len(data)]
        self.assertEqual(sizes, [0, 1024 * 1024, 2 * 1024 * 1024, len(data)])
        self.assertIn(("empty", 0, 0), updates)
        self.assertEqual((self.b / "素材/video.bin").read_bytes(), data)

    def test_collision_choices(self):
        for op in ("move", "copy"):
            name = op + ".txt"
            (self.a / name).write_text("new")
            (self.b / name).write_text("old")
            with self.assertRaises(NameConflict) as conflict:
                self.change(op, name)
            self.assertTrue(conflict.exception.replaceable)
            with self.assertRaises(ValueError):
                self.change(op, name, conflict="replace", revision="stale")
            self.change(op, name, conflict="replace", revision=conflict.exception.revision)
            self.assertEqual((self.b / name).read_text(), "new")
            (self.a / name).write_text("another")
            self.change(op, name, conflict="keep")
            self.assertEqual((self.b / (op + " 副本.txt")).read_text(), "another")
            self.assertEqual((self.a / name).exists(), op == "copy")

    def test_workflow(self):
        self.change("mkdir", "春季")
        (self.a / "春季/清单.txt").write_text("资料")
        self.change("rename", "春季", new="合集")
        self.change("copy", "合集")
        with self.assertRaises(FileExistsError):
            self.change("copy", "合集")
        self.assertEqual((self.b / "合集/清单.txt").read_text(), "资料")
        self.assertFalse(any(x.name.startswith(STAGE) for x in self.b.iterdir()))
        self.change("remove", "合集")
        self.assertTrue((self.a / TRASH / "合集/清单.txt").is_file())
        self.fs.change("move", {"from": {"root":0,"parts":[TRASH]}, "name":"合集", "to":self.left})
        self.assertTrue((self.a / "合集/清单.txt").is_file())
        self.change("rename", "合集", new="第二份")
        self.change("move", "第二份")
        self.assertTrue((self.b / "第二份/清单.txt").is_file())

    def test_grant_under_search_only_parent(self):
        parent = self.a.resolve()
        grant = parent / "授权目录"
        grant.mkdir()
        parent.chmod(0o100)
        self.addCleanup(parent.chmod, 0o700)
        fd = open_root(str(grant))
        self.addCleanup(os.close, fd)
        self.assertEqual(os.listdir(fd), [])

    def test_compression(self):
        self.change("mkdir", "素材")
        (self.a / "素材/空目录").mkdir()
        (self.a / "素材/.中文").write_bytes(b"contents")
        (self.a / "说明.txt").write_bytes(b"note")
        (self.a / "归档.zip").write_bytes(b"original")
        def compress(*names):
            return self.fs.change("compress", {"from": self.left, "names": list(names)})
        self.assertEqual(compress("说明.txt"), "说明.txt.zip")
        self.assertEqual(compress("素材"), "素材.zip")
        self.assertEqual(compress("素材", "说明.txt"), "归档 2.zip")
        with zipfile.ZipFile(self.a / "归档 2.zip") as archive:
            self.assertIsNone(archive.testzip())
            self.assertTrue(archive.getinfo("素材/空目录/").is_dir())
            self.assertEqual(archive.read("素材/.中文"), b"contents")
            self.assertEqual(archive.read("说明.txt"), b"note")
        self.assertEqual((self.a / "归档.zip").read_bytes(), b"original")
        (self.a / "素材/外链").symlink_to(self.b, target_is_directory=True)
        before = set(self.a.iterdir())
        with self.assertRaises(ValueError):
            compress("说明.txt", "素材")
        self.assertEqual(set(self.a.iterdir()), before)
        self.assertFalse(any(x.name.startswith(STAGE) for x in self.a.iterdir()))

    def test_paste_in_place(self):
        (self.a / "说明.txt").write_text("contents")
        for target in ["说明 副本.txt", "说明 副本 2.txt"]:
            self.change("copy", "说明.txt", to=self.left, duplicate=True)
            self.assertEqual((self.a / target).read_text(), "contents")

    def test_directory_limits(self):
        (self.a / "外部").symlink_to(self.b, target_is_directory=True)
        with self.assertRaises(OSError):
            self.fs.listing({"root": 0, "parts":["外部"]})
        self.change("mkdir", "项目")
        with self.assertRaises(ValueError):
            self.change("copy", "项目", to={"root":0,"parts":["项目"]})
        (self.a / "项目/link").symlink_to(self.b)
        with self.assertRaises(ValueError):
            self.change("copy", "项目")
        self.assertEqual(list(self.b.iterdir()), [])
        with self.assertRaises(ValueError):
            self.fs.listing({"root": 0, "parts":[".."]})
        self.assertEqual(Folders([]).roots, [])


if __name__ == "__main__":
    unittest.main()
