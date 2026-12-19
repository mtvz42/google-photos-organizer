#!/usr/bin/env bash
# =============================================================================
#  google_photos_organizer.sh
#
#  Builds, and later UPDATES, a clean local archive of Google Photos by merging:
#    A) Google Takeout archives     takeout-*/Takeout/Google Photos/<Folder>/...
#    B) albums downloaded by hand   <Album>/...   (e.g. albums shared with you)
#  into a single archive:           <archive>/<Folder or Album>/...
#
#  First run:  the archive does not exist and is created.
#  Updates:    download a new Takeout / new albums into any folder and run the
#              script again with -d <archive>: only files the archive does not
#              have yet are added. Nothing already in the archive is touched.
#
#  For each folder, Takeout files (originals + .json metadata) are processed
#  FIRST, then the files downloaded by hand.
#
#  Duplicate detection (inside the same destination folder), by CONTENT:
#   1. identical SHA-256                                -> duplicate
#      (.json sidecars: the "imageViews" counter is ignored, it changes
#       between two Takeouts)
#   2. same capture date + same dimensions AND same content (pixels for
#      photos, video stream for videos; metadata and name ignored) -> duplicate
#   3. same date + dimensions, different content        -> different file (burst)
#   4. same date + dimensions, content not comparable   -> _to_review/
#   Same name, different content: both are kept (name__2.jpg).
#
#  Special folders inside the archive:
#   _to_review/   doubtful cases to check by hand. Afterwards, move the ones
#                 to keep into their album and the others into _rejected/.
#   _rejected/    files you decided you do NOT want: future backups will
#                 recognise and skip them.
#   _duplicates/  (--move only) duplicates set aside, never deleted.
#   _index/       hash cache, makes updates fast. Safe to delete (rebuilt).
#   _log/         a TSV log for every run.
#
#  Safety:
#   - DRY RUN by default: nothing is touched;
#   - never deletes or overwrites anything in the archive;
#   - copies go to a temporary file and are verified byte by byte;
#   - lock, free-space check, explicit confirmation, TSV log, resumable.
#
#  Requirements (Debian/Ubuntu):
#    sudo apt install libimage-exiftool-perl imagemagick ffmpeg
#    (HEIC photos: also  sudo apt install libheif-examples)
#
#  Documentation: README.md                      License: MIT
# =============================================================================

set -Eeuo pipefail
shopt -s nullglob

SRC_ROOT="."
DEST=""
MODE="dry"
NO_CONTENT=0
SKIP_TRASH=0
TAKEOUT_NAME=""
ONLY=()
DEDUPE=""
APPLY=0
# Takeout year folders, depending on the account language (matched case-insensitively)
YEAR_RE='^(photos from|foto da|fotos de|fotos von|photos de|foto.s uit|zdjęcia z) (19|20)[0-9]{2}$'

# Name of the photos folder inside Takeout, depending on the account language
KNOWN_PHOTOS_DIRS=("Google Photos" "Google Foto" "Google Fotos" "Google Fotó" "Google Zdjęcia")
# Name of the trash folder, depending on the account language
KNOWN_TRASH_DIRS=("Trash" "Cestino" "Papelera" "Corbeille" "Papierkorb" "Lixeira" "Prullenbak" "Kosz")

usage() {
    cat <<'EOF'
Usage:
  google_photos_organizer.sh [options]

Options:
  -s DIR              Folder containing the takeout-* archives and/or the
                      albums downloaded by hand (default: .)
  -d DIR              Archive to create or update (default: <source>/Google_Photos_archive)
  -a NAME             Only process this folder/album (repeatable)
  --copy              Copy: downloads are left untouched.   RECOMMENDED
  --move              Move: duplicates go to <archive>/_duplicates/
  --skip-trash        Ignore the Takeout trash folder (Trash, Cestino, ...)
  --no-content        Do not compare photo/video content (faster, more doubtful cases)
  --takeout-name NAME Name of the photos folder inside Takeout/, if not
                      auto-detected (e.g. "Google Photos")
  --dedupe-folders MODE
                      Separate operation on an existing archive (-d), for the
                      photos stored in more than one folder (e.g. in an album
                      and in "Photos from <year>"). Dry run unless --apply.
                        link         replace identical copies with hard links:
                                     every folder stays complete, the photo
                                     uses disk space only once
                        keep-albums  keep the copy in the albums, set aside the
                                     copies in the year folders
                        keep-years   keep the copy in the year folders, set
                                     aside the copies in the albums
                      Copies set aside go to <archive>/_duplicates/folders/
                      (never deleted). Without this option nothing changes.
  --apply             Execute --dedupe-folders for real
  --year-folders REGEX
                      Regular expression (case-insensitive) recognising the
                      year folders, if the default one does not match yours
  -h, --help          Show this help

Examples:
  # first archive (dry run, then for real)
  google_photos_organizer.sh -s ~/Downloads/gphotos -d ~/Pictures/GooglePhotos
  google_photos_organizer.sh -s ~/Downloads/gphotos -d ~/Pictures/GooglePhotos --copy
  # one year later, new downloads in another folder
  google_photos_organizer.sh -s ~/Downloads/backup_2027 -d ~/Pictures/GooglePhotos --copy
  # photos in more than one folder: simulate, then apply
  google_photos_organizer.sh -d ~/Pictures/GooglePhotos --dedupe-folders link
  google_photos_organizer.sh -d ~/Pictures/GooglePhotos --dedupe-folders link --apply

Albums downloaded by hand = every folder in -s except takeout-*, the archive
and folders whose name starts with "_" or ".".
Without --copy or --move the script runs as a DRY RUN and changes nothing.
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -s) SRC_ROOT="${2:?missing value for -s}"; shift 2 ;;
        -d) DEST="${2:?missing value for -d}"; shift 2 ;;
        -a) ONLY+=("${2:?missing value for -a}"); shift 2 ;;
        --copy) MODE="copy"; shift ;;
        --move) MODE="move"; shift ;;
        --skip-trash) SKIP_TRASH=1; shift ;;
        --no-content) NO_CONTENT=1; shift ;;
        --takeout-name) TAKEOUT_NAME="${2:?missing value for --takeout-name}"; shift 2 ;;
        --dedupe-folders) DEDUPE="${2:?missing value for --dedupe-folders}"; shift 2 ;;
        --apply) APPLY=1; shift ;;
        --year-folders) YEAR_RE="${2:?missing value for --year-folders}"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown option: $1" >&2; usage; exit 2 ;;
    esac
done

