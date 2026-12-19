#!/usr/bin/env python3
"""
google_photos_organizer.py

Builds, and later UPDATES, a clean local archive of Google Photos by merging:
  A) Google Takeout archives     takeout-*/Takeout/Google Photos/<Folder>/...
  B) albums downloaded by hand   <Album>/...   (e.g. albums shared with you)
into a single archive:           <archive>/<Folder or Album>/...

Python port of google_photos_organizer.sh: same behaviour, same log format,
same special folders and same cache, so the two can be used interchangeably
on the same archive. Only the Python standard library is used; the external
tools are the same as the bash version:

  exiftool     (required)  capture date and dimensions
  ImageMagick  (optional)  pixel signature of photos
  ffmpeg       (optional)  hash of the video stream

Run with --help for the options. See README.md for the full documentation.
License: MIT
"""

import argparse
import filecmp
import hashlib
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
from datetime import datetime

KNOWN_PHOTOS_DIRS = ["Google Photos", "Google Foto", "Google Fotos", "Google Fotó", "Google Zdjęcia"]
KNOWN_TRASH_DIRS = ["Trash", "Cestino", "Papelera", "Corbeille", "Papierkorb", "Lixeira", "Prullenbak", "Kosz"]

IMAGE_EXT = (".jpg", ".jpeg", ".png", ".heic", ".heif", ".webp", ".gif", ".tif", ".tiff", ".bmp")
VIDEO_EXT = (".mp4", ".m4v", ".mov", ".qt", ".3gp", ".3g2", ".mkv", ".avi", ".mts", ".m2ts",
             ".wmv", ".webm", ".mpg", ".mpeg")
SPECIAL_DIRS = ("_duplicates", "_to_review", "_log", "_index")
# Takeout year folders, depending on the account language (matched case-insensitively)
DEFAULT_YEAR_RE = r"^(photos from|foto da|fotos de|fotos von|photos de|foto.s uit|zdjęcia z) (19|20)[0-9]{2}$"
SIDECAR_N_RE = re.compile(r"^(.*)(\([0-9]+\))(\.[^.]+)$")

TTY = sys.stdout.isatty()
RED, GRN, YLW, BLD, RST = (("\033[31m", "\033[32m", "\033[33m", "\033[1m", "\033[0m")
                           if TTY else ("", "", "", "", ""))


class Fatal(Exception):
    pass


def info(msg):
    print(f"{GRN}>>{RST} {msg}", flush=True)


def warn(msg):
    print(f"{YLW}WARNING:{RST} {msg}", file=sys.stderr, flush=True)


def human(n):
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if n < 1024 or unit == "TB":
            return f"{n:.1f}{unit}" if unit != "B" else f"{n}B"
        n /= 1024


def bkey(path):
    """Byte order, same as `LC_ALL=C sort` in the bash version."""
    return os.fsencode(path)


def walk_files(root, maxdepth=None):
    """All regular files under root (no symlinks), sorted in byte order.
    maxdepth=1: only the files directly inside root (like `find -maxdepth 1`)."""
    out = []
    if maxdepth == 1:
        try:
            out = [e.path for e in os.scandir(root) if e.is_file(follow_symlinks=False)]
        except FileNotFoundError:
            pass
    else:
        for dirpath, dirnames, filenames in os.walk(root):
            for fn in filenames:
                p = os.path.join(dirpath, fn)
                if os.path.isfile(p) and not os.path.islink(p):
                    out.append(p)
    out.sort(key=bkey)
    return out


def subdirs(path):
    try:
        return sorted((e.name for e in os.scandir(path) if e.is_dir(follow_symlinks=False)), key=bkey)
    except FileNotFoundError:
        return []


def step_progress(cur, tot):
    """Progress line for long silent phases: updated in place on a terminal, every 500 otherwise."""
    if tot <= 0:
        return
    if TTY:
        if cur % 25 == 0 or cur == tot:
            print(f"\r   [IN PROGRESS] {cur} / {tot} files ({cur * 100 // tot}%)", end="", flush=True)
        if cur == tot:
            print()
    elif cur % 500 == 0:
        print(f"   [IN PROGRESS] {cur} / {tot} files ({cur * 100 // tot}%)", flush=True)


def lev(a, b):
    a, b = a.lower(), b.lower()
    prev = list(range(len(b) + 1))
    for i, ca in enumerate(a, 1):
        cur = [i]
        for j, cb in enumerate(b, 1):
            cur.append(min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (ca != cb)))
        prev = cur
    return prev[-1]


YEAR_RE = re.compile(r"(19|20)[0-9]{2}")


def years(name):
    return " ".join(m.group(0) for m in YEAR_RE.finditer(name))


# -----------------------------------------------------------------------------
# Hashing, metadata, content signatures
# -----------------------------------------------------------------------------
def hash_of(path):
    """SHA-256 of the content. For .json files lines with "imageViews" are
    ignored (identical to `grep -v '"imageViews"' | sha256sum`)."""
    h = hashlib.sha256()
    if path.lower().endswith(".json"):
        with open(path, "rb") as fh:
            data = fh.read()
        lines = data.split(b"\n")
        if data.endswith(b"\n"):
            lines = lines[:-1]
        if data:
            for line in lines:
                if b'"imageViews"' not in line:
                    h.update(line + b"\n")
    else:
        with open(path, "rb") as fh:
            for chunk in iter(lambda: fh.read(1 << 20), b""):
                h.update(chunk)
    return h.hexdigest()


