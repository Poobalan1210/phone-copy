"""A stand-in adb server that serves a local folder as a phone's storage.

    python3 tests/fake_phone.py <folder> [port]

<folder>/sdcard and <folder>/storage become /sdcard and /storage on the phone.
"""

import os
import shlex
import socketserver
import struct
import sys
import threading
import time


class FakePhone(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True

    def __init__(self, root, port=0, v2=True):
        super().__init__(("127.0.0.1", port), Handler)
        self.root = root
        self.v2 = v2
        self.connected = True
        self.delay = 0          # seconds to wait per 64 KB, to imitate a slow cable
        self.unplug_after = None  # bytes to send before "pulling the cable"
        self.sent = 0

    def handle_error(self, request, client_address):
        pass  # clients hanging up is part of the tests

    def start(self):
        threading.Thread(target=self.serve_forever, daemon=True).start()
        return self


class Handler(socketserver.StreamRequestHandler):
    def text(self, value):
        self.wfile.write(b"OKAY%04x" % len(value) + value)

    def handle(self):
        phone = self.server
        while True:
            head = self.rfile.read(4)
            if not head:
                return
            service = self.rfile.read(int(head, 16)).decode()
            if service == "host:version":
                return self.text(b"0029")
            if service == "host:devices-l":
                return self.text(b"FAKE1 device usb:1-1 product:x model:Fake_Phone transport_id:1\n"
                                 if phone.connected else b"")
            if service.endswith(":features") or service == "host:features":
                return self.text(b"shell_v2,cmd,stat_v2,ls_v2" if phone.v2 else b"cmd")
            if not phone.connected:
                msg = b"device 'FAKE1' not found"
                return self.wfile.write(b"FAIL%04x" % len(msg) + msg)
            if service.startswith("host:tport:"):
                self.wfile.write(b"OKAY" + struct.pack("<Q", 1))
            elif service.startswith("host:transport"):
                self.wfile.write(b"OKAY")
            elif service == "sync:":
                self.wfile.write(b"OKAY")
                return self.sync()
            elif service.startswith("exec:head -c "):
                _, _, count, path = shlex.split(service[5:])
                with open(phone.root + path, "rb") as f:
                    return self.wfile.write(b"OKAY" + f.read(int(count)))
            elif service.startswith("exec:"):
                return self.wfile.write(b"OKAY")
            else:
                return self.wfile.write(b"FAIL0007unknown")

    def stat(self, path, follow=False):
        try:
            return os.stat(path) if follow else os.lstat(path)
        except OSError:
            return None

    def sync(self):
        phone = self.server
        while True:
            head = self.rfile.read(8)
            if len(head) < 8 or head[:4] == b"QUIT":
                return
            cmd, n = struct.unpack("<4sI", head)
            path = phone.root.encode() + self.rfile.read(n)
            if cmd == b"STAT":
                s = self.stat(path)
                self.wfile.write(struct.pack("<4sIII", b"STAT", *(
                    (s.st_mode, s.st_size & 0xFFFFFFFF, int(s.st_mtime)) if s else (0, 0, 0))))
            elif cmd in (b"STA2", b"LST2"):
                s = self.stat(path, cmd == b"STA2")
                self.wfile.write(cmd + (self.v2(s) if s else struct.pack("<I", 2) + bytes(64)))
            elif cmd in (b"LIST", b"LIS2"):
                self.list(path, cmd == b"LIS2")
            elif cmd == b"RECV":
                self.recv(path)
            elif cmd == b"SEND":
                self.store(path)
            else:
                return

    def store(self, path):
        """Like the real phone: make folders, and delete the file if the sender vanishes."""
        phone = self.server
        path = path.rpartition(b",")[0]
        error = None
        f = None
        try:
            os.makedirs(os.path.dirname(path), exist_ok=True)
            f = open(path, "wb")
        except OSError as e:
            error = os.strerror(e.errno).encode()
        while True:
            head = self.rfile.read(8)
            cmd, n = struct.unpack("<4sI", head) if len(head) == 8 else (b"", 0)
            if cmd == b"DATA":
                data = self.rfile.read(n)
                if phone.delay:
                    time.sleep(phone.delay)
                phone.sent += n
                if phone.unplug_after is not None and phone.sent > phone.unplug_after:
                    phone.connected = False
                if phone.connected and len(data) == n:
                    if f:
                        f.write(data)
                    continue
            if f:
                f.close()
            if cmd != b"DONE":
                if f:
                    os.unlink(path)
                raise ConnectionError("sender vanished")
            if error:
                return self.wfile.write(struct.pack("<4sI", b"FAIL", len(error)) + error)
            os.utime(path, (n, n))
            return self.wfile.write(struct.pack("<4sI", b"OKAY", 0))

    @staticmethod
    def v2(s):
        return struct.pack("<IQQIIIIQqqq", 0, s.st_dev & 0xFFFFFFFF, s.st_ino, s.st_mode, s.st_nlink,
                           s.st_uid, s.st_gid, s.st_size, int(s.st_atime), int(s.st_mtime), int(s.st_ctime))

    def list(self, path, v2):
        names = [b".", b".."] + os.listdir(path) if os.path.isdir(path) else []
        for name in names:
            s = os.lstat(os.path.join(path, name))
            if v2:
                self.wfile.write(b"DNT2" + self.v2(s) + struct.pack("<I", len(name)) + name)
            else:
                self.wfile.write(struct.pack("<4sIIII", b"DENT", s.st_mode, s.st_size & 0xFFFFFFFF,
                                             int(s.st_mtime), len(name)) + name)
        self.wfile.write(b"DONE" + bytes(72 if v2 else 16))

    def recv(self, path):
        phone = self.server
        try:
            f = open(path, "rb")
        except OSError as e:
            msg = os.strerror(e.errno).encode()
            return self.wfile.write(struct.pack("<4sI", b"FAIL", len(msg)) + msg)
        with f:
            while chunk := f.read(65536):
                if phone.delay:
                    time.sleep(phone.delay)
                phone.sent += len(chunk)
                if phone.unplug_after is not None and phone.sent > phone.unplug_after:
                    phone.connected = False
                if not phone.connected:
                    raise ConnectionError("unplugged")
                self.wfile.write(struct.pack("<4sI", b"DATA", len(chunk)) + chunk)
        self.wfile.write(struct.pack("<4sI", b"DONE", 0))


if __name__ == "__main__":
    server = FakePhone(os.path.abspath(sys.argv[1]), int(sys.argv[2]) if len(sys.argv) > 2 else 5999)
    server.delay = float(os.environ.get("DELAY", "0"))
    server.serve_forever()
