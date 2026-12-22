"""Phone Copy: a small window for copying files from an Android phone to this Mac."""

import json
import os
import queue
import shutil
import subprocess
import threading
import time
import tkinter as tk
from tkinter import filedialog, messagebox, ttk

import engine
from engine import human

SETTINGS = os.path.expanduser("~/Library/Application Support/PhoneCopy/settings.json")
DEFAULT_DEST = os.path.expanduser("~/Downloads/Phone")

SHORTCUTS = [
    ("Internal storage", "/sdcard"),
    ("Camera", "/sdcard/DCIM/Camera"),
    ("Screenshots", "/sdcard/Pictures/Screenshots"),
    ("Screenshots", "/sdcard/DCIM/Screenshots"),
    ("Pictures", "/sdcard/Pictures"),
    ("Movies", "/sdcard/Movies"),
    ("Downloads", "/sdcard/Download"),
    ("Documents", "/sdcard/Documents"),
    ("Music", "/sdcard/Music"),
    ("Recordings", "/sdcard/Recordings"),
    ("WhatsApp", "/sdcard/Android/media/com.whatsapp/WhatsApp/Media"),
    ("WhatsApp", "/sdcard/WhatsApp/Media"),
]

HELP_NONE = """Connect your phone

1.  Plug the phone into this Mac with a USB cable that carries data.
2.  On the phone, open Settings → About phone and tap "Build number" 7 times.
3.  Open Settings → System → Developer options and turn on "USB debugging".
4.  Unlock the phone and tap Allow when it asks about this computer.

The phone appears here by itself. Steps 2 and 3 are only needed once."""

HELP_UNAUTHORIZED = """Allow this Mac on your phone

Unlock the phone and tap Allow on the "Allow USB debugging?" message.

No message? Unplug the cable and plug it in again."""

HELP_OFFLINE = """The phone is not responding

Unlock it, then unplug the cable and plug it in again."""


def duration(seconds):
    seconds = int(seconds)
    if seconds < 60:
        return f"{seconds} s"
    if seconds < 3600:
        return f"{seconds // 60} min {seconds % 60} s"
    return f"{seconds // 3600} h {seconds % 3600 // 60} min"


def plural(n, word):
    return f"{n:,} {word}" + ("" if n == 1 else "s")