def exif_scan(args):
    """Runs exiftool and returns {path: "date|dimensions"}."""
    cmd = ["exiftool", "-q", "-q", "-fast", "-T", "-d", "%Y:%m:%d %H:%M:%S",
           "-filepath", "-DateTimeOriginal", "-CreateDate", "-ImageSize", "--ext", "json"]
    for d in SPECIAL_DIRS:
        cmd += ["-i", d]
    cmd += args
    try:
        res = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    except OSError:
        return {}
    out = {}
    for line in res.stdout.decode("utf-8", "surrogateescape").split("\n"):
        if not line:
            continue
        f = line.split("\t")
        f += [""] * (4 - len(f))
        d = f[1]
        if d in ("", "-") or d.startswith("0000"):
            d = f[2]
        if d in ("", "-") or d.startswith("0000"):
            continue
        s = f[3] if f[3] != "" else "-"
        out[f[0]] = d[:19] + "|" + s
    return out


class Organizer:
    def __init__(self, a):
        self.a = a
        self.mode = a.mode
        self.cur_tmp = None
        self.lock_dir = None
        # per-folder state
        self.HASH, self.KEY, self.META, self.SIG, self.PLANNED = {}, {}, {}, {}, {}
        # archive cache
        self.C_STAMP, self.C_HASH, self.C_KEY = {}, {}, {}
        self.REJECTED = {}
        self.T = dict(new=0, dupb=0, dupc=0, rej=0, rev=0, err=0, done=0)
        self.c = {}
        self.need_meta = []

    # ------------------------------------------------------------------ setup
    def setup(self):
        a = self.a
        if shutil.which("exiftool") is None:
            raise Fatal("command not found: exiftool  (sudo apt install libimage-exiftool-perl)")
        self.have_im = self.have_ffmpeg = False
        if not a.no_content:
            self.have_im = shutil.which("identify") is not None
            self.have_ffmpeg = shutil.which("ffmpeg") is not None
            if not self.have_im:
                warn("ImageMagick not installed: photo content will not be compared (sudo apt install imagemagick)")
            if not self.have_ffmpeg:
                warn("ffmpeg not installed: video content will not be compared (sudo apt install ffmpeg)")
        self.content = self.have_im or self.have_ffmpeg

        if not os.path.isdir(a.source):
            raise Fatal(f"source folder does not exist: {a.source}")
        self.src = os.path.realpath(a.source)
        self.dest = os.path.realpath(a.dest or os.path.join(self.src, "Google_Photos_archive"))
        if self.dest == self.src:
            raise Fatal("source and archive cannot be the same folder")
        if (self.src + "/").startswith(self.dest + "/"):
            raise Fatal("the source is inside the archive")

        # Takeout photo folders
        self.batches = []
        takeouts = sorted((os.path.join(self.src, d, "Takeout") for d in subdirs(self.src)
                           if d.startswith("takeout-")), key=bkey)
        for t in takeouts:
            if not os.path.isdir(t):
                continue
            found = False
            for d in subdirs(t):
                if self.is_photos_dir(d):
                    self.batches.append(os.path.realpath(os.path.join(t, d)))
                    found = True
            if not found:
                warn(f"no photos folder recognised in {t} (contents: {';'.join(sorted(os.listdir(t)))}) "
                     "- use --takeout-name")

        # albums downloaded by hand
        self.manual = []
        for name in subdirs(self.src):
            d = os.path.realpath(os.path.join(self.src, name))
            if name.startswith(("takeout-", "_", ".")) or d == self.dest:
                continue
            if (self.dest + "/").startswith(d + "/") or (d + "/").startswith(self.dest + "/"):
                continue
            self.manual.append(name)
        if not self.batches and not self.manual:
            raise Fatal(f"no Takeout archive and no album found in {self.src}")
        for b in self.batches:
            if (self.dest + "/").startswith(b + "/"):
                raise Fatal(f"the archive is inside a Takeout folder: {self.dest}")

        self.is_manual = set(self.manual)
        all_names = set(self.manual)
        for b in self.batches:
            all_names.update(subdirs(b))
        self.all_names = all_names
        folders = []
        for n in sorted(all_names, key=bkey):
            if a.skip_trash and n not in self.is_manual and self.is_trash(n):
                continue
            if a.only and n not in a.only:
                continue
            folders.append(n)
        if not folders:
            raise Fatal("nothing to process")
        self.folders = folders

    def is_photos_dir(self, name):
        if self.a.takeout_name:
            return name == self.a.takeout_name
        return name.lower() in (k.lower() for k in KNOWN_PHOTOS_DIRS)

    @staticmethod
    def is_trash(name):
        return name.lower() in (k.lower() for k in KNOWN_TRASH_DIRS)

    def lock(self):
        os.makedirs(os.path.dirname(self.dest), exist_ok=True)
        if self.mode == "dry":
            return
        self.lock_dir = os.path.join(os.path.dirname(self.dest), "." + os.path.basename(self.dest) + ".lock")
        try:
            os.mkdir(self.lock_dir)
        except FileExistsError:
            path, self.lock_dir = self.lock_dir, None
            raise Fatal(f"another run seems to be in progress (remove {path} if that is not the case)")

    def cleanup(self):
        if self.cur_tmp and os.path.exists(self.cur_tmp):
            os.remove(self.cur_tmp)
        if self.lock_dir:
            try:
                os.rmdir(self.lock_dir)
            except OSError:
                pass

    # -------------------------------------------------------------- inventory
    def inventory(self):
        a = self.a
        info(f"Source:  {self.src}")
        if os.path.isdir(self.dest):
            info(f"Archive: {self.dest}  {BLD}(exists: UPDATE, only missing files will be added){RST}")
        else:
            info(f"Archive: {self.dest}  (new)")
        info(f"Takeout archives: {len(self.batches)}   Albums downloaded by hand: {len(self.manual)}")
        info({"dry": f"Mode: {BLD}DRY RUN{RST} (no file will be touched)",
              "copy": f"Mode: {BLD}COPY{RST} (downloads are left untouched)",
              "move": f"Mode: {BLD}MOVE{RST}"}[self.mode])
        info(f"Content comparison: photos {'yes' if self.have_im else 'no'}, "
             f"videos {'yes' if self.have_ffmpeg else 'no'}")
        print()
        print(f"  {'TAKEOUT':>8} {'BY HAND':>8}   FOLDER")
        self.total_files = 0
        total_bytes = 0
        self.tk_count, self.man_count = {}, {}
        not_in_archive = []
        for n in self.folders:
            tk_files = [f for b in self.batches if os.path.isdir(os.path.join(b, n))
                        for f in walk_files(os.path.join(b, n))]
            mn_files = walk_files(os.path.join(self.src, n)) if n in self.is_manual else []
            total_bytes += sum(os.path.getsize(f) for f in tk_files + mn_files)
            self.tk_count[n], self.man_count[n] = len(tk_files), len(mn_files)
            self.total_files += len(tk_files) + len(mn_files)
            tag = ""
            if not os.path.isdir(os.path.join(self.dest, n)):
                tag = f"  {YLW}(new folder in the archive){RST}"
                not_in_archive.append(n)
            mn = str(len(mn_files)) if n in self.is_manual else "-"
            print(f"  {len(tk_files):>8} {mn:>8}   {n}{tag}")
        self.root_files = 0
        if not a.only:
            for b in self.batches:
                rf = walk_files(b, maxdepth=1)
                self.root_files += len(rf)
                total_bytes += sum(os.path.getsize(f) for f in rf)
        if self.root_files:
            print(f"  {self.root_files:>8} {'-':>8}   (files at the root of the Takeout photos folder)")
        self.total_files += self.root_files
        print()
        info(f"Total: {self.total_files} files ({human(total_bytes)})")

        if not_in_archive:
            cand = set(self.all_names)
            cand.update(d for d in subdirs(self.dest) if not d.startswith("_"))
            shown = False
            for n in not_in_archive:
                sim = ""
                for t in sorted(cand, key=bkey):
                    if t == n:
                        continue
                    y1, y2 = years(n), years(t)
                    if y1 and y2 and y1 != y2:
                        continue
                    if lev(n, t) <= 2:
                        sim += f'"{t}" '
                if sim:
                    if not shown:
                        print()
                        warn("folders with a name very similar to another one (renamed album? typo?):")
                        shown = True
                    print(f'    - "{n}"  similar to: {sim}')
            if shown:
                print("    If they are the same album, rename the downloaded folder before going on.")

        probe = self.dest
        while not os.path.isdir(probe):
            probe = os.path.dirname(probe)
        self.same_dev = os.stat(self.src).st_dev == os.stat(probe).st_dev
        free = shutil.disk_usage(probe).free
        need = total_bytes + total_bytes // 20 + (1 << 30)
        print()
        if self.mode == "move" and self.same_dev:
            info(f"Free space: {human(free)} (move on the same disk: no extra space needed)")
        else:
            info(f"Free space: {human(free)}; needed at most for --copy: {human(need)}")
            if free < need:
                if self.mode == "dry":
                    warn("free space may be insufficient for --copy (upper estimate)")
                else:
                    raise Fatal("not enough free space")

    def confirm(self):
        if self.mode == "dry":
            return
        print()
        print(f"{BLD}Proceed in '{self.mode}' mode?{RST} Type YES (upper case) to continue:", flush=True)
        try:
            with open("/dev/tty") as tty:
                answer = tty.readline().strip()
        except OSError:
            answer = sys.stdin.readline().strip()
        if answer != "YES":
            raise Fatal("cancelled, no file was touched")

    # ------------------------------------------------------------------- log
    def open_log(self):
        ts = datetime.now().strftime("%Y%m%d_%H%M%S")
        if self.mode == "dry":
            self.log_path = os.path.join(self.src, f"dry_run_{ts}.tsv")
        else:
            os.makedirs(os.path.join(self.dest, "_log"), exist_ok=True)
            self.log_path = os.path.join(self.dest, "_log", f"run_{ts}.tsv")
        self.logf = open(self.log_path, "w", encoding="utf-8", errors="surrogateescape")
        self.logf.write("action\tsource\tdestination\tnote\n")

    def log(self, action, src, dst, note=""):
        self.logf.write(f"{action}\t{src}\t{dst}\t{note}\n")
        self.logf.flush()

    # ----------------------------------------------------------------- cache
    @property
    def cache_file(self):
        return os.path.join(self.dest, "_index", "cache.tsv")

    def load_cache(self):
        if not os.path.isfile(self.cache_file):
            return
        with open(self.cache_file, encoding="utf-8", errors="surrogateescape") as fh:
            for line in fh:
                parts = line.rstrip("\n").split("\t", 3)
                if len(parts) < 4 or not parts[3]:
                    continue
                st, hh, kk, pp = parts
                self.C_STAMP[pp], self.C_HASH[pp], self.C_KEY[pp] = st, hh, kk

    def save_cache(self):
        if self.mode == "dry":
            return
        os.makedirs(os.path.join(self.dest, "_index"), exist_ok=True)
        tmp = f"{self.cache_file}.new.{os.getpid()}"
        with open(tmp, "w", encoding="utf-8", errors="surrogateescape") as fh:
            for p, h in self.C_HASH.items():
                if os.path.exists(p):
                    fh.write(f"{self.C_STAMP[p]}\t{h}\t{self.C_KEY.get(p) or '-'}\t{p}\n")
        os.replace(tmp, self.cache_file)

    @staticmethod
    def stamp(path):
        st = os.stat(path)
        return f"{st.st_size}|{int(st.st_mtime)}"

    def index_archive_file(self, f):
        st = self.stamp(f)
        if self.C_STAMP.get(f) != st or not self.C_HASH.get(f):
            self.C_STAMP[f], self.C_HASH[f], self.C_KEY[f] = st, hash_of(f), "-"
            if not f.lower().endswith(".json"):
                self.need_meta.append(f)

    def flush_meta(self):
        if not self.need_meta:
            return
        with tempfile.NamedTemporaryFile("w", delete=False, encoding="utf-8",
                                         errors="surrogateescape") as tf:
            tf.write("\n".join(self.need_meta) + "\n")
            name = tf.name
        try:
            self.C_KEY.update(exif_scan(["-@", name]))
        finally:
            os.remove(name)
        self.need_meta = []

    # ------------------------------------------------------- file operations
    def exists_or_planned(self, p):
        return os.path.lexists(p) or p in self.PLANNED

    def real_path(self, p):
        return p if os.path.exists(p) else self.PLANNED.get(p, "")

    def content_sig(self, p):
        r = self.real_path(p)
        if not r:
            return ""
        if r in self.SIG:
            return self.SIG[r]
        s = ""
        low = r.lower()
        try:
            if low.endswith(IMAGE_EXT) and self.have_im:
                out = subprocess.run(["identify", "-quiet", "-format", "%#\n", "--", r],
                                     stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=120).stdout
                first = out.decode(errors="replace").split("\n")[0].strip()
                s = f"img:{first}" if first else ""
            elif low.endswith(VIDEO_EXT) and self.have_ffmpeg:
                out = subprocess.run(["ffmpeg", "-nostdin", "-loglevel", "error", "-i", r,
                                      "-map", "0:v:0", "-c", "copy", "-f", "hash", "-hash", "sha256", "-"],
                                     stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=900).stdout
                first = out.decode(errors="replace").split("\n")[0].strip()
                s = f"vid:{first}" if first.startswith("SHA256=") else ""
        except (subprocess.TimeoutExpired, OSError):
            s = ""
        self.SIG[r] = s
        return s

    def free_name(self, dst):
        """Same name, or name__2.ext, name__3.ext ... (first free one)."""
        if not self.exists_or_planned(dst):
            return dst
        d, name = os.path.split(dst)
        base, ext = name, ""
        if "." in name:
            b, e = name.rsplit(".", 1)
            if b:
                base, ext = b, "." + e
        i = 2
        while self.exists_or_planned(os.path.join(d, f"{base}__{i}{ext}")):
            i += 1
        return os.path.join(d, f"{base}__{i}{ext}")

    def safe_copy(self, src, dst):
        self.cur_tmp = f"{dst}.partial.{os.getpid()}"
        shutil.copy2(src, self.cur_tmp)
        if not filecmp.cmp(src, self.cur_tmp, shallow=False) or os.path.lexists(dst):
            os.remove(self.cur_tmp)
            self.cur_tmp = None
            return False
        try:
            os.link(self.cur_tmp, dst)          # atomic, never overwrites
            os.remove(self.cur_tmp)
        except OSError:                        # filesystems without hard links
            if os.path.lexists(dst):
                os.remove(self.cur_tmp)
                self.cur_tmp = None
                return False
            os.rename(self.cur_tmp, dst)
        self.cur_tmp = None
        return filecmp.cmp(src, dst, shallow=False)

    def transfer(self, src, dst):
        if self.mode == "dry":
            self.PLANNED[dst] = src
            return True
        try:
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            if self.mode == "copy":
                return self.safe_copy(src, dst)
            # move
            if self.same_dev:
                if os.path.lexists(dst):
                    return False
                os.rename(src, dst)
                return os.path.exists(dst) and not os.path.exists(src)
            if self.safe_copy(src, dst):
                os.remove(src)
                return True
            return False
        except OSError as e:
            warn(f"{e}")
            if self.cur_tmp and os.path.exists(self.cur_tmp):
                os.remove(self.cur_tmp)
            self.cur_tmp = None
            return False

    # ------------------------------------------------------------ decisions
    def do_duplicate(self, src, origin, folder, rel, kind, same):
        self.c[{"bytes": "dupb", "content": "dupc"}.get(kind, "rej")] += 1
        if self.mode == "move":
            q = self.free_name(os.path.join(self.dest, "_duplicates", origin, *( [folder] if folder else []), rel))
            if self.transfer(src, q):
                self.log(f"DUPLICATE_{kind}", src, q, f"same as: {same}")
            else:
                self.c["err"] += 1
                self.log("ERROR", src, q)
        else:
            self.log(f"DUPLICATE_{kind}", src, "-", f"same as: {same}")

    def do_new(self, src, want, h):
        dst = self.free_name(want)
        if self.transfer(src, dst):
            self.c["new"] += 1
            if dst == want:
                self.log("NEW", src, dst)
            else:
                self.log("NEW_RENAMED", src, dst, "name already used by a different file")
            key = self.META.get(src, "")
            self.HASH[h] = dst
            if key:
                self.KEY.setdefault(key, []).append(dst)
            if self.mode != "dry":
                self.C_STAMP[dst], self.C_HASH[dst], self.C_KEY[dst] = self.stamp(dst), h, key or "-"
        else:
            self.c["err"] += 1
            self.log("ERROR", src, dst)
            warn(f"failed: {src}")

    def do_file(self, f, origin, folder, rel):
        base = os.path.join(self.dest, folder) if folder else self.dest
        h = hash_of(f)
        key = self.META.get(f, "")
        verdict, match = "new", ""
        if h in self.REJECTED:
            verdict, match = "rejected", self.REJECTED[h]
        elif h in self.HASH:
            verdict, match = "bytes", self.HASH[h]
        elif not f.lower().endswith(".json") and key and self.KEY.get(key):
            verdict = "review"
            if self.content:
                sf = self.content_sig(f)
                if sf:
                    unknown = False
                    for c in self.KEY[key]:
                        sc = self.content_sig(c)
                        if not sc:
                            unknown = True
                        elif sc == sf:
                            verdict, match = "content", c
                            break
                    if verdict == "review" and not unknown:
                        verdict = "new"
            if verdict == "review":
                match = self.KEY[key][0]

        if verdict in ("bytes", "content", "rejected"):
            self.do_duplicate(f, origin, folder, rel, verdict, match)
        elif verdict == "review":
            self.c["rev"] += 1
            dst = os.path.join(self.dest, "_to_review", *([folder] if folder else []), rel)
            if self.exists_or_planned(dst) and filecmp.cmp(f, self.real_path(dst), shallow=False):
                self.log("TO_REVIEW_ALREADY_THERE", f, dst, f"similar to: {match}")
            else:
                dst = self.free_name(dst)
                if self.transfer(f, dst):
                    self.log("TO_REVIEW", f, dst, f"similar to: {match}")
                else:
                    self.c["err"] += 1
                    self.log("ERROR", f, dst)
        else:
            self.do_new(f, os.path.join(base, rel), h)

    def progress(self):
        if self.T["done"] % 500 == 0:
            print(f"   {self.T['done']} / {self.total_files} files", flush=True)

    def process_folder(self, n):
        self.HASH, self.KEY, self.META, self.PLANNED, self.SIG = {}, {}, {}, {}, {}
        self.c = dict(new=0, dupb=0, dupc=0, rej=0, rev=0, err=0)
        if not n:
            tgt, depth, tk_dirs, has_manual = self.dest, 1, list(self.batches), False
            info(f"{BLD}(files at the root of the Takeout photos folder){RST}")
        else:
            tgt, depth = os.path.join(self.dest, n), None
            has_manual = n in self.is_manual
            tk_dirs = [os.path.join(b, n) for b in self.batches if os.path.isdir(os.path.join(b, n))]
            info(f"{BLD}{n}{RST}  (Takeout: {self.tk_count[n]}, by hand: "
                 f"{self.man_count[n] if has_manual else 0})")

        # 1) what is already in the archive (cached)
        if os.path.isdir(tgt):
            dfiles = [f for f in walk_files(tgt, maxdepth=depth) if ".partial." not in os.path.basename(f)]
            stamps = [self.stamp(f) for f in dfiles]
            need = [f for f, st in zip(dfiles, stamps) if self.C_STAMP.get(f) != st or not self.C_HASH.get(f)]
            if need:
                print(f"   [CALCULATING] checksums of {len(need)} files already in the archive "
                      "that are not in the cache yet.")
                print("   This can take a while (only the first time): the script is working, please wait.",
                      flush=True)
            for nh, f in enumerate(need, 1):
                self.index_archive_file(f)
                step_progress(nh, len(need))
            if self.need_meta:
                print(f"   [CALCULATING] reading capture date and size of {len(self.need_meta)} archive files "
                      "(exiftool)...", flush=True)
            self.flush_meta()
            for f in dfiles:
                self.HASH[self.C_HASH[f]] = f
                k = self.C_KEY.get(f) or "-"
                if k != "-":
                    self.KEY.setdefault(k, []).append(f)

        # 2) metadata of the source files
        if n:
            print("   [CALCULATING] reading capture date and size of the downloaded files (exiftool)...", flush=True)
            for b in tk_dirs:
                self.META.update(exif_scan(["-r", "--", b]))
            if has_manual:
                self.META.update(exif_scan(["-r", "--", os.path.join(self.src, n)]))

        # 3) Takeout first, archive by archive
        for b in tk_dirs:
            batch = os.path.basename(os.path.dirname(os.path.dirname(b))) if not n else \
                os.path.basename(os.path.dirname(os.path.dirname(os.path.dirname(b))))
            for f in walk_files(b, maxdepth=depth):
                self.T["done"] += 1
                self.do_file(f, batch, n, os.path.relpath(f, b))
                self.progress()

        # 4) then the album downloaded by hand
        if has_manual:
            mdir = os.path.join(self.src, n)
            for f in walk_files(mdir):
                self.T["done"] += 1
                self.do_file(f, "downloaded_albums", n, os.path.relpath(f, mdir))
                self.progress()

        c = self.c
        print(f"   new: {c['new']} | already there: {c['dupb']} (+{c['dupc']} same content) | "
              f"rejected before: {c['rej']} | to review: {c['rev']} | errors: {c['err']}")
        for k in c:
            self.T[k] += c[k]
        self.save_cache()

    # ---------------------------------------------------------- dedupe folders
    @staticmethod
    def dfree(p):
        """First free name for p (name__2.ext, name__3.ext, ...) on disk."""
        if not os.path.lexists(p):
            return p
        d, name = os.path.split(p)
        base, ext = name, ""
        if "." in name:
            b, e = name.rsplit(".", 1)
            if b:
                base, ext = b, "." + e
        i = 2
        while os.path.lexists(os.path.join(d, f"{base}__{i}{ext}")):
            i += 1
        return os.path.join(d, f"{base}__{i}{ext}")

    @staticmethod
    def sidecars_of(f):
        """.json sidecars of a photo, in the same folder (same rules as the bash version)."""
        d, n = os.path.split(f)
        out = []
        cands = [os.path.join(d, n + ".json")]
        try:
            cands += sorted((os.path.join(d, x) for x in os.listdir(d)
                             if x.startswith(n + ".") and x.endswith(".json") and x != n + ".json"), key=bkey)
        except OSError:
            pass
        for c in cands:
            if os.path.isfile(c):
                out.append(c)
        m = SIDECAR_N_RE.match(n)
        if m:                                   # IMG(1).jpg -> IMG.jpg(1).json
            c = os.path.join(d, m.group(1) + m.group(3) + m.group(2) + ".json")
            if os.path.isfile(c):
                out.append(c)
        return out

    def run_dedupe(self):
        """--dedupe-folders link|keep-albums|keep-years (same behaviour as the bash version)."""
        a = self.a
        mode = a.dedupe_folders
        if not os.path.isdir(a.source):
            raise Fatal(f"source folder does not exist: {a.source}")
        src = os.path.realpath(a.source)
        self.dest = os.path.realpath(a.dest or os.path.join(src, "Google_Photos_archive"))
        dest = self.dest
        if not os.path.isdir(dest):
            raise Fatal(f"archive not found: {dest} (use -d)")
        try:
            year_re = re.compile(a.year_folders, re.IGNORECASE)
        except re.error as e:
            raise Fatal(f"invalid --year-folders expression: {e}")

        info(f"Archive: {dest}")
        info({"link": f"Operation: {BLD}link{RST} (identical copies in different folders become hard links)",
              "keep-albums": f"Operation: {BLD}keep-albums{RST} (keep the album copy, set aside the copies "
                             "in the year folders)",
              "keep-years": f"Operation: {BLD}keep-years{RST} (keep the year-folder copy, set aside the copies "
                            "in the albums)"}[mode])
        if not a.apply:
            info(f"Mode: {BLD}DRY RUN{RST} (no file will be touched)")
        else:
            self.lock_dir = os.path.join(os.path.dirname(dest), "." + os.path.basename(dest) + ".lock")
            try:
                os.mkdir(self.lock_dir)
            except FileExistsError:
                path, self.lock_dir = self.lock_dir, None
                raise Fatal(f"another run seems to be in progress (remove {path} if that is not the case)")

        is_year = set()
        if mode != "link":
            years, albums = [], []
            for n in subdirs(dest):
                if n.startswith("_"):
                    continue
                if year_re.search(n):
                    years.append(n)
                    is_year.add(n)
                else:
                    albums.append(n)
            print()
            info(f"Year folders recognised ({len(years)}):")
            for n in years:
                print(f"      {n}")
            info(f"Album folders ({len(albums)}):")
            for n in albums:
                print(f"      {n}")
            if not years:
                raise Fatal("no year folder recognised: use --year-folders REGEX")
            print("   Check these two lists: if a folder is in the wrong one, use --year-folders.")

        self.load_cache()

        # 1) all files of the archive, in byte order (special "_" folders and .json excluded)
        files, info_of, bysize = [], {}, {}
        for dirpath, dirnames, filenames in os.walk(dest):
            if dirpath == dest:
                dirnames[:] = [d for d in dirnames if not d.startswith("_")]
            for fn in filenames:
                p = os.path.join(dirpath, fn)
                if fn.lower().endswith(".json") or ".partial." in fn or os.path.islink(p) or not os.path.isfile(p):
                    continue
                rel = os.path.relpath(p, dest)
                top = rel.split(os.sep, 1)[0] if os.sep in rel else ""
                if mode != "link" and not top:
                    continue
                st = os.stat(p)
                if st.st_size == 0:
                    continue
                files.append(p)
                info_of[p] = (st.st_size, f"{st.st_size}|{int(st.st_mtime)}", (st.st_dev, st.st_ino), top)
                k = (st.st_dev, st.st_size)
                bysize[k] = bysize.get(k, 0) + 1
        files.sort(key=bkey)
        print()
        info(f"Files in the archive (excluding .json and special folders): {len(files)}")

        # 2) hash only files that share their size with another file (cache when possible)
        groups, gkeys = {}, []
        ncand = sum(1 for f in files if bysize[(info_of[f][2][0], info_of[f][0])] > 1)
        info(f"[CALCULATING] comparing the content of {ncand} files that have the same size as another file.")
        print("   This can take several minutes on a large archive: the script is working, please wait.", flush=True)
        nh = 0
        for f in files:
            size, stamp, (dev, _ino), _top = info_of[f]
            if bysize[(dev, size)] < 2:
                continue
            h = self.C_HASH[f] if self.C_STAMP.get(f) == stamp and self.C_HASH.get(f) else hash_of(f)
            k = (dev, size, h)
            if k not in groups:
                groups[k] = []
                gkeys.append(k)
            groups[k].append(f)
            nh += 1
            step_progress(nh, ncand)
        info("[DONE] content comparison completed.")

        # 3) plan
        plan, ngroups, saved, multi, nside = [], 0, 0, 0, 0
        for k in gkeys:
            lst = groups[k]
            if len(lst) < 2:
                continue
            if mode == "link":
                keep, drop = [lst[0]], lst[1:]
            else:
                keep, drop = [], []
                for f in lst:
                    in_year = info_of[f][3] in is_year
                    if (mode == "keep-albums") == in_year:
                        drop.append(f)
                    else:
                        keep.append(f)
                if len({info_of[f][3] for f in keep}) > 1:
                    multi += 1
                if not keep:
                    if len({info_of[f][3] for f in drop}) > 1:
                        multi += 1
                    continue
            if not drop:
                continue
            master = keep[0]
            m_ino = info_of[master][2]
            seen = {info_of[f][2] for f in keep}
            cnt = 0
            for f in drop:
                if mode == "link" and info_of[f][2] == m_ino:
                    continue
                plan.append((master, f))
                cnt += 1
                if info_of[f][2] not in seen:
                    seen.add(info_of[f][2])
                    saved += info_of[f][0]
                if mode != "link":
                    nside += len(self.sidecars_of(f))
            if cnt:
                ngroups += 1

        print()
        info(f"Photos/videos present in more than one folder: {ngroups}")
        if mode == "link":
            info(f"Copies to replace with hard links:     {len(plan)}")
            info(f"Disk space recovered:                  {human(saved)}")
        else:
            info(f"Copies to set aside:                   {len(plan)}  (+ {nside} .json sidecars)")
            info(f"Disk space recovered:                  {human(saved)}  (once you empty _duplicates/folders/)")
            if multi:
                where = "album" if mode == "keep-albums" else "year folder"
                info(f"Still in more than one {where} afterwards: {multi} (use '--dedupe-folders link' for those)")
        if not plan:
            info("Nothing to do.")
            return 0
        if not a.apply:
            print()
            print("  Examples:")
            for master, f in plan[:10]:
                if mode == "link":
                    print(f"    {os.path.relpath(f, dest)}\n      = {os.path.relpath(master, dest)}")
                else:
                    print(f"    set aside: {os.path.relpath(f, dest)}\n      kept in: {os.path.relpath(master, dest)}")
            print()
            info("Dry run completed. Run again adding --apply to do it.")
            return 0

        print()
        if mode == "link":
            print(f"{BLD}Replace {len(plan)} identical copies with hard links?{RST} Type YES (upper case) to continue:",
                  flush=True)
        else:
            print(f"{BLD}Move {len(plan)} copies (and their .json) to _duplicates/folders/?{RST} "
                  "Type YES (upper case) to continue:", flush=True)
        try:
            with open("/dev/tty") as tty:
                answer = tty.readline().strip()
        except OSError:
            answer = sys.stdin.readline().strip()
        if answer != "YES":
            raise Fatal("cancelled, no file was touched")

        os.makedirs(os.path.join(dest, "_log"), exist_ok=True)
        llog = os.path.join(dest, "_log", f"dedupe_{mode}_{datetime.now().strftime('%Y%m%d_%H%M%S')}.tsv")
        done = err = 0
        with open(llog, "w", encoding="utf-8", errors="surrogateescape") as lf:
            lf.write("action\tfile\tdestination\tnote\n")
            for i, (master, f) in enumerate(plan, 1):
                if not (os.path.isfile(master) and os.path.isfile(f) and filecmp.cmp(master, f, shallow=False)):
                    err += 1
                    lf.write(f"ERROR\t{f}\t{master}\tkept copy missing or different, skipped\n")
                    continue
                if mode == "link":
                    tmp = os.path.join(os.path.dirname(f), f".link.{os.getpid()}.tmp")
                    self.cur_tmp = tmp
                    try:
                        os.link(master, tmp)
                    except OSError:
                        err += 1
                        lf.write(f"ERROR\t{f}\t{master}\thard link failed\n")
                        if done == 0:
                            raise Fatal(f"cannot create hard links in {dest} "
                                        "(filesystem without hard-link support?). Nothing was changed.")
                        continue
                    try:
                        os.replace(tmp, f)
                        ok = os.stat(f).st_ino == os.stat(master).st_ino
                    except OSError:
                        ok = False
                    if ok:
                        done += 1
                        lf.write(f"LINKED\t{f}\t{master}\t\n")
                        if self.C_HASH.get(f):
                            self.C_STAMP[f] = self.stamp(master)
                    else:
                        if os.path.exists(tmp):
                            os.remove(tmp)
                        err += 1
                        lf.write(f"ERROR\t{f}\t{master}\trename failed\n")
                    self.cur_tmp = None
                else:
                    scs = self.sidecars_of(f)
                    q = self.dfree(os.path.join(dest, "_duplicates", "folders", os.path.relpath(f, dest)))
                    try:
                        os.makedirs(os.path.dirname(q), exist_ok=True)
                        if os.path.lexists(q):
                            raise OSError("destination exists")
                        os.rename(f, q)
                        ok = os.path.exists(q) and not os.path.exists(f)
                    except OSError:
                        ok = False
                    if not ok:
                        err += 1
                        lf.write(f"ERROR\t{f}\t{q}\tmove failed\n")
                        continue
                    done += 1
                    lf.write(f"SET_ASIDE\t{f}\t{q}\tkept in: {master}\n")
                    for sc in scs:
                        qs = self.dfree(os.path.join(dest, "_duplicates", "folders", os.path.relpath(sc, dest)))
                        try:
                            os.rename(sc, qs)
                            lf.write(f"SIDECAR\t{sc}\t{qs}\t\n")
                        except OSError:
                            err += 1
                            lf.write(f"ERROR\t{sc}\t{qs}\tsidecar not moved\n")
                if i % 500 == 0:
                    print(f"   {i} / {len(plan)}", flush=True)

        if os.path.isfile(self.cache_file):     # keep the cache in step (only entries it already had)
            self.mode = "dedupe"
            self.save_cache()

        print()
        print(f"{BLD}================ SUMMARY ================{RST}")
        if mode == "link":
            print(f"  Copies replaced with hard links:   {done}")
            print(f"  Disk space recovered:              about {human(saved)}")
        else:
            print(f"  Copies set aside:                  {done}")
            print(f"  Disk space recoverable:            about {human(saved)}")
            print(f"  They are in {dest}/_duplicates/folders/: check them, then delete that folder to free the space.")
        print(f"  Errors:                            {err}")
        print(f"  Log: {llog}")
        print()
        if err:
            warn("some files were not processed (see ERROR in the log); they are untouched.")
            return 1
        info("Done. Run --dedupe-folders again after each update of the archive.")
        return 0

    # ------------------------------------------------------------------ main
    def run(self):
        self.setup()
        self.lock()
        self.inventory()
        self.confirm()
        self.open_log()
        self.load_cache()

        rej_dir = os.path.join(self.dest, "_rejected")
        if os.path.isdir(rej_dir):
            for f in walk_files(rej_dir):
                if ".partial." in os.path.basename(f):
                    continue
                self.index_archive_file(f)
                self.REJECTED[self.C_HASH[f]] = f
            self.need_meta = []

        print()
        for n in self.folders:
            self.process_folder(n)
        if self.root_files:
            self.process_folder("")
        self.logf.close()
        return self.summary()

    def summary(self):
        T = self.T
        print()
        print(f"{BLD}================ SUMMARY ================{RST}")
        print(f"  Files examined:                    {T['done']}")
        print(f"  New, added to the archive:         {T['new']}")
        print(f"  Already there (identical):         {T['dupb']}")
        print(f"  Already there (same content):      {T['dupc']}   (different metadata or name)")
        print(f"  Rejected by you before:            {T['rej']}")
        print(f"  To review by hand:                 {T['rev']}")
        print(f"  Errors:                            {T['err']}")
        print(f"  Log: {self.log_path}")
        if T["new"] + T["dupb"] + T["dupc"] + T["rej"] + T["rev"] + T["err"] != T["done"]:
            raise Fatal("counts do not add up: check the log")

        if self.mode != "dry" and T["new"] > 0:
            print()
            print("  Folders that received new files:")
            counts = {}
            with open(self.log_path, encoding="utf-8", errors="surrogateescape") as fh:
                next(fh)
                for line in fh:
                    p = line.split("\t")
                    if p[0].startswith("NEW"):
                        rel = os.path.relpath(os.path.dirname(p[2]), self.dest)
                        counts[rel] = counts.get(rel, 0) + 1
            for k in sorted(counts, key=bkey):
                print(f"    {counts[k]:>7}  {k}")

        print()
        if T["err"]:
            warn("there were errors: do NOT delete your downloads. Search for ERROR in the log.")
            return 1
        if T["rev"]:
            info(f"Doubtful cases in {self.dest}/_to_review: move the good ones into their album, "
                 f"the others into {self.dest}/_rejected.")
        info({"dry": "Dry run completed. Check the log, then run again with --copy.",
              "copy": "Copy completed and verified. Downloads are untouched: "
                      "delete them only after checking the archive.",
              "move": f"Move completed. Duplicates are in {self.dest}/_duplicates: "
                      "delete them only after checking."}[self.mode])
        return 0


