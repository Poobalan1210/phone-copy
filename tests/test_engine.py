"""Run with: python3 -m unittest discover tests"""

import filecmp
import os
import shutil
import sys
import tempfile
import time
import unittest
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [HERE, os.path.dirname(HERE)]

import engine
from fake_phone import FakePhone


class CopyTests(unittest.TestCase):
    v2 = True

    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.tmp)
        self.dest = os.path.join(self.tmp, "mac")
        self.sdcard = os.path.join(self.tmp, "phone", "sdcard")
        os.makedirs(os.path.join(self.tmp, "phone", "storage"))
        os.makedirs(self.sdcard)
        self.phone = FakePhone(os.path.join(self.tmp, "phone"), v2=self.v2).start()
        self.addCleanup(self.phone.server_close)
        self.addCleanup(self.phone.shutdown)
        env = mock.patch.dict(os.environ, ANDROID_ADB_SERVER_PORT=str(self.phone.server_address[1]))
        env.start()
        self.addCleanup(env.stop)

    def put(self, name, data=b"x", mtime=1_700_000_000):
        path = os.path.join(self.sdcard, name)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "wb") as f:
            f.write(data)
        os.utime(path, (mtime, mtime))
        return path

    def job(self, *names, **kw):
        conn = engine.Sync("FAKE1")
        entries = [e for e in conn.list("/sdcard", self.v2) if not names or e.name in names]
        conn.close()
        return engine.CopyJob("FAKE1", "/sdcard", entries, self.dest, **kw)

    def copy(self, *names, **kw):
        job = self.job(*names, **kw)
        job.start()
        job.join(60)
        self.assertFalse(job.is_alive())
        self.assertEqual(self.leftovers(), [])
        return job

    def leftovers(self):
        return [f for _, _, files in os.walk(self.dest) for f in files if f.endswith(".part")]

    def test_copies_tree_exactly(self):
        for i in range(300):
            self.put(f"DCIM/{i % 7}/img {i}.jpg", os.urandom(i * 700))
        self.put("empty.txt", b"")
        self.put("DCIM/தமிழ் 😀 'quote' \"x\".jpg", os.urandom(200_000))
        job = self.copy()
        self.assertEqual((job.phase, job.files_done, job.failures), ("done", 302, []))
        self.assertEqual(job.bytes_done, job.bytes_total)
        for folder, _, files in os.walk(self.sdcard):
            for f in files:
                src = os.path.join(folder, f)
                dst = os.path.join(self.dest, os.path.relpath(src, self.sdcard))
                self.assertTrue(filecmp.cmp(src, dst, shallow=False), f)
                self.assertEqual(int(os.stat(dst).st_mtime), 1_700_000_000)

    def test_second_copy_skips_everything(self):
        self.put("a/1.jpg"), self.put("a/2.jpg")
        self.copy()
        job = self.copy()
        self.assertEqual((job.phase, job.files_done, job.skipped), ("done", 0, 2))

    def test_never_overwrites_a_different_file(self):
        self.put("a.txt", b"phone")
        os.makedirs(self.dest)
        with open(os.path.join(self.dest, "a.txt"), "w") as f:
            f.write("mine")
        self.copy()
        self.assertEqual(self.copy().skipped, 1)
        for name, content in (("a.txt", "mine"), ("a (1).txt", "phone")):
            with open(os.path.join(self.dest, name)) as f:
                self.assertEqual(f.read(), content)

    def test_hidden_files(self):
        self.put("DCIM/.thumbnails/1.jpg"), self.put("DCIM/1.jpg")
        self.assertEqual(self.copy().files_done, 1)
        self.assertEqual(self.copy(include_hidden=True).files_done, 1)

    def test_one_unreadable_file_does_not_stop_the_rest(self):
        for i in range(20):
            self.put(f"{i}.jpg", b"y" * 1000)
        os.chmod(self.put("locked.jpg"), 0)
        job = self.copy()
        self.assertEqual((job.phase, job.files_done), ("done", 20))
        self.assertEqual(job.failures, [("/sdcard/locked.jpg", "Permission denied")])

    def test_unplug_then_resume(self):
        for i in range(40):
            self.put(f"{i}.bin", os.urandom(300_000))
        self.phone.unplug_after = 5_000_000
        job = self.copy()
        self.assertEqual(job.phase, "failed")
        self.assertIn("disconnected", job.message)
        self.assertTrue(0 < job.files_done < 40)
        self.phone.connected, self.phone.unplug_after = True, None
        again = self.copy()
        self.assertEqual((again.phase, again.skipped), ("done", job.files_done))
        self.assertEqual(again.files_done + again.skipped, 40)

    def test_cancel_is_quick_and_clean(self):
        for i in range(10):
            self.put(f"{i}.bin", bytes(20_000_000))
        self.phone.delay = 0.01
        job = self.job()
        job.start()
        time.sleep(0.5)
        self.assertEqual(job.phase, "copying")
        t = time.monotonic()
        job.cancel()
        job.join(5)
        self.assertLess(time.monotonic() - t, 1)
        self.assertEqual((job.phase, self.leftovers()), ("cancelled", []))

    def test_refuses_when_disk_is_too_small(self):
        self.put("a.bin", bytes(1000))
        with mock.patch("engine.shutil.disk_usage", return_value=mock.Mock(free=100)):
            job = self.copy()
        self.assertEqual(job.phase, "failed")
        self.assertIn("Not enough space", job.message)


class OldPhoneCopyTests(CopyTests):
    v2 = False


if __name__ == "__main__":
    unittest.main()