class App:
    def __init__(self, root):
        self.root = root
        self.events = queue.SimpleQueue()  # functions background threads want run here
        self.devices = []
        self.serial = None
        self.v2 = True
        self.path = None
        self.entries = []
        self.rows = {}
        self.load_id = 0
        self.job = None
        self.sort = ("mtime", True)
        self.dest = self.load_dest()

        root.title("Phone Copy")
        root.geometry("920x620")
        root.minsize(720, 480)
        root.protocol("WM_DELETE_WINDOW", self.quit)
        try:
            root.createcommand("::tk::mac::Quit", self.quit)
        except tk.TclError:
            pass
        self.build()
        self.show_help("Looking for your phone…")
        self.update_dest()
        threading.Thread(target=self.watch_devices, daemon=True).start()
        self.tick()

    # -- layout

    def build(self):
        root = self.root
        root.columnconfigure(0, weight=1)
        root.rowconfigure(1, weight=1)

        top = ttk.Frame(root, padding=(14, 12, 14, 8))
        top.grid(row=0, sticky="ew")
        top.columnconfigure(3, weight=1)
        self.device_box = ttk.Combobox(top, state="readonly", width=24)
        self.device_box.grid(row=0, column=0, padx=(0, 10))
        self.device_box.bind("<<ComboboxSelected>>", self.device_chosen)
        self.up_btn = ttk.Button(top, text="↑ Up", width=5, command=self.go_up)
        self.up_btn.grid(row=0, column=1)
        self.refresh_btn = ttk.Button(top, text="Refresh", width=7, command=self.refresh)
        self.refresh_btn.grid(row=0, column=2, padx=(4, 10))
        self.path_label = ttk.Label(top, anchor="w")
        self.path_label.grid(row=0, column=3, sticky="ew")
        self.hidden = tk.BooleanVar(value=False)
        ttk.Checkbutton(top, text="Include hidden files", variable=self.hidden,
                        command=self.fill_table).grid(row=0, column=4)

        middle = ttk.Frame(root, padding=(14, 0))
        middle.grid(row=1, sticky="nsew")
        middle.columnconfigure(1, weight=1)
        middle.rowconfigure(0, weight=1)

        self.places = ttk.Treeview(middle, show="tree", selectmode="browse")
        self.places.column("#0", width=160, stretch=False)
        self.places.grid(row=0, column=0, sticky="ns", padx=(0, 10))
        self.places.bind("<<TreeviewSelect>>", self.place_chosen)

        self.table = ttk.Treeview(middle, columns=("size", "mtime"), selectmode="extended")
        self.table.column("#0", width=380)
        self.table.column("size", width=90, anchor="e", stretch=False)
        self.table.column("mtime", width=150, anchor="w", stretch=False)
        for col, key in (("#0", "name"), ("size", "size"), ("mtime", "mtime")):
            self.table.heading(col, command=lambda k=key: self.sort_by(k))
        self.table.grid(row=0, column=1, sticky="nsew")
        bar = ttk.Scrollbar(middle, command=self.table.yview)
        bar.grid(row=0, column=2, sticky="ns")
        self.table.configure(yscrollcommand=bar.set)
        self.table.bind("<Double-1>", self.open_row)
        self.table.bind("<Return>", self.open_row)
        self.table.bind("<<TreeviewSelect>>", lambda e: self.update_buttons())
        self.table.bind("<Command-a>", self.select_all)

        self.help = ttk.Frame(middle, padding=30)
        self.help_label = ttk.Label(self.help, justify="left", wraplength=560)
        self.help_label.place(relx=0.5, rely=0.45, anchor="center")

        bottom = ttk.Frame(root, padding=(14, 10, 14, 14))
        bottom.grid(row=2, sticky="ew")
        bottom.columnconfigure(1, weight=1)
        ttk.Label(bottom, text="Save to:").grid(row=0, column=0, sticky="w")
        self.dest_label = ttk.Label(bottom, anchor="w")
        self.dest_label.grid(row=0, column=1, sticky="ew", padx=6)
        self.choose_btn = ttk.Button(bottom, text="Change…", command=self.choose_dest)
        self.choose_btn.grid(row=0, column=2)
        ttk.Button(bottom, text="Open in Finder", command=self.open_dest).grid(row=0, column=3, padx=(4, 0))

        self.progress = ttk.Progressbar(bottom, maximum=1000)
        self.progress.grid(row=1, column=0, columnspan=4, sticky="ew", pady=(10, 6))
        self.status = ttk.Label(bottom, anchor="w")
        self.status.grid(row=2, column=0, columnspan=2, sticky="ew")
        self.all_btn = ttk.Button(bottom, text="Select all", command=self.select_all)
        self.all_btn.grid(row=2, column=2)
        self.copy_btn = ttk.Button(bottom, text="Copy", default="active", command=self.copy_or_cancel)
        self.copy_btn.grid(row=2, column=3, sticky="ew", padx=(4, 0))
        self.update_buttons()

    def show_help(self, text):
        self.help_label.configure(text=text)
        self.help.grid(row=0, column=0, columnspan=3, sticky="nsew")
        self.help.lift()

    # -- background work

    def background(self, work, done):
        """Run work() in a thread, then done(result, error) in the window's thread."""
        def run():
            try:
                result, error = work(), None
            except Exception as e:
                result, error = None, e
            self.events.put(lambda: done(result, error))
        threading.Thread(target=run, daemon=True).start()

    def tick(self):
        while True:
            try:
                event = self.events.get_nowait()
            except queue.Empty:
                break
            event()
        if self.job:
            self.show_progress()
        self.root.after(150, self.tick)

    def watch_devices(self):
        last = None
        while True:
            try:
                try:
                    now = engine.list_devices()
                except engine.AdbError:
                    engine.start_server()
                    now = engine.list_devices()
                state = (now, None)
            except Exception as e:
                state = ([], str(e))
            if state != last:
                last = state
                self.events.put(lambda s=state: self.devices_changed(*s))
            time.sleep(1.5)

    # -- phone

    def devices_changed(self, devices, error):
        self.devices = devices
        self.device_box.configure(values=[d.model if d.state == "device" else "Phone (not ready)" for d in devices])
        chosen = next((d for d in devices if d.serial == self.serial and d.state == "device"), None)
        if chosen:
            self.device_box.current(devices.index(chosen))
            return
        self.use_device(next((d for d in devices if d.state == "device"), devices[0] if devices else None), error)

    def device_chosen(self, _event):
        self.use_device(self.devices[self.device_box.current()])

    def use_device(self, device, error=None):
        self.serial = self.path = None
        self.entries = []
        self.path_label.configure(text="")
        self.load_id += 1
        self.places.delete(*self.places.get_children())
        self.fill_table()
        if device is None:
            self.device_box.set("No phone connected")
            self.show_help(error or HELP_NONE)
            return
        self.device_box.current(self.devices.index(device))
        if device.state != "device":
            self.show_help(HELP_UNAUTHORIZED if device.state in ("unauthorized", "authorizing") else HELP_OFFLINE)
            return
        self.serial = serial = device.serial
        self.show_help("Opening your phone…")

        def work():
            v2 = engine.supports_v2(serial)
            conn = engine.Sync(serial)
            try:
                places = [(label, path) for label, path in SHORTCUTS if conn.exists(path)]
                cards = [(f"SD card {e.name}", f"/storage/{e.name}") for e in conn.list("/storage", v2)
                         if e.name not in ("emulated", "self")
                         and not e.name.startswith("sdcard")]  # old aliases of internal storage
                return v2, places[:1] + cards + places[1:]
            finally:
                conn.close()

        def done(result, err):
            if serial != self.serial:
                return
            if err:
                self.serial = None
                self.show_help(f"Couldn't open the phone: {err}\n\nUnplug it and plug it in again.")
                return
            self.v2, places = result
            for label, path in places:
                self.places.insert("", "end", iid=path, text=label)
            self.help.grid_remove()
            paths = [p for _, p in places]
            start = "/sdcard/DCIM/Camera" if "/sdcard/DCIM/Camera" in paths else "/sdcard"
            if start in paths:
                self.places.selection_set(start)
            else:
                self.load(start)

        self.background(work, done)

    # -- browsing

    def place_chosen(self, _event):
        chosen = self.places.selection()
        if chosen and chosen[0] != self.path:
            self.load(chosen[0])

    def load(self, path):
        if not self.serial:
            return
        self.path = path
        self.entries = []
        self.load_id += 1
        load_id, serial, v2 = self.load_id, self.serial, self.v2
        self.path_label.configure(text=self.pretty(path))
        if self.places.exists(path):
            self.places.selection_set(path)
        else:
            self.places.selection_set(())
        self.fill_table()
        if not self.busy():
            self.status.configure(text="Loading…")

        def work():
            conn = engine.Sync(serial)
            try:
                return conn.list(path, v2)
            finally:
                conn.close()

        def done(entries, error):
            if load_id != self.load_id:
                return
            self.entries = [e for e in entries or [] if engine.is_dir(e) or engine.is_file(e)]
            self.fill_table()
            if error and not self.busy():
                self.status.configure(text=f"Couldn't open this folder: {error}")

        self.background(work, done)

    @staticmethod
    def pretty(path):
        for root, name in (("/sdcard", "Internal storage"), ("/storage", "SD card")):
            if path == root or path.startswith(root + "/"):
                return (name + path[len(root):]).replace("/", "  ›  ")
        return path

    def fill_table(self):
        key, reverse = self.sort
        for col, k, text in (("#0", "name", "Name"), ("size", "size", "Size"), ("mtime", "mtime", "Modified")):
            self.table.heading(col, text=text + ((" ▼" if reverse else " ▲") if k == key else ""))
        self.table.delete(*self.table.get_children())
        self.rows = {}
        shown = [e for e in self.entries if self.hidden.get() or not e.name.startswith(".")]
        folders = sorted((e for e in shown if engine.is_dir(e)), key=lambda e: e.name.casefold(),
                         reverse=reverse and key == "name")
        sort_key = (lambda e: e.name.casefold()) if key == "name" else (lambda e: getattr(e, key))
        files = sorted((e for e in shown if engine.is_file(e)), key=sort_key, reverse=reverse)
        for e in folders + files:
            folder = engine.is_dir(e)
            row = self.table.insert("", "end", text=("📁  " if folder else "      ") + engine.local_name(e.name),
                                    values=("" if folder else human(e.size),
                                            time.strftime("%d %b %Y, %H:%M", time.localtime(e.mtime))))
            self.rows[row] = e
        self.update_buttons()

    def sort_by(self, key):
        self.sort = (key, not self.sort[1] if key == self.sort[0] else key != "name")
        self.fill_table()

    def open_row(self, event):
        row = self.table.identify_row(event.y) if event.num == 1 else self.table.focus()
        entry = self.rows.get(row)
        if entry and engine.is_dir(entry):
            self.load(f"{self.path}/{entry.name}")

    def go_up(self):
        if self.can_go_up():
            self.load(os.path.dirname(self.path))

    def can_go_up(self):
        return bool(self.path) and self.path != "/sdcard" and os.path.dirname(self.path) != "/storage"

    def refresh(self):
        if self.path:
            self.load(self.path)

    def select_all(self, _event=None):
        self.table.selection_set(self.table.get_children())
        self.table.focus_set()
        return "break"

    # -- destination

    @staticmethod
    def load_dest():
        try:
            with open(SETTINGS) as f:
                dest = json.load(f)["dest"]
            if os.path.isdir(dest):
                return dest
        except (OSError, ValueError, KeyError, TypeError):
            pass
        return DEFAULT_DEST

    def choose_dest(self):
        start = self.dest if os.path.isdir(self.dest) else os.path.expanduser("~")
        chosen = filedialog.askdirectory(initialdir=start, title="Save files to", mustexist=False)
        if not chosen:
            return
        self.dest = chosen
        self.update_dest()
        try:
            os.makedirs(os.path.dirname(SETTINGS), exist_ok=True)
            with open(SETTINGS, "w") as f:
                json.dump({"dest": chosen}, f)
        except OSError:
            pass  # only means the folder isn't remembered next time

    def update_dest(self):
        folder = self.dest
        while not os.path.isdir(folder):
            folder = os.path.dirname(folder)
        shown = self.dest.replace(os.path.expanduser("~"), "~", 1)
        self.dest_label.configure(text=f"{shown}   ({human(shutil.disk_usage(folder).free)} free)")

    def open_dest(self):
        try:
            os.makedirs(self.dest, exist_ok=True)
        except OSError as e:
            messagebox.showerror("Phone Copy", f"Can't open {self.dest}: {e.strerror}")
            return
        subprocess.Popen(["/usr/bin/open", self.dest])

    # -- copying

    def busy(self):
        return self.job is not None

    def update_buttons(self):
        chosen = [self.rows[r] for r in self.table.selection() if r in self.rows]
        self.up_btn.state(["!disabled" if self.can_go_up() else "disabled"])
        self.refresh_btn.state(["!disabled" if self.path else "disabled"])
        self.all_btn.state(["!disabled" if self.rows else "disabled"])
        self.choose_btn.state(["disabled" if self.busy() else "!disabled"])
        if self.busy():
            self.copy_btn.configure(text="Cancel")
            self.copy_btn.state(["!disabled"])
            return
        self.copy_btn.configure(text="Copy")
        self.copy_btn.state(["!disabled" if chosen else "disabled"])
        self.copy_btn.configure(default="active" if chosen else "normal")
        if chosen:
            folders = sum(engine.is_dir(e) for e in chosen)
            files = len(chosen) - folders
            parts = [plural(folders, "folder")] if folders else []
            if files:
                size = sum(e.size for e in chosen if engine.is_file(e))
                parts.append(f"{plural(files, 'file')} ({human(size)})")
            self.status.configure(text=" and ".join(parts) + " selected")
        elif self.serial:
            self.status.configure(text=f"{plural(len(self.rows), 'item')}. Select what to copy; "
                                       "double-click a folder to open it.")
        else:
            self.status.configure(text="")

    def copy_or_cancel(self):
        if self.busy():
            self.copy_btn.state(["disabled"])
            self.job.cancel()
            return
        chosen = [self.rows[r] for r in self.table.selection()]
        if not chosen or not self.serial:
            return
        self.job = engine.CopyJob(self.serial, self.path, chosen, self.dest, self.hidden.get())
        self.job.start()
        self.progress.configure(value=0)
        self.update_buttons()

    def show_progress(self):
        job = self.job
        if not job.active:
            self.finish(job)
        elif job.phase == "scanning":
            self.status.configure(text=f"Looking through folders… {plural(job.found, 'file')} found")
        else:
            total, done = job.bytes_total, job.bytes_done
            self.progress.configure(value=1000 * done / total if total > 0 else 0)
            speed = job.speed()
            text = f"{job.files_done:,} of {job.files_total:,} files   ·   {human(done)} of {human(total)}"
            if speed > 0:
                text += f"   ·   {human(speed)}/s   ·   {duration((total - done) / speed)} left"
            self.status.configure(text=text)

    def finish(self, job):
        self.job = None
        self.update_buttons()
        self.update_dest()
        copied = f"{plural(job.files_done, 'file')} copied"
        if job.phase == "done":
            self.progress.configure(value=1000)
            if job.files_done:
                copied += f": {human(job.bytes_done)} in {duration(job.seconds)}"
                if job.seconds >= 1:
                    copied += f" ({human(job.bytes_done / job.seconds)}/s)"
            text = copied
            if job.skipped:
                text += f". {job.skipped:,} already on this Mac"
            if job.failures:
                text += f". {len(job.failures):,} failed"
        elif job.phase == "cancelled":
            text = f"Cancelled. {copied}; press Copy again to continue."
        else:
            text = f"Stopped. {copied}."
        self.status.configure(text=text)

        if job.phase == "failed":
            messagebox.showerror("Phone Copy", job.message)
        elif job.failures:
            lines = [f"{os.path.basename(engine.local_name(p))}: {why}" for p, why in job.failures[:10]]
            if len(job.failures) > 10:
                lines.append(f"…and {len(job.failures) - 10:,} more")
            messagebox.showwarning("Phone Copy", f"{plural(len(job.failures), 'file')} couldn't be copied:\n\n"
                                   + "\n".join(lines))

    def quit(self):
        if self.job and self.job.active:
            if not messagebox.askyesno("Phone Copy", "A copy is still running. Stop it and quit?"):
                return
            self.job.cancel()
            self.job.join(5)  # lets it remove half-copied files
        self.root.destroy()


def main():
    root = tk.Tk()
    App(root)
    root.lift()
    root.focus_force()
    root.mainloop()


if __name__ == "__main__":
    main()
