#!/usr/bin/env bash
# =============================================================================
#  End-to-end tests for google_photos_organizer.sh and google_photos_organizer.py
#
#  Builds fake Takeout archives and hand-downloaded albums with real JPEG
#  photos and MP4 videos, runs BOTH implementations on identical copies and
#  checks that:
#    - the expected files end up in the archive (and nothing else);
#    - duplicates are detected by bytes and by content (metadata/name changed);
#    - an update adds only new files and skips files in _rejected/;
#    - re-running is idempotent;
#    - --dedupe-folders link / keep-albums / keep-years handle the photos
#      stored in more than one folder without losing any file;
#    - bash and Python produce the same archive, the same log and the same cache.
#
#  Requirements: exiftool, ImageMagick (convert/identify), ffmpeg, python3,
#                script (util-linux, used to answer the confirmation prompt).
#  Usage: tests/run_tests.sh            (run from anywhere)
# =============================================================================
set -Eeuo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(dirname "$HERE")"
SH="$REPO/google_photos_organizer.sh"
PY="$REPO/google_photos_organizer.py"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

for c in exiftool convert identify ffmpeg python3 script; do
    command -v "$c" >/dev/null || { echo "missing dependency: $c"; exit 2; }
done

PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "  ok   $*"; }
ko()   { FAIL=$((FAIL+1)); echo "  FAIL $*"; }
check() { local desc="$1"; shift; if "$@"; then ok "$desc"; else ko "$desc"; fi; }

# --- fixtures ----------------------------------------------------------------
photo() {  # path color date
    mkdir -p "$(dirname "$1")"
    convert -size 64x48 "xc:$2" "$1"
    exiftool -q -overwrite_original -DateTimeOriginal="$3" "$1"
}
video() {  # path pattern
    mkdir -p "$(dirname "$1")"
    ffmpeg -nostdin -loglevel error -f lavfi -i "$2=size=160x120:rate=10" -t 1 \
        -c:v libx264 -pix_fmt yuv420p -metadata creation_time=2019-03-01T10:10:10Z "$1"
}
sidecar() { # path title views
    printf '{\n  "title": "%s",\n  "imageViews": "%s",\n  "photoTakenTime": {"timestamp": "1551434410"}\n}\n' "$2" "$3" > "$1"
}

FIX="$WORK/fixtures"
# ---- first backup: two Takeout archives (English and Italian account names) + albums by hand
B1="$FIX/backup1"
T1="$B1/takeout-20260101T000000Z-001/Takeout/Google Photos"
T2="$B1/takeout-20260101T000000Z-002/Takeout/Google Foto"
photo "$T1/Paris 2019/IMG_0001.jpg" red "2019:03:01 10:10:10"
sidecar "$T1/Paris 2019/IMG_0001.jpg.json" IMG_0001.jpg 5
mkdir -p "$T1/Photos from 2019"; cp "$T1/Paris 2019/IMG_0001.jpg" "$T1/Photos from 2019/"
video "$T1/Paris 2019/VID_0001.mp4" testsrc
photo "$T2/Paris 2019/IMG_0002.jpg" blue "2019:03:02 11:11:11"
cp "$T1/Paris 2019/IMG_0001.jpg" "$T2/Paris 2019/"                                   # same file in two archives
photo "$T2/Photos from 2019/IMG_0001.jpg" white "2019:06:06 06:06:06"                # same name, other photo
mkdir -p "$T2/Trash"; echo junk > "$T2/Trash/deleted.mp4"
echo '{}' > "$T1/user-generated-memory-titles.json"
# album downloaded by hand (shared album with photos of friends and mine)
cp "$T1/Paris 2019/IMG_0001.jpg" "$B1/Paris 2019/PXL_20190301_101010.jpg" 2>/dev/null || {
    mkdir -p "$B1/Paris 2019"; cp "$T1/Paris 2019/IMG_0001.jpg" "$B1/Paris 2019/PXL_20190301_101010.jpg"; }
cp "$T2/Paris 2019/IMG_0002.jpg" "$B1/Paris 2019/DSC_0002.jpg"
exiftool -q -overwrite_original -Make=Other -GPSLatitude=31 "$B1/Paris 2019/DSC_0002.jpg"   # same pixels, new metadata
photo "$B1/Paris 2019/DSC_0003.jpg" yellow "2019:03:02 11:11:11"                     # burst: same second, other pixels
photo "$B1/Paris 2019/friend.jpg" purple "2019:03:09 09:00:00"
cp "$B1/Paris 2019/friend.jpg" "$B1/Paris 2019/friend(1).jpg"                         # duplicate inside the download
cp "$T1/Paris 2019/VID_0001.mp4" "$B1/Paris 2019/friend_video.mov"
exiftool -q -overwrite_original -Title=edited "$B1/Paris 2019/friend_video.mov"       # same video stream, new metadata
video "$B1/Paris 2019/other_video.mp4" testsrc2                                       # same date/size, other video
photo "$B1/Lisbon 2025/z.jpg" cyan "2025:01:01 00:00:00"