RED=$'\e[31m'; GRN=$'\e[32m'; YLW=$'\e[33m'; BLD=$'\e[1m'; RST=$'\e[0m'
if [[ ! -t 1 ]]; then RED=""; GRN=""; YLW=""; BLD=""; RST=""; fi
die()  { echo "${RED}ERROR:${RST} $*" >&2; exit 1; }
warn() { echo "${YLW}WARNING:${RST} $*" >&2; }
info() { echo "${GRN}>>${RST} $*"; }
human() { numfmt --to=iec --suffix=B "$1" 2>/dev/null || echo "$1 bytes"; }
csort() { LC_ALL=C sort -z; }   # byte order: same order as the Python version

case "$DEDUPE" in ""|link|keep-albums|keep-years) ;; *) die "--dedupe-folders must be link, keep-albums or keep-years" ;; esac
if (( APPLY )) && [[ -z "$DEDUPE" ]]; then die "--apply is only used together with --dedupe-folders"; fi
if [[ -n "$DEDUPE" && "$MODE" != "dry" ]]; then die "--dedupe-folders cannot be combined with --copy or --move"; fi

# -----------------------------------------------------------------------------
# Preliminary checks
# -----------------------------------------------------------------------------
(( BASH_VERSINFO[0] >= 4 )) || die "bash >= 4 is required"
for cmd in find cmp cp mv stat df sha256sum realpath numfmt awk sort grep exiftool; do
    command -v "$cmd" >/dev/null 2>&1 || die "command not found: $cmd  (exiftool: sudo apt install libimage-exiftool-perl)"
done
CONTENT=0; HAVE_IM=0; HAVE_FFMPEG=0
if (( ! NO_CONTENT )); then
    if command -v identify >/dev/null 2>&1; then HAVE_IM=1
    else warn "ImageMagick not installed: photo content will not be compared (sudo apt install imagemagick)"; fi
    if command -v ffmpeg >/dev/null 2>&1; then HAVE_FFMPEG=1
    else warn "ffmpeg not installed: video content will not be compared (sudo apt install ffmpeg)"; fi
    (( HAVE_IM || HAVE_FFMPEG )) && CONTENT=1
fi

[[ -d "$SRC_ROOT" ]] || die "source folder does not exist: $SRC_ROOT"
SRC_ROOT="$(realpath "$SRC_ROOT")"
[[ -n "$DEST" ]] || DEST="$SRC_ROOT/Google_Photos_archive"
DEST="$(realpath -m "$DEST")"
# =============================================================================
#  --dedupe-folders: photos stored in more than one folder of the archive
#
#  The same photo is often in several folders (e.g. in an album and in
#  "Photos from <year>", exactly as Google Takeout does). Modes:
#    link         byte-identical copies become hard links: every folder stays
#                 complete, the data is stored once
#    keep-albums  copies in the year folders are set aside, album copies stay
#    keep-years   copies in the albums are set aside, year-folder copies stay
#  Only byte-identical files are considered; .json files and the special "_"
#  folders are never touched directly (sidecars move with their photo).
#  Nothing is deleted: copies set aside go to _duplicates/folders/.
# =============================================================================
# progress line for long silent phases: updated in place on a terminal, every 500 otherwise
step_progress() {  # current total
    local cur="$1" tot="$2"
    (( tot > 0 )) || return 0
    if [[ -t 1 ]]; then
        if (( cur % 25 == 0 || cur == tot )); then printf '\r   [IN PROGRESS] %d / %d files (%d%%)' "$cur" "$tot" "$(( cur * 100 / tot ))"; fi
        if (( cur == tot )); then echo; fi
    elif (( cur % 500 == 0 )); then
        printf '   [IN PROGRESS] %d / %d files (%d%%)\n' "$cur" "$tot" "$(( cur * 100 / tot ))"
    fi
    return 0
}

is_year_folder() {
    local r=1
    shopt -s nocasematch
    [[ "$1" =~ $YEAR_RE ]] && r=0
    shopt -u nocasematch
    return $r
}

dfree() {   # first free name for $1 (name__2.ext, name__3.ext, ...)
    local p="$1" d n b e i=2
    [[ -e "$p" ]] || { printf '%s' "$p"; return; }
    d="$(dirname "$p")"; n="$(basename "$p")"; b="${n%.*}"; e=".${n##*.}"
    if [[ "$n" != *.* || -z "$b" ]]; then b="$n"; e=""; fi
    while [[ -e "$d/${b}__${i}${e}" ]]; do i=$((i+1)); done
    printf '%s' "$d/${b}__${i}${e}"
}

sidecars_of() {  # .json sidecars of a photo, in the same folder
    local f="$1" d n s re='^(.*)(\([0-9]+\))(\.[^.]+)$'
    d="$(dirname "$f")"; n="$(basename "$f")"
    for s in "$d/$n.json" "$d/$n".*.json; do [[ -f "$s" ]] && printf '%s\0' "$s"; done
    if [[ "$n" =~ $re ]]; then     # IMG(1).jpg -> IMG.jpg(1).json
        s="$d/${BASH_REMATCH[1]}${BASH_REMATCH[3]}${BASH_REMATCH[2]}.json"
        [[ -f "$s" ]] && printf '%s\0' "$s"
    fi
    return 0
}

