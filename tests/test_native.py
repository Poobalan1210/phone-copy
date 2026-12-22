"""Tests the native app's copy engine. Set PHONECOPY_CLI to the program built from native/cli."""

import filecmp
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

from fake_phone import FakePhone

CLI = os.environ.get("PHONECOPY_CLI", "")
TIME = 1_700_000_000


@unittest.skipUnless(CLI, "PHONECOPY_CLI is not set")
class Base(unittest.TestCase):
    v2 = True

    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.tmp)
        self.sdcard = os.path.join(self.tmp, "phone", "sdcard")
        self.mac = os.path.join(self.tmp, "mac")
        os.makedirs(self.sdcard)
        os.makedirs(self.mac)
        self.phone = FakePhone(os.path.join(self.tmp, "phone"), v2=self.v2).start()
        self.addCleanup(self.phone.server_close)
        self.addCleanup(self.phone.shutdown)
        self.source, self.target = self.folders()

    def put(self, name, data=b"x", folder=None):
        path = os.path.join(folder or self.source, name)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "wb") as f:
            f.write(data)
        os.utime(path, (TIME, TIME))
        return path

    def run_cli(self, *args, **env):
        env = {**os.environ, "ANDROID_ADB_SERVER_PORT": str(self.phone.server_address[1]), "RESERVE": "0", **env}
        out = subprocess.run([CLI, *args], env=env, capture_output=True, text=True, timeout=60)
        self.assertEqual(out.returncode, 0, out.stderr)
        return json.loads(out.stdout)

    def read(self, name):
        with open(os.path.join(self.target, name), "rb") as f:
            return f.read()

    def target_files(self):
        return [f for _, _, files in os.walk(self.target) for f in files]


class Scenarios:
    """The same expectations hold in both directions."""

    def test_copies_tree_exactly(self):
        for i in range(300):
            self.put(f"DCIM/{i % 7}/img {i}.jpg", os.urandom(i * 700))
        self.put("empty.txt", b"")
        self.put("DCIM/தமிழ் 😀 'quote', x.jpg", os.urandom(200_000))
        self.put("no_extension", b"abc")
        r = self.copy()
        self.assertEqual((r["phase"], r["done"], r["failures"]), ("done", 303, []))
        self.assertEqual(r["bytes_done"], r["bytes_total"])
        for folder, _, files in os.walk(self.source):
            for f in files:
                src = os.path.join(folder, f)
                dst = os.path.join(self.target, os.path.relpath(src, self.source))
                self.assertTrue(filecmp.cmp(src, dst, shallow=False), f)
                self.assertEqual(int(os.stat(dst).st_mtime), TIME)

    def test_second_copy_skips_everything(self):
        self.put("a/1.jpg"), self.put("a/2.jpg")
        self.copy()
        r = self.copy()
        self.assertEqual((r["phase"], r["done"], r["skipped"]), ("done", 0, 2))

    def test_never_overwrites_a_different_file(self):
        self.put("a.txt", b"new one")
        self.put("a.txt", b"mine", self.target)
        self.copy()
        self.assertEqual(self.copy()["skipped"], 1)
        self.assertEqual((self.read("a.txt"), self.read("a (1).txt")), (b"mine", b"new one"))

    def test_hidden_files(self):
        self.put("DCIM/.thumbnails/1.jpg"), self.put("DCIM/1.jpg")
        self.assertEqual(self.copy()["done"], 1)
        self.assertEqual(self.copy(HIDDEN="1")["done"], 1)

    def test_one_unreadable_file_does_not_stop_the_rest(self):
        for i in range(20):
            self.put(f"{i}.jpg", b"y" * 1000)
        os.chmod(self.put("locked.jpg"), 0)
        r = self.copy()
        self.assertEqual((r["phase"], r["done"]), ("done", 20))
        self.assertEqual(r["failures"], [["locked.jpg", "Permission denied"]])
        self.assertEqual(len(self.target_files()), 20)

    def test_unplug_then_resume(self):
        for i in range(40):
            self.put(f"{i}.bin", os.urandom(300_000))
        self.phone.unplug_after = 5_000_000
        r = self.copy()
        self.assertEqual(r["phase"], "failed")
        self.assertIn("disconnected", r["message"])
        self.assertTrue(0 < r["done"] < 40)
        self.assertEqual(len(self.target_files()), r["done"])
        self.phone.connected, self.phone.unplug_after = True, None
        again = self.copy()
        self.assertEqual((again["phase"], again["done"] + again["skipped"]), ("done", 40))
        self.assertEqual(again["skipped"], r["done"])

    def test_cancel_is_quick_and_clean(self):
        for i in range(10):
            self.put(f"{i}.bin", bytes(20_000_000))
        self.phone.delay = 0.01
        r = self.copy(CANCEL_AFTER="0.5")
        self.assertEqual((r["phase"], r["done"]), ("cancelled", 0))
        self.assertLess(r["cancel_seconds"], 1)
        for _ in range(100):  # the phone notices a moment later
            if not self.target_files():
                break
            __import__("time").sleep(0.02)
        self.assertEqual(self.target_files(), [])


class Pull(Scenarios, Base):
    def folders(self):
        return self.sdcard, self.mac

    def copy(self, **env):
        return self.run_cli("pull", "/sdcard", self.mac, **env)

    def test_refuses_when_disk_is_too_small(self):
        self.put("a.bin", bytes(1000))
        r = self.copy(RESERVE="99000000000000000")
        self.assertEqual(r["phase"], "failed")
        self.assertIn("Not enough space", r["message"])


class Push(Scenarios, Base):
    def folders(self):
        return self.mac, self.sdcard

    def copy(self, **env):
        return self.run_cli("push", "/sdcard", *[os.path.join(self.mac, n) for n in sorted(os.listdir(self.mac))], **env)

    def test_replaces_characters_android_rejects(self):
        self.put("what? 10:30.txt", b"ok")
        self.assertEqual(self.copy()["done"], 1)
        self.assertEqual(self.read("what_ 10_30.txt"), b"ok")
        self.assertEqual(self.copy()["skipped"], 1)


class PullOldPhone(Pull):
    v2 = False


class PushOldPhone(Push):
    v2 = False


if __name__ == "__main__":
    unittest.main()