# ---- second backup, one year later
B2="$FIX/backup2"
U1="$B2/takeout-20270101T000000Z-001/Takeout/Google Photos"
mkdir -p "$U1/Paris 2019" "$U1/Photos from 2019"
cp "$T1/Paris 2019/IMG_0001.jpg" "$U1/Paris 2019/"
sidecar "$U1/Paris 2019/IMG_0001.jpg.supplemental-metadata.json" IMG_0001.jpg 42     # renamed sidecar, new views
cp "$T1/Paris 2019/IMG_0001.jpg" "$U1/Photos from 2019/IMG_0001(1).jpg"             # renamed by Google
cp "$T1/Paris 2019/VID_0001.mp4" "$U1/Paris 2019/VID_0001.mp4"
exiftool -q -overwrite_original -Title=edited_on_google "$U1/Paris 2019/VID_0001.mp4"
photo "$U1/Photos from 2027/IMG_2027.jpg" navy "2027:02:02 10:00:00"                # new photo
photo "$B2/Paris 2019/friend_new.jpg" olive "2019:03:10 09:00:00"                     # new photo in shared album
cp "$B1/Paris 2019/friend.jpg" "$B2/Paris 2019/IMG-20190309-WA0001.jpg"               # already there, other name
photo "$B2/Paris 2019/blurry.jpg" gold "2019:03:11 09:00:00"                          # user had rejected it
photo "$B2/Pari 2019/typo.jpg" teal "2019:03:12 09:00:00"                             # typo in album name

