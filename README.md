# Google Photos Organizer

Turn a messy **Google Takeout** export of Google Photos, plus the **shared albums**
you downloaded by hand, into one clean local archive: one folder per album, no
duplicates, nothing lost. Run it again months or years later with a new backup
and it only adds what is missing.

Two equivalent implementations are provided:

| File | Language | Notes |
|---|---|---|
| `google_photos_organizer.sh` | Bash | Linux (GNU coreutils/findutils) |
| `google_photos_organizer.py` | Python ≥ 3.8 | standard library only |

They produce the same result and share the same cache and folder layout, so you
can switch between them on the same archive.

## Quick start

On Linux (Debian/Ubuntu). For Windows and macOS see [Operating systems](#operating-systems).

```bash
# 1. install the tools and get the script
sudo apt install libimage-exiftool-perl imagemagick ffmpeg
git clone https://github.com/mtvz42/google-photos-organizer
cd google-photos-organizer

# 2. put the extracted takeout-* folders and the albums downloaded by hand
#    in one folder, e.g. ~/Downloads/gphotos (see "Get the files" below)

# 3. dry run: shows what would happen, changes nothing
./google_photos_organizer.sh -s ~/Downloads/gphotos -d ~/Pictures/GooglePhotos

# 4. build the archive (asks you to type YES)
./google_photos_organizer.sh -s ~/Downloads/gphotos -d ~/Pictures/GooglePhotos --copy
```

To update the archive later, run step 4 again with a new download as `-s`:
only the missing files are added. The Python version takes the same options
(`python3 google_photos_organizer.py ...`). Full details in [Usage](#usage).

---

## The problem

Backing up Google Photos to a local disk looks simple, but it is not.

> **What is Google Takeout?**
> [Google Takeout](https://takeout.google.com) is Google's official service
> for downloading a copy of the data stored in your Google account (Photos,
> Drive, Gmail, …). You choose which products to export, and Google prepares
> the export in the background, which can take hours or days for a large photo
> library. When it is ready you get a download link. The export is split into
> several compressed archives (`.zip` or `.tgz`) of a maximum size you choose.
> For Google Photos, each archive contains photos and videos in their uploaded
> quality, plus a `.json` file of metadata for each item.

### 1. Takeout splits everything into many archives

A Google Takeout export of Google Photos comes as many zip files
(`takeout-20261219T103612Z-1-001.zip`, `…-002.zip`, …). The same folder is
spread across all of them:

```
takeout-…-001/Takeout/Google Photos/Photos from 2018/   ← part of 2018
takeout-…-002/Takeout/Google Photos/Photos from 2018/   ← another part of 2018
takeout-…-003/Takeout/Google Photos/Photos from 2018/   ← …
```

You have to merge them back together. Different photos can also have the
**same file name** (e.g. `IMG_0001.jpg` from two different phones), so merging
by name alone can silently overwrite photos.

Every photo also comes with a `.json` sidecar holding its metadata (date,
location, description…), and the photos in an album also appear in the
`Photos from <year>` folders.

### 2. Shared albums are not (fully) in Takeout

Takeout only exports the photos that are in **your** library. In an album
shared with you, the photos added by other people are missing. Your options
are:

- download each shared album by hand from photos.google.com
  (album → ⋮ → *Download all*); or
- add the other people's photos to your library before exporting (the cloud
  "Save" icon in the shared album). Only the photos added by other people are
  copied into your library, because your own photos are already there. This is
  **not recommended**: these copies count against the storage quota of your
  Google account and mix into your main library.

If you download the albums by hand, they also contain **your own** photos,
which you already have from Takeout. These copies may have the same file name
as in Takeout or a different one, they have no `.json` sidecar, and their
metadata can differ. Either way they must not end up in the archive twice, so
the script compares their content instead of relying on names.

### 3. File names are not reliable

Each phone brand names its files differently (`IMG_20190301_101010.jpg`,
`PXL_20190301_101010123.jpg`, `DSC_0001.JPG`, `IMG-20190301-WA0001.jpg`…). The
same photo can have a different name in Takeout, in a manual download and in
next year's Takeout. Google may also rename `.json` sidecars between exports
(e.g. `photo.jpg.json` → `photo.jpg.supplemental-metadata.json`).

### 4. Backups are not one-off

A year later you export again. The new export contains everything again, plus
the new photos. You want to add only the new files to your archive, without
duplicating the old ones and without bringing back the files you already
decided to throw away.

---

## What the script does

```
source folder (-s)                                 archive (-d)
├── takeout-…-001/Takeout/Google Photos/           ├── Paris 2019/
│   ├── Paris 2019/          ─┐                    ├── Photos from 2018/
│   └── Photos from 2018/     │  merge + dedupe    ├── Photos from 2019/
├── takeout-…-002/Takeout/…   ├──────────────────► ├── Lisbon 2025/
├── Paris 2019/   (by hand)   │                    ├── _to_review/
└── Lisbon 2025/ (by hand) ─┘                    ├── _rejected/
                                                   ├── _index/  _log/
```

For every folder name (`Paris 2019`, `Photos from 2018`, …) it takes that
folder from **all** Takeout archives and, if present, the album with the same
name downloaded by hand. It merges them into `<archive>/<folder name>/`.
Takeout files are processed first, so when a photo exists in both places the
Takeout copy, which has its `.json`, is the one kept.

### Duplicate detection, by content and not by name

Duplicates are looked for **inside the same destination folder**:

| # | Check | Result |
|---|---|---|
| 1 | Identical SHA-256 hash of the file | **duplicate**, skipped |
| 2 | Same capture date + same dimensions **and** same content: pixels for photos (ImageMagick), video stream for videos (ffmpeg). Metadata, container and name are ignored | **duplicate**, skipped |
| 3 | Same date + dimensions, but different content (e.g. burst shots) | different file, **kept** |
| 4 | Same date + dimensions, content cannot be compared (missing tool, unsupported format, re-encoded by Google) | goes to `_to_review/` for you to decide |
| – | Same name, different content | both kept, the second becomes `name__2.jpg` |

For `.json` sidecars, the `imageViews` counter is ignored, because it changes
between two exports of the same photo.

### The same photo in several folders

The same photo is often found in more than one folder of the archive, for
example in `Paris 2019/` and in `Photos from 2019/`. This is intentional:

- **Takeout does the same.** Google exports every photo into the folder of its
  year *and* into the folder of every album it belongs to. A photo that is in
  three albums appears four times in the export. The script keeps that layout.
- **Shared albums add copies too.** Your own photos in an album you downloaded
  by hand are also in the year folder that comes from Takeout.
- **Duplicates are only looked for inside the same folder.** If a photo were
  removed from `Paris 2019/` because it is already in `Photos from 2019/`, the
  album would no longer be complete. Deciding which copy to drop would also
  mean deleting something, and the script never does that on its own.

The downside is disk space: a photo that is in an album is stored two or more
times. You can choose what to do about it with `--dedupe-folders`
([step 6](#6-optional-photos-in-more-than-one-folder)):

| Choice | Option | Albums | Year folders | Disk space |
|---|---|---|---|---|
| Leave everything as it is | *(default)* | complete | complete | used once per copy |
| Hard links | `--dedupe-folders link` | complete | complete | used **once** |
| Keep only the album copy | `--dedupe-folders keep-albums` | complete | photos that are in an album are removed | used once\* |
| Keep only the year-folder copy | `--dedupe-folders keep-years` | your own photos are removed (photos of other people stay) | complete | used once\* |

\* Once you delete `_duplicates/folders/`, where the removed copies are set
aside. A photo that is in two or more albums keeps one copy per album: use
`link` for those.

### Special folders in the archive

| Folder | Content |
|---|---|
| `_to_review/` | Doubtful cases (rule 4). Check them by hand: move the ones to keep into their album and the others into `_rejected/`. |
| `_rejected/` | Files you do not want. Future runs recognise them by content and **never propose them again**. |
| `_duplicates/` | Duplicates set aside, never deleted: by `--move`, and by `--dedupe-folders keep-albums/keep-years` (in `_duplicates/folders/`). |
| `_index/` | Hash cache (`cache.tsv`). Makes updates fast. Safe to delete: it is rebuilt. |
| `_log/` | One TSV log per run, listing every decision. |

### Safety first

Photos are precious, so the scripts are deliberately conservative:

- **Dry run by default.** Nothing changes unless you pass `--copy` or `--move`,
  and even then you have to type `YES` to confirm.
- **Nothing in the archive is ever deleted or overwritten.**
- **Copies are verified.** Each file is copied to a temporary file, compared
  byte by byte with the original, and only then given its final name.
- **`--copy` leaves your downloads untouched.** You delete them yourself once
  you are happy with the result.
- **`--move` never deletes either.** Duplicates are moved to `_duplicates/`.
- **Other checks:** free disk space, a lock against two runs on the same
  archive, an exact count check at the end, and a full TSV log of every
  decision.
- **Resumable.** If a run is interrupted, run it again: what is already done is
  skipped.

---

## How is this different from other tools

Several good tools already work on Google Takeout exports. They mostly solve
a different problem, so pick the one that matches what you want to do:

| You want to… | Look at |
|---|---|
| Write the dates, GPS and descriptions from the `.json` files into the photos' EXIF | [GooglePhotosTakeoutHelper Neo](https://github.com/Xentraxx/GooglePhotosTakeoutHelper_Neo), [gophix](https://github.com/alexdachin/gophix), [google-photos-exif](https://github.com/NeoHBz/google-photos-exif) |
| Move your library into a self-hosted [Immich](https://immich.app) server | [immich-go](https://github.com/simulot/immich-go) |
| Keep a plain local archive of your albums, and add to it over the years | **this project** |

What this project does that the others are not built for:

- **Shared albums downloaded by hand.** Takeout leaves out the photos other
  people added to albums shared with you. This script merges those downloads
  with the Takeout export and recognises your own photos in them, even with a
  different name or metadata.
- **Incremental updates of the same archive.** Each new Takeout is merged into
  the existing archive: only missing files are added, and files you moved to
  `_rejected/` are never proposed again.
- **Nothing is ever deleted or rewritten.** Your original files are copied
  byte for byte; duplicates and doubtful cases are set aside for you to check,
  and every run starts as a dry run.
- **Plain folders, no special software.** The result is one folder per album,
  readable by any file manager or photo viewer, with the `.json` sidecars kept
  next to the photos.

What it does **not** do: it does not write the `.json` metadata into the
photos (see [Limitations](#limitations)). If you need that, run one of the
tools above on a copy of the archive, so that the archive itself keeps the
files exactly as Google exported them.

---

## Requirements

| Tool | Needed for | Debian/Ubuntu package |
|---|---|---|
| bash ≥ 4, GNU coreutils/findutils | bash version | (preinstalled) |
| Python ≥ 3.8 | Python version only | (preinstalled) |
| **exiftool** | capture date and dimensions (**required**) | `libimage-exiftool-perl` |
| **ImageMagick** | photo content comparison | `imagemagick` |
| **ffmpeg** | video content comparison | `ffmpeg` |
| libheif | HEIC/HEIF photos (iPhone) | `libheif-examples` |

```bash
sudo apt install libimage-exiftool-perl imagemagick ffmpeg libheif-examples
```

ImageMagick and ffmpeg are optional. Without them the scripts still work, but
more files end up in `_to_review/`. Python is only needed for the Python
version; the bash version does not use it.

### Operating systems

| System | Bash version | Python version |
|---|---|---|
| **Linux** | ✅ tested on Ubuntu 24.04 | ✅ tested on Ubuntu 24.04 |
| **Windows** | ✅ via WSL (recommended, see below) | ⚠️ should work natively, untested |
| **macOS** | ❌ needs GNU tools (`find -printf`, `stat -c`, `realpath -m`) | ⚠️ should work, untested |

**Windows (recommended): WSL.** Install the *Windows Subsystem for Linux*
(`wsl --install` in an administrator PowerShell, then reboot). This gives you
an Ubuntu terminal where you follow the Linux instructions above and run
either script. Your Windows drives are under `/mnt/c`, `/mnt/d`…, for example
`-s /mnt/c/Users/<you>/Downloads/gphotos`.

**Windows without WSL (Python version only, untested).** You need:

- Python ≥ 3.8;
- exiftool, ImageMagick and ffmpeg installed and available in `PATH`. When
  installing ImageMagick, tick *Install legacy utilities (e.g. convert)*: the
  script calls `identify`.

Then run `python google_photos_organizer.py -s C:\Users\<you>\Downloads\gphotos ...`
from a Command Prompt or PowerShell.

**macOS (Python version, untested).** `brew install exiftool imagemagick ffmpeg`,
then use `python3 google_photos_organizer.py`.

---

## Usage

### 1. Get the files

**Takeout.** On takeout.google.com select only *Google Photos* and download
all the zip files. Extract each zip into a folder with the same name:

```bash
mkdir ~/Downloads/gphotos && cd ~/Downloads/gphotos
# move the takeout-*.zip files here, then:
for z in takeout-*.zip; do unzip -q "$z" -d "${z%.zip}"; done
```

You get `takeout-…-001/Takeout/Google Photos/…`, `takeout-…-002/…`, and so on.
The name of the `Google Photos` folder depends on the language of your Google
account (`Google Foto`, `Google Fotos`…). The common names are recognised
automatically; for any other name use `--takeout-name` (see [Options](#options)
below).

On Windows, extract the zip files with the file manager into folders with the
same names.

**Shared albums.** Download each album from photos.google.com
(⋮ → *Download all*) and extract it into the **same source folder**, in a
folder named **exactly** like the album:

```
~/Downloads/gphotos/
├── takeout-…-001/
├── takeout-…-002/
├── Paris 2019/          ← album downloaded by hand
└── Lisbon 2025/       ← album downloaded by hand
```

Every folder in the source that is not `takeout-*` (and does not start with `_`
or `.`) is treated as an album downloaded by hand.

### 2. Dry run (simulation)

First run the script **without** `--copy` or `--move`. This is a simulation:
the script analyses everything and reports what it *would* do, but it does not
create, copy, move or delete any file.

```bash
./google_photos_organizer.sh -s ~/Downloads/gphotos -d ~/Pictures/GooglePhotos
# or
python3 google_photos_organizer.py -s ~/Downloads/gphotos -d ~/Pictures/GooglePhotos
```

The script shows a table of the folders it found and how
many files came from Takeout and from your manual downloads. It also warns
about folder names that are almost identical to another one (`Pari 2019` vs
`Paris 2019`): this usually means a typo or an album renamed on Google, so
rename the folder before going on. All decisions are written to
`dry_run_<timestamp>.tsv` in the source folder.

### 3. Build the archive

```bash
./google_photos_organizer.sh -s ~/Downloads/gphotos -d ~/Pictures/GooglePhotos --copy
```

Type `YES` to confirm. At the end you get a summary with per-folder counts.

#### Shortcut: run it from inside the source folder

`-s` defaults to the current folder and `-d` defaults to a
`Google_Photos_archive` folder inside it. If you put the script in the folder
that contains the `takeout-*` folders and the albums, you can run it without
options:

```bash
cd ~/Downloads/gphotos
./google_photos_organizer.sh            # dry run
./google_photos_organizer.sh --copy     # creates ~/Downloads/gphotos/Google_Photos_archive/
```

The archive folder is recognised and never treated as an album. For updates it
is still better to keep the archive in a permanent location and use `-d`.

### 4. Review the doubtful cases

Open `~/Pictures/GooglePhotos/_to_review/`. The `note` column of the log says
which archived file each one looks like. For each file:

- if you want to keep it, move it into its album;
- if you do not, move it into `_rejected/` (or delete it, but then it may come
  back with the next backup).

### 5. Update later

Months later, download a new Takeout and/or the shared albums again, into a
**new** source folder, and point the script at the same archive:

```bash
./google_photos_organizer.sh -s ~/Downloads/gphotos_2027 -d ~/Pictures/GooglePhotos --copy
```

Only files the archive does not have yet are added. Photos you deleted from
Google in the meantime stay in your archive. The hash cache makes this fast
even for large archives, because only new or modified files are read.

### 6. Optional: photos in more than one folder

As explained in [The same photo in several folders](#the-same-photo-in-several-folders),
a photo that belongs to an album is stored more than once. By default nothing
is done about it. If you prefer, `--dedupe-folders` is a separate operation on
an existing archive with three modes:

```bash
# dry run: shows what would change and how much disk space is recovered
./google_photos_organizer.sh -d ~/Pictures/GooglePhotos --dedupe-folders link
./google_photos_organizer.sh -d ~/Pictures/GooglePhotos --dedupe-folders keep-albums
./google_photos_organizer.sh -d ~/Pictures/GooglePhotos --dedupe-folders keep-years
# do it: add --apply (asks you to type YES)
./google_photos_organizer.sh -d ~/Pictures/GooglePhotos --dedupe-folders link --apply
```

**Common rules for the three modes**

- Only files that are **identical byte by byte** are considered. Before each
  change, the script checks again that the copy being kept exists and is
  identical.
- `.json` files and the special `_` folders are never handled on their own.
- Run it again after each update of the archive, because new files arrive as
  normal copies.
- Every change is listed in `_log/dedupe_<mode>_<timestamp>.tsv`.

#### `link`: hard links

The identical copies are replaced with **hard links**: the file keeps
appearing in every folder, but its data is stored on disk only once. Albums and
year folders both stay complete.

- The first copy (in alphabetical order of the path) is kept. The others are
  replaced by a link to it in a single atomic step: the link is created under
  a temporary name and then renamed over the copy, so no file is missing even
  for a moment.
- If the disk does not support hard links (e.g. FAT32/exFAT, common on
  external drives), the script stops at the first attempt and changes nothing.

Good to know about hard links:

- **Deleting** a photo from one folder does not delete it from the others. The
  disk space is freed only when the last copy is deleted.
- **Editing** a file in place (e.g. rotating it with a program that overwrites
  the original) changes it in every folder, because it is the same file.
- **Copying the archive** to another disk: use a tool that preserves hard
  links, such as `rsync -aH` or `cp -a`. Otherwise every link becomes a full
  copy again on the destination disk. The same applies to many backup and
  cloud-sync programs.

#### `keep-albums` and `keep-years`: keep a single copy

Only one copy is kept and the others are **set aside**. They are moved, together
with their `.json` sidecar, to `_duplicates/folders/<original path>`. Nothing
is deleted: the disk space is freed when you delete `_duplicates/folders/`
yourself, after checking it.

- **`keep-albums`** keeps the photo in its album and sets aside the copy in
  `Photos from <year>`. Year folders then contain only the photos that are in
  no album.
- **`keep-years`** keeps the photo in `Photos from <year>` and sets aside the
  copies in the albums. Albums then contain only the photos that are not in a
  year folder, which in practice are the photos added by other people to
  shared albums.
- A photo that is in two or more albums and in no year folder (or the other
  way round) is not touched. The dry run tells you how many there are; you can
  run `--dedupe-folders link` afterwards for those.

The script needs to tell year folders from albums. It recognises the names
Takeout uses in several languages (`Photos from 2019`, `Foto da 2019`,
`Fotos de 2019`, `Fotos von 2019`, `Photos de 2019`, …), so an album called
`London 2025` is not mistaken for one. **The dry run prints the two lists**:
check them before using `--apply`. If your year folders have different names,
pass a regular expression with `--year-folders`, for example
`--year-folders '^Bilder aus (19|20)[0-9]{2}$'` (case-insensitive).

Note: the normal run does not remember this choice. If a new Takeout contains
again a copy that you had set aside, it is added again: run the same
`--dedupe-folders` mode after each update.

### Options

| Option | Meaning |
|---|---|
| `-s DIR` | Source folder with the `takeout-*` folders and/or the albums downloaded by hand (default: `.`) |
| `-d DIR` | Archive to create or update (default: `<source>/Google_Photos_archive`) |
| `-a NAME` | Only process this folder/album (repeatable) |
| `--copy` | Copy files; downloads are left untouched (**recommended**) |
| `--move` | Move files instead of copying (saves disk space); duplicates go to `_duplicates/` |
| `--skip-trash` | Ignore the Takeout trash folder (`Trash`, `Cestino`, `Papelera`…) |
| `--no-content` | Do not compare photo/video content (faster, more files in `_to_review/`) |
| `--takeout-name NAME` | Name of the photos folder inside `Takeout/` if it is not detected |
| `--dedupe-folders MODE` | Separate operation on the archive (`-d`) for photos stored in more than one folder: `link`, `keep-albums` or `keep-years` ([step 6](#6-optional-photos-in-more-than-one-folder)). Dry run unless `--apply` is given |
| `--apply` | Execute `--dedupe-folders` for real |
| `--year-folders REGEX` | Regular expression (case-insensitive) recognising the year folders, if the default one does not match yours |
| `-h`, `--help` | Help |

### Log format

Each run writes a TSV file with the columns `action`, `source`, `destination`,
`note`:

| Action | Meaning |
|---|---|
| `NEW` | Added to the archive |
| `NEW_RENAMED` | Added with a `__N` suffix (the name was taken by a different file) |
| `DUPLICATE_bytes` | Identical to an archived file |
| `DUPLICATE_content` | Same photo/video as an archived file, different metadata or name |
| `DUPLICATE_rejected` | Identical to a file in `_rejected/` |
| `TO_REVIEW` / `TO_REVIEW_ALREADY_THERE` | Doubtful case, copied to `_to_review/` |
| `ERROR` | Something went wrong; the source file is left where it was |

`--dedupe-folders MODE --apply` writes `_log/dedupe_<mode>_<timestamp>.tsv`
with the columns `action`, `file`, `destination`, `note`. The actions are
`LINKED` (hard link created), `SET_ASIDE` (copy moved to
`_duplicates/folders/`), `SIDECAR` (its `.json` moved with it) and `ERROR`
(file left untouched).

---

## Limitations

- **Re-encoded files.** If Google re-encoded a file (e.g. the "Storage saver"
  quality), its pixels or video stream really are different. In that case it
  cannot be recognised as the same photo and ends up in `_to_review/`.
- **Metadata is not written into the files.** The `.json` sidecars are kept
  next to the photos, but dates and locations are not written back into the
  EXIF data. Use a dedicated tool for that if you need it.
- **Sidecars of renamed files.** When a photo gets a `__N` suffix, its sidecar
  is renamed independently and is no longer paired with it automatically.
- **ImageMagick limits.** The default security policy of ImageMagick can refuse
  very large images. Those files fall back to `_to_review/`.
- **Free-space estimate.** The free-space check is an upper estimate, because
  the duplicates are not copied.

---

## Tests

`tests/run_tests.sh` builds fake Takeout archives and shared albums with real
JPEG photos and MP4 videos. It runs **both** implementations and checks the
expected results: first backup, re-run, update one year later, `_rejected/`,
`--move`, `--no-content`, `--dedupe-folders` (all three modes), cancelled
prompt. It also
checks that bash and Python produce identical archives, logs and caches.

```bash
sudo apt install libimage-exiftool-perl imagemagick ffmpeg
tests/run_tests.sh
```

---

## Contributing

Contributions are welcome! If you find a bug, have an idea or want to improve
the code or the documentation, open an
[issue](https://github.com/mtvz42/google-photos-organizer/issues) or a
[pull request](https://github.com/mtvz42/google-photos-organizer/pulls).

Reports about other languages, operating systems or Takeout layouts are
especially useful. If you change the scripts, please keep the bash and Python
versions in sync and run `tests/run_tests.sh` before submitting.

---

## Disclaimer

This guide and the scripts are valid as of **December 2026**. They are based on
how Google Photos and Google Takeout work at that date: the folder layout of
the export, the `.json` sidecars, folder names, and what shared albums
include. Google may change any of this without notice. If it does, the scripts
may no longer work as described. Always start with a dry run and check the
result before deleting your downloads.

The scripts are provided "as is", without warranty of any kind (see the
[license](LICENSE)). Keep your original downloads until you have verified your
archive.

---

## License

[MIT](LICENSE)

---

*Developed with the help of [Claude](https://claude.ai) (Anthropic).*
