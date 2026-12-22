"""Copy engine: reads files from an Android phone through the local adb server.

It speaks adb's "sync" protocol over several connections at once. That keeps the
USB link busy even with thousands of small files, where one-at-a-time copying
spends most of its time waiting.
"""

import errno
import os
import queue
import shutil
import socket
import stat
import struct
import subprocess
import threading
import time
import unicodedata
import uuid
from collections import deque, namedtuple

WORKERS = 4
SOCKET_TIMEOUT = 30
SPACE_RESERVE = 200 * 1024 * 1024  # never fill the Mac's disk completely

Entry = namedtuple("Entry", "name mode size mtime")
Device = namedtuple("Device", "serial state model")


class AdbError(Exception):
    """The phone or the adb server can't be reached."""


class RemoteError(Exception):
    """The phone refused one file or folder; the others may still work."""


class Cancelled(Exception):
    pass


class Fatal(Exception):
    """The whole copy has to stop."""


def is_dir(entry):
    return stat.S_ISDIR(entry.mode)


def is_file(entry):
    return stat.S_ISREG(entry.mode)


# ---------------------------------------------------------------- adb server

def server_port():
    return int(os.environ.get("ANDROID_ADB_SERVER_PORT", "5037"))


def start_server():
    adb = shutil.which("adb")
    if not adb:
        raise AdbError("adb is not installed. Run: brew install android-platform-tools")
    subprocess.run([adb, "start-server"], capture_output=True, timeout=30)


class Connection:
    """One socket to the adb server."""

    def __init__(self):
        try:
            self.sock = socket.create_connection(("127.0.0.1", server_port()), timeout=SOCKET_TIMEOUT)
        except OSError as e:
            raise AdbError(f"Can't reach the adb server ({e})") from e
        self.reader = self.sock.makefile("rb", buffering=1024 * 1024)

    def close(self):
        # shutdown() first, so a thread blocked reading this socket wakes up.
        try:
            self.sock.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass
        self.sock.close()

    def send(self, data):
        try:
            self.sock.sendall(data)
        except (OSError, ValueError) as e:
            raise AdbError(f"Lost the connection to the phone ({e})") from e

    def read(self, n):
        try:
            data = self.reader.read(n)
        except (OSError, ValueError) as e:
            raise AdbError(f"Lost the connection to the phone ({e})") from e
        if len(data) != n:
            raise AdbError("Lost the connection to the phone")
        return data

    def request(self, service):
        payload = service.encode()
        self.send(b"%04x" % len(payload) + payload)
        status = self.read(4)
        if status != b"OKAY":
            raise AdbError(self.read_text() if status == b"FAIL" else "Unexpected reply from adb")

    def read_text(self):
        return self.read(int(self.read(4), 16)).decode("utf-8", "replace")


def query(service):
    conn = Connection()
    try:
        conn.request(service)
        return conn.read_text()
    finally:
        conn.close()


def list_devices():
    devices = []
    for line in query("host:devices-l").splitlines():
        parts = line.split()
        if len(parts) < 2:
            continue
        info = dict(p.split(":", 1) for p in parts[2:] if ":" in p)
        devices.append(Device(parts[0], parts[1], info.get("model", parts[0]).replace("_", " ")))
    return devices


# --------------------------------------------------------------- sync protocol

class Sync(Connection):
    """A file-transfer session with one phone."""

    def __init__(self, serial):
        super().__init__()
        try:
            self.request(f"host:transport:{serial}")
            self.request("sync:")
        except BaseException:
            self.close()
            raise

    def command(self, name, path):
        raw = path.encode("utf-8", "surrogateescape")
        self.send(name + struct.pack("<I", len(raw)) + raw)

    def exists(self, path):
        self.command(b"STAT", path)
        return struct.unpack("<4sIII", self.read(16))[1] != 0

    def list(self, path, v2):
        """Entries in a folder. v2 (Android 11+) reports sizes above 4 GB correctly."""
        path = path.rstrip("/") + "/"  # follow links such as /sdcard
        fmt = struct.Struct("<4sIQQIIIIQqqqI" if v2 else "<4sIIII")
        self.command(b"LIS2" if v2 else b"LIST", path)
        entries = []
        while True:
            fields = fmt.unpack(self.read(fmt.size))
            if fields[0] == b"DONE":
                return entries
            if fields[0] not in (b"DNT2", b"DENT"):
                raise AdbError("Unexpected reply while listing a folder")
            name = self.read(fields[-1]).decode("utf-8", "surrogateescape")
            if name in ("", ".", "..") or "/" in name:
                continue
            if v2:
                if fields[1] == 0:
                    entries.append(Entry(name, fields[4], fields[8], fields[10]))
            else:
                entries.append(Entry(name, fields[1], fields[2], fields[3]))

    def receive(self, path, out, on_bytes, cancel):
        """Stream one file into `out`; returns the number of bytes received."""
        self.command(b"RECV", path)
        total = 0
        while True:
            kind, length = struct.unpack("<4sI", self.read(8))
            if kind == b"DATA":
                if cancel.is_set():
                    raise Cancelled
                out.write(self.read(length))
                total += length
                on_bytes(length)
            elif kind == b"DONE":
                return total
            elif kind == b"FAIL":
                raise RemoteError(self.read(length).decode("utf-8", "replace"))
            else:
                raise AdbError("Unexpected reply while copying")