def parse_args(argv=None):
    p = argparse.ArgumentParser(
        description="Build and update a clean local archive of Google Photos from Google Takeout "
                    "and albums downloaded by hand (e.g. shared albums), with content-based "
                    "duplicate detection. Without --copy or --move it runs as a DRY RUN.",
        epilog="Examples:\n"
               "  %(prog)s -s ~/Downloads/gphotos -d ~/Pictures/GooglePhotos            # dry run\n"
               "  %(prog)s -s ~/Downloads/gphotos -d ~/Pictures/GooglePhotos --copy\n"
               "  %(prog)s -s ~/Downloads/backup_2027 -d ~/Pictures/GooglePhotos --copy # update\n"
               "  %(prog)s -d ~/Pictures/GooglePhotos --dedupe-folders link         # dry run\n"
               "  %(prog)s -d ~/Pictures/GooglePhotos --dedupe-folders link --apply",
        formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("-s", dest="source", default=".", metavar="DIR",
                   help="folder containing the takeout-* archives and/or the albums downloaded by hand (default: .)")
    p.add_argument("-d", dest="dest", default="", metavar="DIR",
                   help="archive to create or update (default: <source>/Google_Photos_archive)")
    p.add_argument("-a", dest="only", action="append", default=[], metavar="NAME",
                   help="only process this folder/album (repeatable)")
    g = p.add_mutually_exclusive_group()
    g.add_argument("--copy", dest="mode", action="store_const", const="copy",
                   help="copy: downloads are left untouched (RECOMMENDED)")
    g.add_argument("--move", dest="mode", action="store_const", const="move",
                   help="move: duplicates go to <archive>/_duplicates/")
    p.add_argument("--skip-trash", action="store_true", help="ignore the Takeout trash folder")
    p.add_argument("--no-content", action="store_true",
                   help="do not compare photo/video content (faster, more doubtful cases)")
    p.add_argument("--takeout-name", default="", metavar="NAME",
                   help='name of the photos folder inside Takeout/, if not auto-detected (e.g. "Google Photos")')
    p.add_argument("--dedupe-folders", choices=("link", "keep-albums", "keep-years"), metavar="MODE",
                   help="separate operation on an existing archive (-d), for photos stored in more than one "
                        "folder (e.g. an album and \"Photos from <year>\"). link: identical copies become hard "
                        "links; keep-albums: set aside the copies in the year folders; keep-years: set aside the "
                        "copies in the albums. Copies set aside go to <archive>/_duplicates/folders/. "
                        "Dry run unless --apply is given")
    p.add_argument("--apply", action="store_true", help="execute --dedupe-folders for real")
    p.add_argument("--year-folders", default=DEFAULT_YEAR_RE, metavar="REGEX",
                   help="regular expression (case-insensitive) recognising the year folders, "
                        "if the default one does not match yours")
    a = p.parse_args(argv)
    a.mode = a.mode or "dry"
    if a.apply and not a.dedupe_folders:
        p.error("--apply is only used together with --dedupe-folders")
    if a.dedupe_folders and a.mode != "dry":
        p.error("--dedupe-folders cannot be combined with --copy or --move")
    return a


def main(argv=None):
    if sys.version_info < (3, 8):
        print("Python >= 3.8 is required", file=sys.stderr)
        return 1
    args = parse_args(argv)
    org = Organizer(args)
    try:
        return org.run_dedupe() if args.dedupe_folders else org.run()
    except Fatal as e:
        print(f"{RED}ERROR:{RST} {e}", file=sys.stderr)
        return 1
    except KeyboardInterrupt:
        print(f"\n{RED}ERROR:{RST} interrupted. Run the script again to resume.", file=sys.stderr)
        return 1
    finally:
        org.cleanup()


if __name__ == "__main__":
    sys.exit(main())