# --- helpers -----------------------------------------------------------------
run() {  # impl source archive [options...]   (answers YES to the prompt)
    local impl="$1" src="$2" arch="$3"; shift 3
    local cmd
    if [[ "$impl" == sh ]]; then cmd="bash $(printf '%q ' "$SH" -s "$src" -d "$arch" "$@")"
    else cmd="python3 $(printf '%q ' "$PY" -s "$src" -d "$arch" "$@")"; fi
    script -qec "$cmd" /dev/null <<< "YES" > "$WORK/out_$impl.txt" 2>&1 || true
    sed -i 's/\x1b\[[0-9;]*m//g; s/\r//g' "$WORK/out_$impl.txt"
}
run_dedupe() {  # impl archive mode [options...]
    local impl="$1" arch="$2" mode="$3"; shift 3
    local cmd
    if [[ "$impl" == sh ]]; then cmd="bash $(printf '%q ' "$SH" -d "$arch" --dedupe-folders "$mode" "$@")"
    else cmd="python3 $(printf '%q ' "$PY" -d "$arch" --dedupe-folders "$mode" "$@")"; fi
    script -qec "$cmd" /dev/null <<< "YES" > "$WORK/out_$impl.txt" 2>&1 || true
    sed -i 's/\x1b\[[0-9;]*m//g; s/\r//g' "$WORK/out_$impl.txt"
}
summary() { grep -E "^  (New, added|Already there \(identical|Already there \(same|Rejected by|To review|Errors)" "$WORK/out_$1.txt" | awk -F: '{gsub(/ /,"",$2); split($2,a,"("); printf "%s ", a[1]} END{print ""}'; }
tree_of() { (cd "$1" && find . -type f -not -path './_log/*' -not -path './_index/*' -print0 | LC_ALL=C sort -z | xargs -0 sha256sum); }
last_log() { ls -1t "$1"/_log/*.tsv | head -n1; }
norm_log() { sed "s|$2|ROOT|g; s|$3|ARCH|g" "$1"; }
norm_cache() { cut -f2- "$1" | sed "s|$2|ARCH|g" | LC_ALL=C sort; }

# expected summary: new identical same_content rejected review errors
expect() {  # impl "n i c r v e" description
    local got; got="$(summary "$1")"
    if [[ "$got" == "$2 " ]]; then ok "$1: $3 ($2)"; else ko "$1: $3 (expected '$2', got '$got')"; cat "$WORK/out_$1.txt" | tail -25; fi
}

for impl in sh py; do
    echo "== $impl"
    W="$WORK/$impl"; mkdir -p "$W"; cp -a "$FIX/backup1" "$W/b1"; cp -a "$FIX/backup2" "$W/b2"
    A="$W/archive"

    run "$impl" "$W/b1" "$A"
    check "$impl: dry run does not create the archive" test ! -e "$A"
    expect "$impl" "12 3 2 0 0 0" "dry run, first backup"

    run "$impl" "$W/b1" "$A" --copy
    expect "$impl" "12 3 2 0 0 0" "first backup --copy"
    check "$impl: burst photo kept"                      test -f "$A/Paris 2019/DSC_0003.jpg"
    check "$impl: different video with same date kept"   test -f "$A/Paris 2019/other_video.mp4"
    check "$impl: same name/different photo renamed"     test -f "$A/Photos from 2019/IMG_0001__2.jpg"
    check "$impl: video with new metadata not copied"    test ! -e "$A/Paris 2019/friend_video.mov"
    check "$impl: photo with new metadata not copied"    test ! -e "$A/Paris 2019/DSC_0002.jpg"
    check "$impl: Italian Takeout folder name detected"  test -f "$A/Paris 2019/IMG_0002.jpg"
    check "$impl: downloads untouched"                   test -f "$W/b1/Paris 2019/DSC_0002.jpg"
    check "$impl: cache written"                         test -s "$A/_index/cache.tsv"

    run "$impl" "$W/b1" "$A" --copy
    expect "$impl" "0 15 2 0 0 0" "re-run is idempotent"

    # --dedupe-folders: the same photo is in "Paris 2019" and in "Photos from 2019"
    cp -a "$A" "$W/arch_keep_albums"; cp -a "$A" "$W/arch_keep_years"
    before_tree="$(tree_of "$A")"
    run_dedupe "$impl" "$A" link
    check "$impl: link dry run finds 1 copy" grep -q "Copies to replace with hard links: *1$" "$WORK/out_$impl.txt"
    check "$impl: link dry run touches nothing" test "$(stat -c %h "$A/Photos from 2019/IMG_0001.jpg")" -eq 1
    run_dedupe "$impl" "$A" link --apply
    check "$impl: link: copies are now the same file" test "$(stat -c %i "$A/Photos from 2019/IMG_0001.jpg")" -eq "$(stat -c %i "$A/Paris 2019/IMG_0001.jpg")"
    check "$impl: link: archive content unchanged" test "$before_tree" == "$(tree_of "$A")"
    check "$impl: link: log written" bash -c "ls '$A'/_log/dedupe_link_*.tsv >/dev/null"
    run_dedupe "$impl" "$A" link
    check "$impl: link is idempotent" grep -q "Nothing to do" "$WORK/out_$impl.txt"
    run_dedupe "$impl" "$A" link --apply --copy
    check "$impl: --dedupe-folders refuses --copy" grep -q "cannot be combined" "$WORK/out_$impl.txt"
    run_dedupe "$impl" "$A" wrong
    check "$impl: --dedupe-folders rejects an unknown mode" grep -qiE "must be|invalid choice" "$WORK/out_$impl.txt"

    K="$W/arch_keep_albums"
    run_dedupe "$impl" "$K" keep-albums
    check "$impl: keep-albums dry run lists year folders" grep -qx "      Photos from 2019" "$WORK/out_$impl.txt"
    check "$impl: keep-albums dry run finds 1 copy" grep -q "Copies to set aside: *1 " "$WORK/out_$impl.txt"
    check "$impl: keep-albums dry run touches nothing" test -f "$K/Photos from 2019/IMG_0001.jpg"
    run_dedupe "$impl" "$K" keep-albums --apply
    check "$impl: keep-albums: year copy set aside" test -f "$K/_duplicates/folders/Photos from 2019/IMG_0001.jpg"
    check "$impl: keep-albums: year copy gone" test ! -e "$K/Photos from 2019/IMG_0001.jpg"
    check "$impl: keep-albums: album copy and sidecar kept" test -f "$K/Paris 2019/IMG_0001.jpg" -a -f "$K/Paris 2019/IMG_0001.jpg.json"
    check "$impl: keep-albums: different photo with same name kept" test -f "$K/Photos from 2019/IMG_0001__2.jpg"
    run_dedupe "$impl" "$K" keep-albums
    check "$impl: keep-albums is idempotent" grep -q "Nothing to do" "$WORK/out_$impl.txt"

    Y="$W/arch_keep_years"
    run_dedupe "$impl" "$Y" keep-years --apply
    check "$impl: keep-years: album copy set aside with its sidecar" test -f "$Y/_duplicates/folders/Paris 2019/IMG_0001.jpg" -a -f "$Y/_duplicates/folders/Paris 2019/IMG_0001.jpg.json"
    check "$impl: keep-years: year copy kept" test -f "$Y/Photos from 2019/IMG_0001.jpg"
    check "$impl: keep-years: other album files kept" test -f "$Y/Paris 2019/IMG_0002.jpg" -a -f "$Y/Paris 2019/friend(1).jpg"
    check "$impl: keep-years: no file lost" test "$(find "$Y" -type f -not -path '*/_log/*' -not -path '*/_index/*' | wc -l)" -eq "$(find "$A" -type f -not -path '*/_log/*' -not -path '*/_index/*' | wc -l)"

    run "$impl" "$W/b1" "$A" --copy
    expect "$impl" "0 15 2 0 0 0" "normal run after linking"

    # the user rejected a photo after a previous review
    mkdir -p "$A/_rejected"; cp "$W/b2/Paris 2019/blurry.jpg" "$A/_rejected/blurry.jpg"
    run "$impl" "$W/b2" "$A"
    check "$impl: warns about the album name typo" grep -q '"Pari 2019"  similar to: "Paris 2019"' "$WORK/out_$impl.txt"
    check "$impl: no warning between different years" bash -c "! grep -q '\"Photos from 2027\"  similar' '$WORK/out_$impl.txt'"
    mv "$W/b2/Pari 2019/typo.jpg" "$W/b2/Paris 2019/" && rmdir "$W/b2/Pari 2019"
    run "$impl" "$W/b2" "$A" --copy
    expect "$impl" "3 4 1 1 0 0" "update one year later"
    check "$impl: renamed .json sidecar not duplicated" bash -c "! ls '$A/Paris 2019/' | grep -q supplemental"
    check "$impl: new photo added"                     test -f "$A/Photos from 2027/IMG_2027.jpg"
    check "$impl: rejected photo not proposed again"   test ! -e "$A/Paris 2019/blurry.jpg"

    # --no-content: same-date files that are not byte-identical go to _to_review
    run "$impl" "$W/b1" "$W/archive_nocontent" --copy --no-content
    expect "$impl" "10 3 0 0 4 0" "--no-content sends doubtful cases to review"

    # --move: nothing is lost, duplicates are set aside
    cp -a "$FIX/backup1" "$W/m1"
    before=$(find "$W/m1" -type f | wc -l)
    run "$impl" "$W/m1" "$W/archive_move" --move
    expect "$impl" "12 3 2 0 0 0" "--move"
    after_arch=$(find "$W/archive_move" -type f -not -path '*/_log/*' -not -path '*/_index/*' | wc -l)
    left=$(find "$W/m1" -type f -not -name 'dry_run_*' | wc -l)
    check "$impl: --move loses no file ($before = $after_arch in archive + $left left)" test "$before" -eq "$((after_arch + left))"

    # cancelled prompt touches nothing
    script -qec "$( [[ $impl == sh ]] && echo bash "$SH" || echo python3 "$PY") -s $W/b1 -d $W/archive_cancel --copy" /dev/null <<< "no" >/dev/null 2>&1 || true
    check "$impl: answering 'no' touches nothing" test ! -e "$W/archive_cancel"
done

echo "== bash vs python"
check "same archive content (first backup + update)" diff <(tree_of "$WORK/sh/archive") <(tree_of "$WORK/py/archive")
check "same archive content (--move)" diff <(tree_of "$WORK/sh/archive_move") <(tree_of "$WORK/py/archive_move")
check "same archive content (keep-albums)" diff <(tree_of "$WORK/sh/arch_keep_albums") <(tree_of "$WORK/py/arch_keep_albums")
check "same archive content (keep-years)" diff <(tree_of "$WORK/sh/arch_keep_years") <(tree_of "$WORK/py/arch_keep_years")
check "same archive content (--no-content)" diff <(tree_of "$WORK/sh/archive_nocontent") <(tree_of "$WORK/py/archive_nocontent")
check "same log of the last update" diff \
    <(norm_log "$(last_log "$WORK/sh/archive")" "$WORK/sh" "$WORK/sh/archive") \
    <(norm_log "$(last_log "$WORK/py/archive")" "$WORK/py" "$WORK/py/archive")
check "same cache" diff <(norm_cache "$WORK/sh/archive/_index/cache.tsv" "$WORK/sh/archive") \
                        <(norm_cache "$WORK/py/archive/_index/cache.tsv" "$WORK/py/archive")
# the cache written by one implementation is valid for the other
run py "$WORK/sh/b2" "$WORK/sh/archive" --copy
expect py "0 7 1 1 0 0" "python on an archive built by bash"

echo
echo "passed: $PASS   failed: $FAIL"
(( FAIL == 0 ))