def supports_v2(serial):
    return "ls_v2" in query(f"host-serial:{serial}:features").strip().split(",")


# -------------------------------------------------------------------- copying

def local_name(name):
    """macOS only accepts valid UTF-8 names."""
    return name.encode("utf-8", "surrogateescape").decode("utf-8", "replace")


FileTask = namedtuple("FileTask", "remote local size mtime")


class CopyJob(threading.Thread):
    """Copies the selected files and folders. The GUI reads its public fields."""

    def __init__(self, serial, folder, entries, dest, include_hidden=False):
        super().__init__(daemon=True)
        self.serial = serial
        self.folder = folder.rstrip("/")
        self.entries = entries
        self.dest = dest
        self.include_hidden = include_hidden

        self.phase = "scanning"  # scanning, copying, then done / cancelled / failed
        self.message = ""
        self.found = 0
        self.files_total = self.files_done = self.skipped = 0
        self.bytes_total = self.bytes_done = 0
        self.current = ""
        self.failures = []  # (remote path, reason)
        self.seconds = 0.0

        self._cancel = threading.Event()
        self._lock = threading.Lock()
        self._conns = set()
        self._reserved = set()
        self._fatal = None
        self._samples = deque()

    @property
    def active(self):
        return self.phase in ("scanning", "copying")

    def cancel(self):
        self._cancel.set()
        with self._lock:
            conns = list(self._conns)
        for conn in conns:
            conn.close()

    def speed(self):
        """Bytes per second over the last few seconds. Call it from one thread."""
        now = time.monotonic()
        self._samples.append((now, self.bytes_done))
        while len(self._samples) > 2 and now - self._samples[0][0] > 4:
            self._samples.popleft()
        t0, b0 = self._samples[0]
        return max(0, self.bytes_done - b0) / (now - t0) if now > t0 else 0

    # -- internals

    def run(self):
        # Keep the Mac awake for as long as the copy runs.
        awake = subprocess.Popen(["/usr/bin/caffeinate", "-i", "-w", str(os.getpid())])
        try:
            self._run()
            self.phase = "done"
        except Cancelled:
            self.phase = "cancelled"
        except Exception as e:
            self.message = str(e)
            self.phase = "cancelled" if self._cancel.is_set() else "failed"
        finally:
            awake.terminate()
            awake.wait()

    def _open(self):
        if self._cancel.is_set():
            raise Cancelled
        conn = Sync(self.serial)
        with self._lock:
            self._conns.add(conn)
        return conn

    def _close(self, conn):
        with self._lock:
            self._conns.discard(conn)
        conn.close()

    def _run(self):
        tasks = self._plan()
        self.files_total = len(tasks)
        self.bytes_total = sum(t.size for t in tasks)
        os.makedirs(self.dest, exist_ok=True)
        free = shutil.disk_usage(self.dest).free
        if self.bytes_total > free - SPACE_RESERVE:
            raise Fatal(f"Not enough space on this Mac: {human(self.bytes_total)} to copy, "
                        f"{human(free)} free.")

        self.phase = "copying"
        started = time.monotonic()
        todo = queue.SimpleQueue()
        for task in tasks:
            todo.put(task)
        workers = [threading.Thread(target=self._worker, args=(todo,), daemon=True)
                   for _ in range(min(WORKERS, len(tasks)))]
        for w in workers:
            w.start()
        for w in workers:
            w.join()
        self.seconds = time.monotonic() - started
        if self._fatal:
            raise self._fatal
        if self._cancel.is_set():
            raise Cancelled

    def _plan(self):
        """Walk the selection and decide where every file goes."""
        v2 = supports_v2(self.serial)
        conn = self._open()
        tasks = []
        try:
            stack = [(self.folder, self.dest, self.entries)]
            while stack:
                remote_dir, local_dir, entries = stack.pop()
                if entries is None:
                    entries = conn.list(remote_dir, v2)
                    if not self.include_hidden:
                        entries = [e for e in entries if not e.name.startswith(".")]
                for e in sorted(entries, key=lambda e: e.name):
                    if self._cancel.is_set():
                        raise Cancelled
                    remote = f"{remote_dir}/{e.name}"
                    if is_dir(e):
                        stack.append((remote, os.path.join(local_dir, local_name(e.name)), None))
                    elif is_file(e):
                        self.found += 1
                        target = self._destination(local_dir, local_name(e.name), e)
                        if target:
                            tasks.append(FileTask(remote, target, e.size, e.mtime))
                        else:
                            self.skipped += 1
        finally:
            self._close(conn)
        return tasks

    def _destination(self, folder, name, entry):
        """A free path for this file, or None if it was already copied."""
        base, ext = os.path.splitext(name)
        n = 0
        while True:
            path = os.path.join(folder, f"{base} ({n}){ext}" if n else name)
            n += 1
            # Mac disks usually treat "A.jpg" and "a.jpg" as the same file.
            key = unicodedata.normalize("NFC", path).casefold()
            if key in self._reserved:
                continue
            try:
                st = os.stat(path)
            except OSError:
                self._reserved.add(key)
                return path
            if stat.S_ISREG(st.st_mode) and st.st_size == entry.size and abs(st.st_mtime - entry.mtime) <= 2:
                self._reserved.add(key)
                return None

    def _worker(self, todo):
        conn = None
        try:
            while not self._cancel.is_set() and not self._fatal:
                try:
                    task = todo.get_nowait()
                except queue.Empty:
                    return
                for attempt in (1, 2):
                    try:
                        if conn is None:
                            conn = self._open()
                        self._copy(conn, task)
                        break
                    except RemoteError as e:
                        self._fail(task, str(e))
                        self._close(conn)
                        conn = None
                        break
                    except AdbError as e:
                        if conn:
                            self._close(conn)
                            conn = None
                        if self._cancel.is_set():
                            return
                        if attempt == 2:
                            raise Fatal("The phone was disconnected. Plug it back in and press Copy "
                                        "again: finished files are skipped.") from e
                        time.sleep(1)
        except Cancelled:
            pass
        except Exception as e:
            self._fatal = self._fatal or e
        finally:
            if conn:
                self._close(conn)

    def _copy(self, conn, task):
        self.current = os.path.basename(task.local)
        folder = os.path.dirname(task.local)
        # Copy under a temporary name, so a half-copied file never looks complete.
        part = os.path.join(folder, f".phonecopy-{uuid.uuid4().hex[:12]}.part")
        received = 0

        def on_bytes(n):
            nonlocal received
            received += n
            with self._lock:
                self.bytes_done += n

        finished = False
        try:
            os.makedirs(folder, exist_ok=True)
            with open(part, "wb", buffering=0) as out:
                total = conn.receive(task.remote, out, on_bytes, self._cancel)
            # Older phones report only the low 32 bits of the size.
            if total != task.size and total & 0xFFFFFFFF != task.size:
                raise RemoteError("The file changed while it was being copied")
            os.utime(part, (task.mtime, task.mtime))
            os.rename(part, task.local)
            finished = True
            with self._lock:
                self.files_done += 1
        except OSError as e:
            if e.errno in (errno.ENOSPC, errno.EDQUOT):
                raise Fatal("This Mac ran out of disk space.") from e
            raise RemoteError(e.strerror or str(e)) from e
        finally:
            if not finished:
                with self._lock:
                    self.bytes_done -= received
                try:
                    os.unlink(part)
                except OSError:
                    pass

    def _fail(self, task, reason):
        with self._lock:
            self.failures.append((task.remote, reason))
            self.bytes_total -= task.size


def human(n):
    if n < 1000:
        return f"{int(n)} B"
    for unit in ("KB", "MB", "GB", "TB"):
        n /= 1000
        if n < 999.5 or unit == "TB":
            return f"{n:.0f} {unit}" if n >= 100 else f"{n:.1f} {unit}"
