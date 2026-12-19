# Google Photos Takeout Organizer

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

---

## The problem

Backing up Google Photos to a local disk looks simple, but it is not.

### 1. Takeout splits everything into many archives

A Google Takeout export of Google Photos comes as many zip files
(`takeout-20261219T103612Z-1-001.zip`, `…-002.zip`, …). The same folder is
spread across all of them:

```
takeout-…-001/Takeout/Google Photos/Photos from 2018/   ← part of 2018
takeout-…-002/Takeout/Google Photos/Photos from 2018/   ← another part of 2018
takeout-…-003/Takeout/Google Photos/Photos from 2018/   ← …
```

You have to merge them, and some files appear in more than one archive.
Different photos can also have the **same file name** (e.g. `IMG_0001.jpg` from
two different phones), so merging by name alone can silently overwrite photos.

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
  "Save" icon in the shared album).

If you download the albums by hand, they also contain **your own** photos,
which you already have from Takeout. Those copies usually have different file
names and no `.json` sidecar, and sometimes slightly different metadata.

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

A photo can be both in `Photos from 2019/` and in `Paris 2019/`. That is
intentional and matches the way Takeout lays out folders: an album stays
complete.

### Special folders in the archive

| Folder | Content |
|---|---|
| `_to_review/` | Doubtful cases (rule 4). Check them by hand: move the ones to keep into their album and the others into `_rejected/`. |
| `_rejected/` | Files you do not want. Future runs recognise them by content and **never propose them again**. |
| `_duplicates/` | Only with `--move`: duplicates are set aside here, never deleted. |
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

## Requirements

Tested on Ubuntu 24.04.

| Tool | Needed for | Debian/Ubuntu package |
|---|---|---|
| bash ≥ 4, GNU coreutils/findutils | bash version | (preinstalled) |
| Python ≥ 3.8 | Python version | (preinstalled) |
| **exiftool** | capture date and dimensions (**required**) | `libimage-exiftool-perl` |
| **ImageMagick** | photo content comparison | `imagemagick` |
| **ffmpeg** | video content comparison | `ffmpeg` |
| libheif | HEIC/HEIF photos (iPhone) | `libheif-examples` |

```bash
sudo apt install libimage-exiftool-perl imagemagick ffmpeg libheif-examples
```

ImageMagick and ffmpeg are optional. Without them the scripts still work, but
more files end up in `_to_review/`.

The bash script relies on GNU tools (`find -printf`, `stat -c`, `realpath -m`)
and does not run on macOS out of the box. The Python version should work on
macOS (`brew install exiftool imagemagick ffmpeg`), but it has not been tested
there.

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
automatically; for any other name use `--takeout-name`.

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

### 2. Dry run

```bash
./google_photos_organizer.sh -s ~/Downloads/gphotos -d ~/Pictures/GooglePhotos
# or
python3 google_photos_organizer.py -s ~/Downloads/gphotos -d ~/Pictures/GooglePhotos
```

Nothing is touched. The script shows a table of the folders it found and how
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
`--move`, `--no-content`, cancelled prompt. It also checks that bash and
Python produce identical archives, logs and caches.

```bash
sudo apt install libimage-exiftool-perl imagemagick ffmpeg
tests/run_tests.sh
```

---

## License

[MIT](LICENSE)