dedupe_folders() {
    local f d n line meta sz mt ino dev h k cnt tmp i top q sc master m_ino
    local done_=0 err=0 groups=0 saved=0 multi=0 nside=0
    local -a FILES=() GKEYS=() PLAN_M=() PLAN_D=() list=() keep=() drop=() YEARS=() ALBUMS=()
    local -A F_SIZE=() F_STAMP=() F_INODE=() F_TOP=() BYSIZE=() GROUP=() seen=() IS_YEAR=() tops=()
    [[ -d "$DEST" ]] || die "archive not found: $DEST (use -d)"

    info "Archive: $DEST"
    case "$DEDUPE" in
        link)        info "Operation: ${BLD}link${RST} (identical copies in different folders become hard links)" ;;
        keep-albums) info "Operation: ${BLD}keep-albums${RST} (keep the album copy, set aside the copies in the year folders)" ;;
        keep-years)  info "Operation: ${BLD}keep-years${RST} (keep the year-folder copy, set aside the copies in the albums)" ;;
    esac
    (( APPLY )) || info "Mode: ${BLD}DRY RUN${RST} (no file will be touched)"

    if (( APPLY )); then
        LOCK_DIR="$(dirname "$DEST")/.$(basename "$DEST").lock"
        mkdir "$LOCK_DIR" 2>/dev/null || die "another run seems to be in progress (remove $LOCK_DIR if that is not the case)"
        trap 'rm -f -- "${CUR_TMP:-}"; rmdir "$LOCK_DIR" 2>/dev/null || true' EXIT
    fi

    if [[ "$DEDUPE" != link ]]; then
        while IFS= read -r -d '' n; do
            if is_year_folder "$n"; then YEARS+=("$n"); IS_YEAR["$n"]=1; else ALBUMS+=("$n"); fi
        done < <(for d in "$DEST"/*/; do n="$(basename "$d")"; [[ "$n" == _* ]] || printf '%s\0' "$n"; done | csort)
        echo
        info "Year folders recognised (${#YEARS[@]}):"
        for n in "${YEARS[@]}"; do echo "      $n"; done
        info "Album folders (${#ALBUMS[@]}):"
        for n in "${ALBUMS[@]}"; do echo "      $n"; done
        (( ${#YEARS[@]} )) || die "no year folder recognised: use --year-folders REGEX"
        echo "   Check these two lists: if a folder is in the wrong one, use --year-folders."
    fi

    # hash cache written by the normal runs (format: size|mtime  sha256  key  path)
    local cache="$DEST/_index/cache.tsv" cst chh ckk cpp
    declare -gA L_STAMP=() L_HASH=() L_KEY=()
    if [[ -f "$cache" ]]; then
        while IFS=$'\t' read -r cst chh ckk cpp; do
            [[ -n "$cpp" ]] || continue
            L_STAMP["$cpp"]="$cst"; L_HASH["$cpp"]="$chh"; L_KEY["$cpp"]="$ckk"
        done < "$cache"
    fi

    # 1) all files of the archive, in byte order (special "_" folders and .json excluded)
    while IFS= read -r -d '' line; do
        f="${line%%$'\t'*}"; meta="${line#*$'\t'}"
        IFS='|' read -r sz mt ino dev <<< "$meta"
        (( sz > 0 )) || continue
        n="${f#"$DEST"/}"; top=""; [[ "$n" == */* ]] && top="${n%%/*}"
        [[ "$DEDUPE" != link && -z "$top" ]] && continue          # files at the archive root
        FILES+=("$f"); F_SIZE["$f"]=$sz; F_STAMP["$f"]="$sz|${mt%.*}"; F_INODE["$f"]="$dev:$ino"; F_TOP["$f"]="$top"
        BYSIZE["$dev|$sz"]=$(( ${BYSIZE["$dev|$sz"]:-0} + 1 ))
    done < <(find "$DEST" -mindepth 1 -path "$DEST/_*" -prune -o -type f ! -iname '*.json' \
                  ! -name '*.partial.*' -printf '%p\t%s|%T@|%i|%D\0' | csort)
    echo
    info "Files in the archive (excluding .json and special folders): ${#FILES[@]}"

    # 2) hash only files that share their size with another file (cache when possible)
    local ncand=0 nh=0
    for f in "${FILES[@]}"; do
        (( ${BYSIZE["${F_INODE[$f]%%:*}|${F_SIZE[$f]}"]} > 1 )) && ncand=$((ncand+1))
    done
    info "[CALCULATING] comparing the content of $ncand files that have the same size as another file."
    echo "   This can take several minutes on a large archive: the script is working, please wait."
    for f in "${FILES[@]}"; do
        k="${F_INODE[$f]%%:*}|${F_SIZE[$f]}"
        (( ${BYSIZE[$k]} > 1 )) || continue
        if [[ "${L_STAMP[$f]:-}" == "${F_STAMP[$f]}" && -n "${L_HASH[$f]:-}" ]]; then h="${L_HASH[$f]}"
        else h="$(sha256sum < "$f" | cut -c1-64)"; fi
        k="$k|$h"
        [[ -n "${GROUP[$k]+x}" ]] || GKEYS+=("$k")
        GROUP["$k"]+="$f"$'\n'
        nh=$((nh+1))
        step_progress "$nh" "$ncand"
    done
    info "[DONE] content comparison completed."

    # 3) plan
    for k in "${GKEYS[@]}"; do
        mapfile -t list <<< "${GROUP[$k]%$'\n'}"
        (( ${#list[@]} > 1 )) || continue
        keep=(); drop=()
        if [[ "$DEDUPE" == link ]]; then
            keep=("${list[0]}"); drop=("${list[@]:1}")
        else
            for f in "${list[@]}"; do
                if [[ -n "${IS_YEAR[${F_TOP[$f]}]:-}" ]]; then
                    [[ "$DEDUPE" == keep-albums ]] && drop+=("$f") || keep+=("$f")
                else
                    [[ "$DEDUPE" == keep-albums ]] && keep+=("$f") || drop+=("$f")
                fi
            done
            # copies left in more than one folder (e.g. two albums): not handled by this mode
            tops=(); for f in "${keep[@]}"; do tops["${F_TOP[$f]}"]=1; done
            (( ${#tops[@]} > 1 )) && multi=$((multi+1))
            if (( ${#keep[@]} == 0 )); then
                tops=(); for f in "${drop[@]}"; do tops["${F_TOP[$f]}"]=1; done
                (( ${#tops[@]} > 1 )) && multi=$((multi+1))
                continue
            fi
        fi
        (( ${#drop[@]} )) || continue
        master="${keep[0]}"; m_ino="${F_INODE[$master]}"
        seen=(); for f in "${keep[@]}"; do seen["${F_INODE[$f]}"]=1; done
        cnt=0
        for f in "${drop[@]}"; do
            [[ "$DEDUPE" == link && "${F_INODE[$f]}" == "$m_ino" ]] && continue   # already linked
            PLAN_M+=("$master"); PLAN_D+=("$f"); cnt=$((cnt+1))
            if [[ -z "${seen[${F_INODE[$f]}]+x}" ]]; then
                seen["${F_INODE[$f]}"]=1; saved=$((saved + ${F_SIZE[$f]}))
            fi
            if [[ "$DEDUPE" != link ]]; then
                while IFS= read -r -d '' sc; do nside=$((nside+1)); done < <(sidecars_of "$f")
            fi
        done
        (( cnt )) && groups=$((groups+1))
    done

    echo
    info "Photos/videos present in more than one folder: $groups"
    if [[ "$DEDUPE" == link ]]; then
        info "Copies to replace with hard links:     ${#PLAN_D[@]}"
        info "Disk space recovered:                  $(human "$saved")"
    else
        info "Copies to set aside:                   ${#PLAN_D[@]}  (+ $nside .json sidecars)"
        info "Disk space recovered:                  $(human "$saved")  (once you empty _duplicates/folders/)"
        (( multi )) && info "Still in more than one $( [[ $DEDUPE == keep-albums ]] && echo album || echo year\ folder ) afterwards: $multi (use '--dedupe-folders link' for those)"
    fi
    if (( ${#PLAN_D[@]} == 0 )); then info "Nothing to do."; return 0; fi

    if (( ! APPLY )); then
        echo; echo "  Examples:"
        for i in "${!PLAN_D[@]}"; do
            (( i < 10 )) || break
            if [[ "$DEDUPE" == link ]]; then printf '    %s\n      = %s\n' "${PLAN_D[$i]#"$DEST"/}" "${PLAN_M[$i]#"$DEST"/}"
            else printf '    set aside: %s\n      kept in: %s\n' "${PLAN_D[$i]#"$DEST"/}" "${PLAN_M[$i]#"$DEST"/}"; fi
        done
        echo
        info "Dry run completed. Run again adding --apply to do it."
        return 0
    fi

    echo
    if [[ "$DEDUPE" == link ]]; then echo "${BLD}Replace ${#PLAN_D[@]} identical copies with hard links?${RST} Type YES (upper case) to continue:"
    else echo "${BLD}Move ${#PLAN_D[@]} copies (and their .json) to _duplicates/folders/?${RST} Type YES (upper case) to continue:"; fi
    read -r answer </dev/tty
    [[ "$answer" == "YES" ]] || die "cancelled, no file was touched"

    mkdir -p "$DEST/_log"
    local llog="$DEST/_log/dedupe_${DEDUPE}_$(date +%Y%m%d_%H%M%S).tsv"
    printf 'action\tfile\tdestination\tnote\n' > "$llog"

    for i in "${!PLAN_D[@]}"; do
        master="${PLAN_M[$i]}"; f="${PLAN_D[$i]}"
        if [[ ! -f "$master" || ! -f "$f" ]] || ! cmp -s -- "$master" "$f"; then
            err=$((err+1)); printf 'ERROR\t%s\t%s\t%s\n' "$f" "$master" "kept copy missing or different, skipped" >> "$llog"; continue
        fi
        if [[ "$DEDUPE" == link ]]; then
            tmp="$(dirname "$f")/.link.$$.tmp"; CUR_TMP="$tmp"
            if ! ln -- "$master" "$tmp" 2>/dev/null; then
                err=$((err+1)); printf 'ERROR\t%s\t%s\t%s\n' "$f" "$master" "hard link failed" >> "$llog"
                (( done_ == 0 )) && die "cannot create hard links in $DEST (filesystem without hard-link support?). Nothing was changed."
                continue
            fi
            if mv -f -- "$tmp" "$f" && [[ "$(stat -c %i -- "$f")" == "$(stat -c %i -- "$master")" ]]; then
                done_=$((done_+1)); printf 'LINKED\t%s\t%s\t\n' "$f" "$master" >> "$llog"
                [[ -n "${L_HASH[$f]:-}" ]] && L_STAMP["$f"]="$(stat -c '%s|%Y' -- "$master")"
            else
                rm -f -- "$tmp"; err=$((err+1)); printf 'ERROR\t%s\t%s\t%s\n' "$f" "$master" "rename failed" >> "$llog"
            fi
            CUR_TMP=""
        else
            local -a scs=()
            mapfile -d '' -t scs < <(sidecars_of "$f")
            q="$(dfree "$DEST/_duplicates/folders/${f#"$DEST"/}")"
            mkdir -p -- "$(dirname "$q")"
            if mv -n -- "$f" "$q" && [[ -e "$q" && ! -e "$f" ]]; then
                done_=$((done_+1)); printf 'SET_ASIDE\t%s\t%s\tkept in: %s\n' "$f" "$q" "$master" >> "$llog"
                for sc in "${scs[@]}"; do
                    q="$(dfree "$DEST/_duplicates/folders/${sc#"$DEST"/}")"
                    if mv -n -- "$sc" "$q" && [[ -e "$q" ]]; then printf 'SIDECAR\t%s\t%s\t\n' "$sc" "$q" >> "$llog"
                    else err=$((err+1)); printf 'ERROR\t%s\t%s\t%s\n' "$sc" "$q" "sidecar not moved" >> "$llog"; fi
                done
            else
                err=$((err+1)); printf 'ERROR\t%s\t%s\t%s\n' "$f" "$q" "move failed" >> "$llog"
            fi
        fi
        (( (i+1) % 500 == 0 )) && printf '   %d / %d\n' "$((i+1))" "${#PLAN_D[@]}"
    done

    # keep the cache in step (only entries it already had and that still exist)
    if [[ -f "$cache" ]]; then
        local ctmp="$cache.new.$$"
        { for cpp in "${!L_HASH[@]}"; do
              [[ -e "$cpp" ]] || continue
              printf '%s\t%s\t%s\t%s\n' "${L_STAMP[$cpp]}" "${L_HASH[$cpp]}" "${L_KEY[$cpp]:--}" "$cpp"
          done; } > "$ctmp"
        mv -f -- "$ctmp" "$cache"
    fi

    echo
    echo "${BLD}================ SUMMARY ================${RST}"
    if [[ "$DEDUPE" == link ]]; then
        printf '  Copies replaced with hard links:   %d\n' "$done_"
        echo   "  Disk space recovered:              about $(human "$saved")"
    else
        printf '  Copies set aside:                  %d\n' "$done_"
        echo   "  Disk space recoverable:            about $(human "$saved")"
        echo   "  They are in $DEST/_duplicates/folders/: check them, then delete that folder to free the space."
    fi
    printf '  Errors:                            %d\n' "$err"
    echo   "  Log: $llog"
    echo
    if (( err )); then warn "some files were not processed (see ERROR in the log); they are untouched."; return 1; fi
    info "Done. Run --dedupe-folders again after each update of the archive."
}

if [[ -n "$DEDUPE" ]]; then dedupe_folders; exit $?; fi

[[ "$DEST" != "$SRC_ROOT" ]] || die "source and archive cannot be the same folder"
case "$SRC_ROOT/" in "$DEST/"*) die "the source is inside the archive" ;; esac

is_photos_dir() {
    local n="$1" k
    if [[ -n "$TAKEOUT_NAME" ]]; then [[ "$n" == "$TAKEOUT_NAME" ]]; return; fi
    for k in "${KNOWN_PHOTOS_DIRS[@]}"; do [[ "${n,,}" == "${k,,}" ]] && return 0; done
    return 1
}

BATCHES=()
for t in "$SRC_ROOT"/takeout-*/Takeout; do
    found=0
    for d in "$t"/*/; do
        if is_photos_dir "$(basename "$d")"; then BATCHES+=("$(realpath "$d")"); found=1; fi
    done
    if (( ! found )); then
        warn "no photos folder recognised in $t (contents: $(ls -1 "$t" | tr '\n' ';')) - use --takeout-name"
    fi
done

MANUAL=()
for d in "$SRC_ROOT"/*/; do
    d="$(realpath "$d")"; name="$(basename "$d")"
    [[ "$name" == takeout-* || "$name" == _* || "$name" == .* ]] && continue
    [[ "$d" == "$DEST" ]] && continue
    case "$DEST/" in "$d/"*) continue ;; esac
    case "$d/" in "$DEST/"*) continue ;; esac
    MANUAL+=("$name")
done
(( ${#BATCHES[@]} + ${#MANUAL[@]} )) || die "no Takeout archive and no album found in $SRC_ROOT"
for b in "${BATCHES[@]}"; do
    case "$DEST/" in "$b/"*) die "the archive is inside a Takeout folder: $DEST" ;; esac
done

is_trash() { local k; for k in "${KNOWN_TRASH_DIRS[@]}"; do [[ "${1,,}" == "${k,,}" ]] && return 0; done; return 1; }

declare -A IS_MANUAL TK_COUNT MAN_COUNT ALL
for b in "${BATCHES[@]}"; do for d in "$b"/*/; do ALL["$(basename "$d")"]=1; done; done
for m in "${MANUAL[@]}"; do ALL["$m"]=1; IS_MANUAL["$m"]=1; done

FOLDERS=()
while IFS= read -r -d '' n; do
    if (( SKIP_TRASH )) && [[ -z "${IS_MANUAL[$n]:-}" ]] && is_trash "$n"; then continue; fi
    if (( ${#ONLY[@]} )); then
        keep=0; for o in "${ONLY[@]}"; do [[ "$o" == "$n" ]] && keep=1; done
        (( keep )) || continue
    fi
    FOLDERS+=("$n")
done < <(printf '%s\0' "${!ALL[@]}" | csort)
(( ${#FOLDERS[@]} )) || die "nothing to process"

# Lock (next to the archive: also protects updates started from different sources)
mkdir -p "$(dirname "$DEST")"
LOCK_DIR="$(dirname "$DEST")/.$(basename "$DEST").lock"
if [[ "$MODE" != "dry" ]]; then
    mkdir "$LOCK_DIR" 2>/dev/null || die "another run seems to be in progress (remove $LOCK_DIR if that is not the case)"
fi
CUR_TMP=""; TMPF="$(mktemp)"
cleanup() {
    [[ -n "$CUR_TMP" && -e "$CUR_TMP" ]] && rm -f -- "$CUR_TMP"
    rm -f -- "$TMPF"
    [[ "$MODE" != "dry" ]] && rmdir "$LOCK_DIR" 2>/dev/null || true
}
trap cleanup EXIT
trap 'echo; die "interrupted. Run the script again to resume."' INT TERM

# -----------------------------------------------------------------------------
# Inventory
# -----------------------------------------------------------------------------
count_files() { find "$@" -type f 2>/dev/null | wc -l; }
sum_bytes()   { find "$@" -type f -printf '%s\n' 2>/dev/null | awk '{t+=$1} END{print t+0}'; }
lev() {
    awk -v a="${1,,}" -v b="${2,,}" 'BEGIN{
        n=length(a); m=length(b)
        for(i=0;i<=n;i++) d[i,0]=i; for(j=0;j<=m;j++) d[0,j]=j
        for(i=1;i<=n;i++) for(j=1;j<=m;j++){
            c=(substr(a,i,1)!=substr(b,j,1))
            x=d[i-1,j]+1; y=d[i,j-1]+1; z=d[i-1,j-1]+c
            d[i,j]=(x<y?(x<z?x:z):(y<z?y:z))
        } print d[n,m] }'
}

info "Source:  $SRC_ROOT"
if [[ -d "$DEST" ]]; then
    info "Archive: $DEST  ${BLD}(exists: UPDATE, only missing files will be added)${RST}"
else
    info "Archive: $DEST  (new)"
fi
info "Takeout archives: ${#BATCHES[@]}   Albums downloaded by hand: ${#MANUAL[@]}"
case "$MODE" in
    dry)  info "Mode: ${BLD}DRY RUN${RST} (no file will be touched)" ;;
    copy) info "Mode: ${BLD}COPY${RST} (downloads are left untouched)" ;;
    move) info "Mode: ${BLD}MOVE${RST}" ;;
esac
info "Content comparison: photos $( (( HAVE_IM )) && echo yes || echo no), videos $( (( HAVE_FFMPEG )) && echo yes || echo no)"

echo
printf '  %8s %8s   %s\n' "TAKEOUT" "BY HAND" "FOLDER"
TOTAL_FILES=0; TOTAL_BYTES=0; NOT_IN_ARCHIVE=()
for n in "${FOLDERS[@]}"; do
    tk_dirs=(); for b in "${BATCHES[@]}"; do [[ -d "$b/$n" ]] && tk_dirs+=("$b/$n"); done
    tk=0; mn=0
    if (( ${#tk_dirs[@]} )); then
        tk=$(count_files "${tk_dirs[@]}"); TOTAL_BYTES=$((TOTAL_BYTES + $(sum_bytes "${tk_dirs[@]}")))
    fi
    if [[ -n "${IS_MANUAL[$n]:-}" ]]; then
        mn=$(count_files "$SRC_ROOT/$n"); TOTAL_BYTES=$((TOTAL_BYTES + $(sum_bytes "$SRC_ROOT/$n")))
    fi
    TK_COUNT["$n"]=$tk; MAN_COUNT["$n"]=$mn
    TOTAL_FILES=$((TOTAL_FILES + tk + mn))
    tag=""
    if [[ ! -d "$DEST/$n" ]]; then tag="  ${YLW}(new folder in the archive)${RST}"; NOT_IN_ARCHIVE+=("$n"); fi
    printf '  %8d %8s   %s%s\n' "$tk" "$( [[ -n "${IS_MANUAL[$n]:-}" ]] && echo "$mn" || echo "-")" "$n" "$tag"
done
ROOT_FILES=0
if (( ! ${#ONLY[@]} )); then
    for b in "${BATCHES[@]}"; do ROOT_FILES=$((ROOT_FILES + $(find "$b" -maxdepth 1 -type f | wc -l))); done
fi
(( ROOT_FILES )) && printf '  %8d %8s   %s\n' "$ROOT_FILES" "-" "(files at the root of the Takeout photos folder)"
TOTAL_FILES=$((TOTAL_FILES + ROOT_FILES))
echo
info "Total: $TOTAL_FILES files ($(human "$TOTAL_BYTES"))"

# Nearly identical names: album renamed on Google, typo...
if (( ${#NOT_IN_ARCHIVE[@]} )); then
    declare -A CANDIDATE_NAMES=()
    for t in "${!ALL[@]}"; do CANDIDATE_NAMES["$t"]=1; done
    for d in "$DEST"/*/; do t="$(basename "$d")"; [[ "$t" == _* ]] || CANDIDATE_NAMES["$t"]=1; done
    shown=0
    for n in "${NOT_IN_ARCHIVE[@]}"; do
        sim=""
        while IFS= read -r -d '' t; do
            [[ "$t" == "$n" ]] && continue
            # different years ("Photos from 2027" / "Photos from 2019") are different albums
            y1="$(grep -oE '(19|20)[0-9]{2}' <<<"$n" | tr '\n' ' ' || true)"
            y2="$(grep -oE '(19|20)[0-9]{2}' <<<"$t" | tr '\n' ' ' || true)"
            [[ -n "$y1" && -n "$y2" && "$y1" != "$y2" ]] && continue
            (( $(lev "$n" "$t") <= 2 )) && sim+="\"$t\" "
        done < <(printf '%s\0' "${!CANDIDATE_NAMES[@]}" | csort)
        if [[ -n "$sim" ]]; then
            (( shown )) || { echo; warn "folders with a name very similar to another one (renamed album? typo?):"; shown=1; }
            echo "    - \"$n\"  similar to: $sim"
        fi
    done
    (( shown )) && echo "    If they are the same album, rename the downloaded folder before going on."
fi

probe="$DEST"; while [[ ! -d "$probe" ]]; do probe="$(dirname "$probe")"; done
SRC_DEV=$(stat -c %d "$SRC_ROOT"); DEST_DEV=$(stat -c %d "$probe")
FREE=$(df -P -B1 "$probe" | awk 'NR==2{print $4}')
NEED=$(( TOTAL_BYTES + TOTAL_BYTES/20 + 1073741824 ))
echo
if [[ "$MODE" == "move" && "$SRC_DEV" == "$DEST_DEV" ]]; then
    info "Free space: $(human "$FREE") (move on the same disk: no extra space needed)"
else
    info "Free space: $(human "$FREE"); needed at most for --copy: $(human "$NEED")"
    if (( FREE < NEED )); then
        [[ "$MODE" == "dry" ]] && warn "free space may be insufficient for --copy (upper estimate)" || die "not enough free space"
    fi
fi

if [[ "$MODE" != "dry" ]]; then
    echo
    echo "${BLD}Proceed in '$MODE' mode?${RST} Type YES (upper case) to continue:"
    read -r answer </dev/tty
    [[ "$answer" == "YES" ]] || die "cancelled, no file was touched"
fi

TS=$(date +%Y%m%d_%H%M%S)
if [[ "$MODE" == "dry" ]]; then LOG="$SRC_ROOT/dry_run_$TS.tsv"
else mkdir -p "$DEST/_log"; LOG="$DEST/_log/run_$TS.tsv"; fi
printf 'action\tsource\tdestination\tnote\n' > "$LOG"
log() { printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "${4:-}" >> "$LOG"; }

# -----------------------------------------------------------------------------
# Hashes, metadata and archive cache
# Cache format (TSV): size|mtime  sha256  date|dimensions  path
# -----------------------------------------------------------------------------
CACHE_FILE="$DEST/_index/cache.tsv"
declare -A C_STAMP C_HASH C_KEY
if [[ -f "$CACHE_FILE" ]]; then
    while IFS=$'\t' read -r st hh kk pp; do
        [[ -n "$pp" ]] || continue
        C_STAMP["$pp"]="$st"; C_HASH["$pp"]="$hh"; C_KEY["$pp"]="$kk"
    done < "$CACHE_FILE"
fi

save_cache() {
    [[ "$MODE" == "dry" ]] && return 0
    mkdir -p "$DEST/_index"
    local tmp="$CACHE_FILE.new.$$" p
    {
        for p in "${!C_HASH[@]}"; do
            [[ -e "$p" ]] || continue
            printf '%s\t%s\t%s\t%s\n' "${C_STAMP[$p]}" "${C_HASH[$p]}" "${C_KEY[$p]:--}" "$p"
        done
    } > "$tmp"
    mv -f -- "$tmp" "$CACHE_FILE"
}

# Content hash. For .json files the views counter is ignored.
hash_of() {
    case "${1,,}" in
        *.json) { grep -v '"imageViews"' -- "$1" || true; } | sha256sum | cut -c1-64 ;;
        *)      sha256sum < "$1" | cut -c1-64 ;;
    esac
}

# exiftool -> lines "path<TAB>date|dimensions"
exif_scan() {
    exiftool -q -q -fast -T -d '%Y:%m:%d %H:%M:%S' \
        -filepath -DateTimeOriginal -CreateDate -ImageSize \
        --ext json -i _duplicates -i _to_review -i _log -i _index "$@" 2>/dev/null \
    | awk -F'\t' '{
        d=$2; if (d=="" || d=="-" || d ~ /^0000/) d=$3
        if (d=="" || d=="-" || d ~ /^0000/) next
        s=($4==""?"-":$4); print $1 "\t" substr(d,1,19) "|" s }' || true
}

declare -A META      # source file -> "date|dimensions"
load_meta() {
    local p k
    [[ -d "$1" ]] || return 0
    while IFS=$'\t' read -r p k; do META["$p"]="$k"; done < <(exif_scan -r -- "$1")
}

# Index an archive file using the cache (recompute only what changed)
NEED_META=()
index_archive_file() {   # file [size|mtime]
    local f="$1" st="${2:-}"
    [[ -n "$st" ]] || st="$(stat -c '%s|%Y' -- "$f")"
    if [[ "${C_STAMP[$f]:-}" != "$st" || -z "${C_HASH[$f]:-}" ]]; then
        C_STAMP["$f"]="$st"; C_HASH["$f"]="$(hash_of "$f")"; C_KEY["$f"]="-"
        [[ "${f,,}" == *.json ]] || NEED_META+=("$f")
    fi
}
flush_meta() {
    (( ${#NEED_META[@]} )) || return 0
    local p k
    printf '%s\n' "${NEED_META[@]}" > "$TMPF"
    while IFS=$'\t' read -r p k; do C_KEY["$p"]="$k"; done < <(exif_scan -@ "$TMPF")
    NEED_META=()
}

declare -A SIG PLANNED
exists_or_planned() { [[ -e "$1" || -n "${PLANNED[$1]+x}" ]]; }
real_path() { if [[ -e "$1" ]]; then printf '%s' "$1"; else printf '%s' "${PLANNED[$1]:-}"; fi; }

# Content signature: pixels (ImageMagick) for photos, video stream (ffmpeg) for videos
content_sig() {
    local r; r="$(real_path "$1")"
    [[ -n "$r" ]] || return 0
    if [[ -z "${SIG[$r]+x}" ]]; then
        local s=""
        case "${r,,}" in
            *.jpg|*.jpeg|*.png|*.heic|*.heif|*.webp|*.gif|*.tif|*.tiff|*.bmp)
                (( HAVE_IM )) && s=$(timeout 120 identify -quiet -format '%#\n' -- "$r" 2>/dev/null | head -n1 || true)
                [[ -n "$s" ]] && s="img:$s" ;;
            *.mp4|*.m4v|*.mov|*.qt|*.3gp|*.3g2|*.mkv|*.avi|*.mts|*.m2ts|*.wmv|*.webm|*.mpg|*.mpeg)
                (( HAVE_FFMPEG )) && s=$(timeout 900 ffmpeg -nostdin -loglevel error -i "$r" \
                        -map 0:v:0 -c copy -f hash -hash sha256 - 2>/dev/null | head -n1 || true)
                [[ "$s" == SHA256=* ]] && s="vid:$s" || s="" ;;
        esac
        SIG["$r"]="$s"
    fi
    printf '%s' "${SIG[$r]}"
}

free_name() {
    local dst="$1" dir name base ext i=2
    exists_or_planned "$dst" || { printf '%s' "$dst"; return; }
    dir="$(dirname "$dst")"; name="$(basename "$dst")"
    base="${name%.*}"; ext=".${name##*.}"
    if [[ "$name" != *.* || -z "$base" ]]; then base="$name"; ext=""; fi
    while exists_or_planned "$dir/${base}__${i}${ext}"; do i=$((i+1)); done
    printf '%s' "$dir/${base}__${i}${ext}"
}

safe_copy() {
    local src="$1" dst="$2"
    CUR_TMP="$dst.partial.$$"
    cp -p -- "$src" "$CUR_TMP" || return 1
    if ! cmp -s -- "$src" "$CUR_TMP" || [[ -e "$dst" ]]; then rm -f -- "$CUR_TMP"; return 1; fi
    mv -n -- "$CUR_TMP" "$dst" || return 1
    if [[ -e "$CUR_TMP" ]]; then rm -f -- "$CUR_TMP"; return 1; fi
    CUR_TMP=""
    cmp -s -- "$src" "$dst"
}

transfer() {
    local src="$1" dst="$2"
    case "$MODE" in
        dry)  PLANNED["$dst"]="$src" ;;
        copy) mkdir -p -- "$(dirname "$dst")"; safe_copy "$src" "$dst" ;;
        move)
            mkdir -p -- "$(dirname "$dst")"
            if [[ "$SRC_DEV" == "$DEST_DEV" ]]; then
                [[ -e "$dst" ]] && return 1
                mv -n -- "$src" "$dst" || return 1
                [[ -e "$dst" && ! -e "$src" ]]
            else
                safe_copy "$src" "$dst" && rm -f -- "$src"
            fi ;;
    esac
}

# -----------------------------------------------------------------------------
# Files rejected by the user (_rejected): never proposed again
# -----------------------------------------------------------------------------
declare -A REJECTED
if [[ -d "$DEST/_rejected" ]]; then
    while IFS= read -r -d '' line <&3; do
        f="${line#*$'\t'}"; st="${line%%$'\t'*}"
        index_archive_file "$f" "${st%.*}"; REJECTED["${C_HASH[$f]}"]="$f"
    done 3< <(find "$DEST/_rejected" -type f -not -name '*.partial.*' -printf '%s|%T@\t%p\0')
    NEED_META=()
fi

# -----------------------------------------------------------------------------
# Processing
# -----------------------------------------------------------------------------
declare -A HASH KEY
T_NEW=0; T_DUPB=0; T_DUPC=0; T_REJ=0; T_REV=0; T_ERR=0; T_DONE=0
c_new=0; c_dupb=0; c_dupc=0; c_rej=0; c_rev=0; c_err=0

progress() { (( T_DONE % 500 == 0 )) && printf '   %d / %d files\n' "$T_DONE" "$TOTAL_FILES" || true; }

do_duplicate() {   # src origin folder rel kind same_as
    local src="$1" origin="$2" folder="$3" rel="$4" kind="$5" same="$6" q
    case "$kind" in
        bytes) c_dupb=$((c_dupb+1)) ;; content) c_dupc=$((c_dupc+1)) ;; *) c_rej=$((c_rej+1)) ;;
    esac
    if [[ "$MODE" == "move" ]]; then
        q="$(free_name "$DEST/_duplicates/$origin/${folder:+$folder/}$rel")"
        if transfer "$src" "$q"; then log "DUPLICATE_$kind" "$src" "$q" "same as: $same"
        else c_err=$((c_err+1)); log ERROR "$src" "$q"; fi
    else
        log "DUPLICATE_$kind" "$src" "-" "same as: $same"
    fi
}

do_new() {   # src wanted_destination hash
    local src="$1" want="$2" h="$3" dst key
    dst="$(free_name "$want")"
    if transfer "$src" "$dst"; then
        c_new=$((c_new+1))
        if [[ "$dst" == "$want" ]]; then log NEW "$src" "$dst"
        else log NEW_RENAMED "$src" "$dst" "name already used by a different file"; fi
        key="${META[$src]:-}"
        HASH["$h"]="$dst"
        [[ -n "$key" ]] && KEY["$key"]+="$dst"$'\n'
        if [[ "$MODE" != "dry" ]]; then
            C_STAMP["$dst"]="$(stat -c '%s|%Y' -- "$dst")"; C_HASH["$dst"]="$h"; C_KEY["$dst"]="${key:--}"
        fi
    else
        c_err=$((c_err+1)); log ERROR "$src" "$dst"; warn "failed: $src"
    fi
}

do_file() {   # src origin folder rel
    local f="$1" origin="$2" folder="$3" rel="$4"
    local base="$DEST${folder:+/$folder}"
    local h key verdict="new" match="" sf sc c unknown=0 dst
    h="$(hash_of "$f")"
    key="${META[$f]:-}"

    if [[ -n "${REJECTED[$h]+x}" ]]; then
        verdict="rejected"; match="${REJECTED[$h]}"
    elif [[ -n "${HASH[$h]+x}" ]]; then
        verdict="bytes"; match="${HASH[$h]}"
    elif [[ "${f,,}" != *.json && -n "$key" && -n "${KEY[$key]:-}" ]]; then
        verdict="review"
        if (( CONTENT )); then
            sf="$(content_sig "$f")"
            if [[ -n "$sf" ]]; then
                while IFS= read -r c; do
                    [[ -z "$c" ]] && continue
                    sc="$(content_sig "$c")"
                    if [[ -z "$sc" ]]; then unknown=1
                    elif [[ "$sc" == "$sf" ]]; then verdict="content"; match="$c"; break; fi
                done <<< "${KEY[$key]}"
                [[ "$verdict" == "review" && $unknown -eq 0 ]] && verdict="new"
            fi
        fi
        [[ "$verdict" == "review" ]] && match="$(head -n1 <<< "${KEY[$key]}")"
    fi

    case "$verdict" in
        bytes|content|rejected) do_duplicate "$f" "$origin" "$folder" "$rel" "$verdict" "$match" ;;
        review)
            c_rev=$((c_rev+1))
            dst="$DEST/_to_review/${folder:+$folder/}$rel"
            if exists_or_planned "$dst" && cmp -s -- "$f" "$(real_path "$dst")"; then
                log TO_REVIEW_ALREADY_THERE "$f" "$dst" "similar to: $match"
            else
                dst="$(free_name "$dst")"
                if transfer "$f" "$dst"; then log TO_REVIEW "$f" "$dst" "similar to: $match"
                else c_err=$((c_err+1)); log ERROR "$f" "$dst"; fi
            fi ;;
        new) do_new "$f" "$base/$rel" "$h" ;;
    esac
}

# Process one folder (empty name = files at the root of the Takeout photos folder)
process_folder() {
    local n="$1" tgt b f k st line batch has_manual=0 depth=() tk_dirs=() dfiles=()
    HASH=(); KEY=(); META=(); PLANNED=(); SIG=()
    c_new=0; c_dupb=0; c_dupc=0; c_rej=0; c_rev=0; c_err=0

    if [[ -z "$n" ]]; then
        tgt="$DEST"; depth=(-maxdepth 1); tk_dirs=("${BATCHES[@]}")
        info "${BLD}(files at the root of the Takeout photos folder)${RST}"
    else
        tgt="$DEST/$n"
        [[ -n "${IS_MANUAL[$n]:-}" ]] && has_manual=1
        for b in "${BATCHES[@]}"; do [[ -d "$b/$n" ]] && tk_dirs+=("$b/$n"); done
        info "${BLD}$n${RST}  (Takeout: ${TK_COUNT[$n]}, by hand: $( (( has_manual )) && echo "${MAN_COUNT[$n]}" || echo 0))"
    fi

    # 1) what is already in the archive (cached)
    if [[ -d "$tgt" ]]; then
        local -a dstamps=(); local nneed=0 nh=0 i
        while IFS= read -r -d '' line <&3; do
            f="${line#*$'\t'}"; st="${line%%$'\t'*}"
            dfiles+=("$f"); dstamps+=("${st%.*}")
            [[ "${C_STAMP[$f]:-}" == "${st%.*}" && -n "${C_HASH[$f]:-}" ]] || nneed=$((nneed+1))
        done 3< <(find "$tgt" "${depth[@]}" -type f -not -name '*.partial.*' -printf '%s|%T@\t%p\0')
        if (( nneed )); then
            echo "   [CALCULATING] checksums of $nneed files already in the archive that are not in the cache yet."
            echo "   This can take a while (only the first time): the script is working, please wait."
        fi
        for i in "${!dfiles[@]}"; do
            f="${dfiles[$i]}"
            if [[ "${C_STAMP[$f]:-}" != "${dstamps[$i]}" || -z "${C_HASH[$f]:-}" ]]; then
                index_archive_file "$f" "${dstamps[$i]}"; nh=$((nh+1)); step_progress "$nh" "$nneed"
            fi
        done
        if (( ${#NEED_META[@]} )); then
            echo "   [CALCULATING] reading capture date and size of ${#NEED_META[@]} archive files (exiftool)..."
        fi
        flush_meta
        for f in "${dfiles[@]}"; do
            HASH["${C_HASH[$f]}"]="$f"
            k="${C_KEY[$f]:--}"
            [[ "$k" != "-" ]] && KEY["$k"]+="$f"$'\n'
        done
    fi

    # 2) metadata of the source files
    if [[ -n "$n" ]]; then
        echo "   [CALCULATING] reading capture date and size of the downloaded files (exiftool)..."
        for b in "${tk_dirs[@]}"; do load_meta "$b"; done
        (( has_manual )) && load_meta "$SRC_ROOT/$n"
    fi

    # 3) Takeout first, archive by archive
    for b in "${tk_dirs[@]}"; do
        if [[ -z "$n" ]]; then batch="$(basename "$(dirname "$(dirname "$b")")")"
        else batch="$(basename "$(dirname "$(dirname "$(dirname "$b")")")")"; fi
        while IFS= read -r -d '' f <&3; do
            T_DONE=$((T_DONE+1))
            do_file "$f" "$batch" "$n" "${f#"$b"/}"
            progress
        done 3< <(find "$b" "${depth[@]}" -type f -print0 | csort)
    done

    # 4) then the album downloaded by hand
    if (( has_manual )); then
        while IFS= read -r -d '' f <&3; do
            T_DONE=$((T_DONE+1))
            do_file "$f" "downloaded_albums" "$n" "${f#"$SRC_ROOT/$n"/}"
            progress
        done 3< <(find "$SRC_ROOT/$n" -type f -print0 | csort)
    fi

    printf '   new: %d | already there: %d (+%d same content) | rejected before: %d | to review: %d | errors: %d\n' \
        "$c_new" "$c_dupb" "$c_dupc" "$c_rej" "$c_rev" "$c_err"
    T_NEW=$((T_NEW+c_new)); T_DUPB=$((T_DUPB+c_dupb)); T_DUPC=$((T_DUPC+c_dupc))
    T_REJ=$((T_REJ+c_rej)); T_REV=$((T_REV+c_rev)); T_ERR=$((T_ERR+c_err))
    save_cache   # saved after every folder: still useful if interrupted
}

echo
for n in "${FOLDERS[@]}"; do process_folder "$n"; done
(( ROOT_FILES )) && process_folder ""

# -----------------------------------------------------------------------------
# Summary
# -----------------------------------------------------------------------------
echo
echo "${BLD}================ SUMMARY ================${RST}"
printf '  Files examined:                    %d\n' "$T_DONE"
printf '  New, added to the archive:         %d\n' "$T_NEW"
printf '  Already there (identical):         %d\n' "$T_DUPB"
printf '  Already there (same content):      %d   (different metadata or name)\n' "$T_DUPC"
printf '  Rejected by you before:            %d\n' "$T_REJ"
printf '  To review by hand:                 %d\n' "$T_REV"
printf '  Errors:                            %d\n' "$T_ERR"
echo   "  Log: $LOG"
(( T_NEW + T_DUPB + T_DUPC + T_REJ + T_REV + T_ERR == T_DONE )) || die "counts do not add up: check the log"

if [[ "$MODE" != "dry" && $T_NEW -gt 0 ]]; then
    echo; echo "  Folders that received new files:"
    awk -F'\t' -v d="$DEST/" '$1 ~ /^NEW/ { p=$3; if (index(p,d)==1) p=substr(p,length(d)+1);
        if (p ~ /\//) sub(/\/[^\/]*$/,"",p); else p="."; c[p]++ }
        END { for (k in c) printf "    %7d  %s\n", c[k], k }' "$LOG" | LC_ALL=C sort -k2
fi

echo
if (( T_ERR )); then
    warn "there were errors: do NOT delete your downloads. Search for ERROR in the log."
    exit 1
fi
(( T_REV )) && info "Doubtful cases in $DEST/_to_review: move the good ones into their album, the others into $DEST/_rejected."
case "$MODE" in
    dry)  info "Dry run completed. Check the log, then run again with --copy." ;;
    copy) info "Copy completed and verified. Downloads are untouched: delete them only after checking the archive." ;;
    move) info "Move completed. Duplicates are in $DEST/_duplicates: delete them only after checking." ;;
esac
