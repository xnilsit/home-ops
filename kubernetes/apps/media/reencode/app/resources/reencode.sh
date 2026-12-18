#!/usr/bin/env bash
# Re-encodes the Blu-ray remuxes in the library at their own resolution:
# HDR10/Dolby Vision to HEVC with x265, SDR to AV1 with SVT-AV1. Audio,
# subtitles, chapters and attachments are copied unchanged.
#
# Dolby Vision profile 7 becomes single-layer profile 8.1: dovi_tool converts
# the RPU and x265 writes it, the enhancement layer is dropped. HDR10+ is
# carried over with hdr10plus_tool.
#
# The remux is replaced only once the encode passed its checks. The result
# gets the HomeEnc release group, which Recyclarr's "Re-encode" custom format
# scores high enough that Radarr and Sonarr do not upgrade it again. A file
# that fails gets a marker next to it and is skipped until the marker is deleted.
set -euo pipefail

: "${RADARR_URL:?}" "${RADARR_API_KEY:?}" "${SONARR_URL:?}" "${SONARR_API_KEY:?}"
LIBRARY=${LIBRARY:-/media/library}
# Outside the library so Silo never sees a half-written file, but on the same
# volume so moving the result into place is a rename.
WORK_DIR=${WORK_DIR:-/media/.reencode}
# Several jobs share the library; each holds an flock on the file it encodes.
# The lock files are never deleted, deleting one would let two jobs lock the same name.
LOCK_DIR=$WORK_DIR/.locks
# CephFS can drop an flock when its MDS restarts, so an encode also touches a
# heartbeat in its work directory; a fresh one means the file is taken.
HEARTBEAT=.heartbeat
HEARTBEAT_STALE_MIN=5
# List what would be encoded, without encoding anything.
DRY_RUN=${DRY_RUN:-false}
# No new file is started after this many seconds, so the run ends before the
# Job's activeDeadlineSeconds.
RUN_BUDGET=${RUN_BUDGET:-129600}
X265_PRESET=${X265_PRESET:-slow}
X265_CRF=${X265_CRF:-18}
AV1_PRESET=${AV1_PRESET:-4}
AV1_CRF=${AV1_CRF:-23}
# Grain synthesis for live action; animation gets none.
AV1_FILM_GRAIN=${AV1_FILM_GRAIN:-8}
# Threads for x265 and SVT-AV1; defaults to every core the node has.
ENCODER_THREADS=${ENCODER_THREADS:-$(nproc)}
GROUP=HomeEnc
FAILED_SUFFIX=.reencode-failed

log() { echo "$(date '+%F %T') $*"; }

# Whether another job's encode still beats in the work directory.
in_use() { # <work dir>
    [ -n "$(find "$1/$HEARTBEAT" -mmin -"$HEARTBEAT_STALE_MIN" 2>/dev/null)" ]
}

# Kills the ffmpeg that writes this encode's progress file.
stop_encode() {
    local p
    for p in /proc/[0-9]*; do
        tr '\0' '\n' <"$p/cmdline" 2>/dev/null | grep -qxF -- "$WORK/progress" && kill "${p#/proc/}" 2>/dev/null
    done
    return 0
}

arr_api() { # <radarr|sonarr> <path> [json body]
    local url key
    case $1 in
        radarr) url=$RADARR_URL key=$RADARR_API_KEY ;;
        sonarr) url=$SONARR_URL key=$SONARR_API_KEY ;;
    esac
    if [ $# -gt 2 ]; then
        curl -fsS -H "X-Api-Key: $key" -H 'Content-Type: application/json' -d "$3" "$url/api/v3/$2"
    else
        curl -fsS -H "X-Api-Key: $key" "$url/api/v3/$2"
    fi
}

# Runs an arr command and waits for it to finish.
arr_command() { # <radarr|sonarr> <json body>
    local id status
    id=$(arr_api "$1" command "$2" | jq -r .id) || return 1
    for _ in $(seq 120); do
        status=$(arr_api "$1" "command/$id" | jq -r .status) || return 1
        case $status in
            completed) return 0 ;;
            failed | aborted | cancelled | orphaned) return 1 ;;
        esac
        sleep 5
    done
    return 1
}

# Sets ARR, ARR_ID and ANIMATED for the movie or series the file belongs to.
arr_lookup() { # <file>
    local rel=${1#"$LIBRARY"/} endpoint item
    ARR='' ARR_ID='' ANIMATED=false
    case ${rel%%/*} in
        movies) ARR=radarr endpoint=movie ;;
        tv) ARR=sonarr endpoint=series ;;
        *) return 0 ;;
    esac
    item=$(arr_api $ARR $endpoint | jq -c --arg p "$LIBRARY/${1#"$LIBRARY"/}" \
        'first(.[] | select(.path as $d | $p | startswith($d + "/"))) // empty') || item=
    [ -n "$item" ] || return 0
    ARR_ID=$(jq -r .id <<<"$item")
    ANIMATED=$(jq -r '(.genres // [] | index("Animation") != null) or .seriesType == "anime"' <<<"$item")
}

# Rescans so the arr swaps the remux for the encode, then renames the encode
# to the naming scheme. The rename also fires the arr's Silo webhook.
arr_refresh() { # <file>
    arr_lookup "$1"
    if [ -z "$ARR_ID" ]; then
        log "not in Radarr or Sonarr, no rescan"
        return 0
    fi
    local rescan rename
    case $ARR in
        radarr) rescan="{\"name\":\"RescanMovie\",\"movieId\":$ARR_ID}" rename="{\"name\":\"RenameMovie\",\"movieIds\":[$ARR_ID]}" ;;
        sonarr) rescan="{\"name\":\"RescanSeries\",\"seriesId\":$ARR_ID}" rename="{\"name\":\"RenameSeries\",\"seriesIds\":[$ARR_ID]}" ;;
    esac
    if arr_command $ARR "$rescan" && arr_command $ARR "$rename"; then
        log "$ARR rescanned and renamed $ARR_ID"
    else
        log "WARNING: $ARR rescan/rename of $ARR_ID failed"
    fi
}

# The remux's name with the remux quality and the release group swapped out.
encoded_name() { # <file name>
    local name
    name=$(sed -E 's/Remux-([0-9]+p)/Bluray-\1/; s/ Remux//; s/[. ][Rr][Ee][Mm][Uu][Xx]//' <<<"$1")
    # A group starts with a letter, so a trailing "-1080p" stays part of the name.
    if [[ $name =~ -[A-Za-z][A-Za-z0-9]*\.mkv$ ]]; then
        echo "${name%-*}-$GROUP.mkv"
    else
        echo "${name%.mkv}-$GROUP.mkv"
    fi
}

# Logs the encode's progress every 10 minutes from ffmpeg's -progress file, and
# stops the encode once the remux is gone, such as when the arr upgraded it.
progress_logger() { # <progress file> <duration in seconds>
    local us fps
    while sleep 600; do
        if [ ! -e "$SRC" ]; then
            log "$NAME: the remux was deleted, stopping the encode"
            stop_encode
            return 0
        fi
        us=$(grep '^out_time_us=' "$1" 2>/dev/null | tail -n 1 | cut -d= -f2) || continue
        fps=$(grep '^fps=' "$1" | tail -n 1 | cut -d= -f2)
        [[ $us =~ ^[0-9]+$ ]] || continue
        log "$NAME: $(awk -v u="$us" -v d="$2" 'BEGIN { printf "%.1f", u / 10000 / d }')% at $fps fps"
    done
}

die() {
    log "$NAME: $*"
    echo "$*" >>"$WORK/error.log"
    exit 1
}

skip() { # <reason>
    log "$NAME: skipped for good, $1"
    echo "$1; delete this file to retry." >"$MARKER"
    rm -rf "$WORK"
    exit 0
}

encode_hevc() {
    local dv_profile md cll rc frames rpu_frames
    local -a x265=(--input - --y4m --output "$WORK/video.hevc" --no-progress
        --preset "$X265_PRESET" --crf "$X265_CRF" --output-depth 10 --profile main10
        --no-sao --aq-mode 3 --range limited --pools "$ENCODER_THREADS")
    [ "$PRIM" = null ] || x265+=(--colorprim "$PRIM")
    [ "$TRC" = null ] || x265+=(--transfer "$TRC")
    [ "$MATRIX" = null ] || x265+=(--colormatrix "$MATRIX")

    if [ "$TRC" = smpte2084 ]; then
        x265+=(--hdr10 --hdr10-opt --repeat-headers)
        # x265 wants the chromaticities in 0.00002 and the luminance in 0.0001 units.
        md=$(jq -r 'def v(f): f | split("/") | (.[0] | tonumber) / (.[1] | tonumber);
            first(.frames[0].side_data_list[]? | select(.side_data_type == "Mastering display metadata"))
            | "G(\(v(.green_x) * 50000 | round),\(v(.green_y) * 50000 | round))"
            + "B(\(v(.blue_x) * 50000 | round),\(v(.blue_y) * 50000 | round))"
            + "R(\(v(.red_x) * 50000 | round),\(v(.red_y) * 50000 | round))"
            + "WP(\(v(.white_point_x) * 50000 | round),\(v(.white_point_y) * 50000 | round))"
            + "L(\(v(.max_luminance) * 10000 | round),\(v(.min_luminance) * 10000 | round))"' <<<"$FRAME")
        cll=$(jq -r 'first(.frames[0].side_data_list[]? | select(.side_data_type == "Content light level metadata"))
            | "\(.max_content),\(.max_average)"' <<<"$FRAME")
        [ -z "$md" ] || x265+=(--master-display "$md")
        [ -z "$cll" ] || x265+=(--max-cll "$cll")
    fi

    dv_profile=$(jq -r 'first(.side_data_list[]? | select(.side_data_type == "DOVI configuration record")) | .dv_profile' <<<"$VIDEO")
    if [ -n "$dv_profile" ]; then
        # Profile 5 has no HDR10 base layer to encode.
        case $dv_profile in 7 | 8) ;; *) skip "Dolby Vision profile $dv_profile is not supported" ;; esac
        log "$NAME: extracting the Dolby Vision RPU (profile $dv_profile)"
        local -a mode=()
        [ "$dv_profile" != 7 ] || mode=(-m 2)
        ffmpeg -nostdin -v error -i "$SRC" -map 0:V:0 -c:v copy -bsf:v hevc_mp4toannexb -f hevc - |
            dovi_tool "${mode[@]}" extract-rpu - -o "$WORK/rpu.bin" >>"$WORK/error.log" 2>&1 ||
            die "dovi_tool could not extract the RPU"
        # Dolby Vision requires VBV; these are the level 5.1 high tier maximums.
        x265+=(--dolby-vision-profile 8.1 --dolby-vision-rpu "$WORK/rpu.bin" --vbv-maxrate 160000 --vbv-bufsize 160000)
    fi

    # hdr10plus_tool gives up early on a stream without HDR10+, which breaks ffmpeg's pipe.
    if [ "$CODEC" = hevc ] && ffmpeg -nostdin -v quiet -i "$SRC" -map 0:V:0 -c:v copy -bsf:v hevc_mp4toannexb -f hevc - |
        hdr10plus_tool extract - -o "$WORK/hdr10plus.json" >/dev/null 2>&1; then
        log "$NAME: carrying over HDR10+"
        x265+=(--dhdr10-info "$WORK/hdr10plus.json")
    fi

    log "$NAME: encoding to HEVC (x265 $X265_PRESET, crf $X265_CRF${dv_profile:+, Dolby Vision 8.1})"
    progress_logger "$WORK/progress" "$DURATION" 9>&- &
    rc=0
    nice -n 10 ffmpeg -nostdin -v error -progress "$WORK/progress" -stats_period 30 -i "$SRC" -map 0:V:0 \
        -fps_mode passthrough -pix_fmt yuv420p10le -strict -1 -f yuv4mpegpipe - |
        nice -n 10 x265 "${x265[@]}" 2>"$WORK/x265.log" || rc=$?
    kill $! 2>/dev/null || true
    tail -n 3 "$WORK/x265.log"
    [ -e "$SRC" ] || die "the remux was deleted during the encode"
    [ $rc -eq 0 ] || { tail -n 20 "$WORK/x265.log" >>"$WORK/error.log"; die "x265 failed (exit $rc)"; }

    if [ -n "$dv_profile" ]; then
        frames=$(grep -o 'encoded [0-9]* frames' "$WORK/x265.log" | grep -o '[0-9]*')
        rpu_frames=$(dovi_tool info -i "$WORK/rpu.bin" --summary | sed -n 's/^ *Frames: *\([0-9]*\).*/\1/p')
        [ "$frames" = "$rpu_frames" ] || die "x265 encoded $frames frames but the RPU has $rpu_frames"
    fi

    # Raw HEVC carries no timestamps, so mkvmerge needs the frame rate.
    rc=0
    mkvmerge -q -o "$WORK/out.mkv" --language "0:$LANG_TAG" --default-duration "0:${FPS}p" "$WORK/video.hevc" \
        --no-video "$SRC" >>"$WORK/error.log" 2>&1 || rc=$?
    # Exit 1 is warnings only.
    [ $rc -le 1 ] || die "mkvmerge failed (exit $rc)"
    rm -f "$WORK/video.hevc"
}

encode_av1() {
    local grain=$AV1_FILM_GRAIN rc
    local -a color=()
    [ "$ANIMATED" != true ] || grain=0
    # Untagged HD Blu-ray video is BT.709; say so rather than leave players to guess.
    [ "$MATRIX" != null ] || color=(-vf setparams=color_primaries=bt709:color_trc=bt709:colorspace=bt709)
    log "$NAME: encoding to AV1 (SVT-AV1 preset $AV1_PRESET, crf $AV1_CRF, film grain $grain)"
    progress_logger "$WORK/progress" "$DURATION" 9>&- &
    rc=0
    nice -n 10 ffmpeg -nostdin -v error -progress "$WORK/progress" -stats_period 30 -i "$SRC" -map 0:V:0 \
        -threads "$ENCODER_THREADS" -map_metadata -1 -map_chapters -1 -fps_mode passthrough \
        "${color[@]}" -c:v libsvtav1 -preset "$AV1_PRESET" -crf "$AV1_CRF" -pix_fmt yuv420p10le \
        -svtav1-params "tune=0:film-grain=$grain" "$WORK/video.mkv" 2>>"$WORK/error.log" || rc=$?
    kill $! 2>/dev/null || true
    [ -e "$SRC" ] || die "the remux was deleted during the encode"
    [ $rc -eq 0 ] || die "ffmpeg failed (exit $rc)"

    rc=0
    mkvmerge -q -o "$WORK/out.mkv" --language "0:$LANG_TAG" "$WORK/video.mkv" --no-video "$SRC" >>"$WORK/error.log" 2>&1 || rc=$?
    [ $rc -le 1 ] || die "mkvmerge failed (exit $rc)"
    rm -f "$WORK/video.mkv"
}

verify() {
    local out_info out_dur count_src count_out dv
    out_info=$(ffprobe -v error -show_streams -show_format -of json "$WORK/out.mkv") || die "ffprobe cannot read the result"
    out_dur=$(jq -r '.format.duration' <<<"$out_info")
    awk -v a="$DURATION" -v b="$out_dur" 'BEGIN { exit !(a - b < 1 && b - a < 1) }' ||
        die "the result runs ${out_dur}s, the remux ${DURATION}s"
    for type in audio subtitle; do
        count_src=$(jq --arg t $type '[.streams[] | select(.codec_type == $t)] | length' <<<"$INFO")
        count_out=$(jq --arg t $type '[.streams[] | select(.codec_type == $t)] | length' <<<"$out_info")
        [ "$count_src" = "$count_out" ] || die "the result has $count_out $type tracks, the remux $count_src"
    done
    if jq -e 'any(.side_data_list[]?; .side_data_type == "DOVI configuration record")' <<<"$VIDEO" >/dev/null; then
        dv=$(jq -r 'first(.streams[] | select(.codec_type == "video")) | first(.side_data_list[]? | select(.side_data_type == "DOVI configuration record")) | .dv_profile' <<<"$out_info")
        [ "$dv" = 8 ] || die "the result lost Dolby Vision"
    fi
    [ "$(stat -c %s "$WORK/out.mkv")" -lt "$SIZE" ] || skip "the encode came out no smaller than the remux"
}

# Moves the encode into place and deletes the remux. Sidecar files named after
# the remux, such as Bazarr's subtitles, are renamed along.
replace() {
    local new stem new_stem f
    new=$(encoded_name "$NAME")
    mv "$WORK/out.mkv" "$DIR/$new"
    rm -f "$SRC"
    stem=${NAME%.mkv} new_stem=${new%.mkv}
    for f in "$DIR/$stem".*; do
        [ -e "$f" ] || continue
        mv "$f" "$DIR/$new_stem${f#"$DIR/$stem"}"
    done
    log "$NAME: replaced by $new, $((SIZE / 1073741824)) GiB -> $(($(stat -c %s "$DIR/$new") / 1073741824)) GiB"
    arr_refresh "$DIR/$new"
}

# Runs in a background subshell, so errexit applies and exit leaves only it.
# The main loop prepares the empty work directory and its heartbeat.
process() { # <file>
    SRC=$1 DIR=$(dirname "$1") NAME=$(basename "$1")
    MARKER=$DIR/.$NAME$FAILED_SUFFIX
    WORK=$WORK_DIR/$NAME
    SIZE=$(stat -c %s "$SRC")

    INFO=$(ffprobe -v error -show_streams -show_format -of json "$SRC")
    VIDEO=$(jq -c 'first(.streams[] | select(.codec_type == "video" and .disposition.attached_pic != 1))' <<<"$INFO")
    FRAME=$(ffprobe -v error -read_intervals '%+#1' -select_streams V:0 -show_frames -show_entries frame=side_data_list -of json "$SRC")
    CODEC=$(jq -r .codec_name <<<"$VIDEO")
    PRIM=$(jq -r .color_primaries <<<"$VIDEO")
    TRC=$(jq -r .color_transfer <<<"$VIDEO")
    MATRIX=$(jq -r .color_space <<<"$VIDEO")
    FPS=$(jq -r .r_frame_rate <<<"$VIDEO")
    LANG_TAG=$(jq -r '.tags.language // "und"' <<<"$VIDEO")
    DURATION=$(jq -r .format.duration <<<"$INFO")
    local height field hdr=false
    height=$(jq -r .height <<<"$VIDEO")
    field=$(jq -r '.field_order // "progressive"' <<<"$VIDEO")

    case $field in progressive | unknown) ;; *) skip "the video is interlaced ($field)" ;; esac
    if [ "$TRC" = smpte2084 ] || [ "$TRC" = arib-std-b67 ] ||
        jq -e 'any(.side_data_list[]?; .side_data_type == "DOVI configuration record")' <<<"$VIDEO" >/dev/null; then
        hdr=true
    fi
    arr_lookup "$SRC"
    log "$NAME: $CODEC ${height}p, $([ $hdr = true ] && echo HDR || echo SDR), $((SIZE / 1073741824)) GiB, ${ARR:-no arr}${ARR_ID:+ $ARR_ID}$([ "$ANIMATED" = true ] && echo ", animated")"
    [ "$DRY_RUN" != true ] || exit 0

    # The remux stays until the encode is in place; the intermediate stream
    # and the muxed result are each smaller than the remux.
    local free_kib need_kib
    free_kib=$(df -Pk "$WORK_DIR" | awk 'NR == 2 { print $4 }')
    need_kib=$((SIZE / 1024 + 20 * 1048576))
    if [ "$free_kib" -lt "$need_kib" ]; then
        log "$NAME: skipped for now, $((free_kib / 1048576)) GiB free but $((need_kib / 1048576)) GiB needed"
        exit 0
    fi

    if [ $hdr = true ]; then encode_hevc; else encode_av1; fi
    verify
    replace
    rm -rf "$WORK"
}

if [ -n "${NODE_NAME:-}" ]; then
    # Staggers the jobs on different nodes; the locks keep them apart regardless.
    delay=$(($(cksum <<<"$NODE_NAME" | cut -d' ' -f1) % 120))
    log "waiting ${delay}s before starting (node $NODE_NAME)"
    sleep "$delay"
fi

mkdir -p "$LOCK_DIR"
# A work directory whose lock is free and whose heartbeat is stale is left over
# from a killed run.
for work in "$WORK_DIR"/*; do
    [ -d "$work" ] || continue
    exec 9>"$LOCK_DIR/$(basename "$work").lock"
    if flock -n 9 && ! in_use "$work"; then rm -rf "$work"; fi
    exec 9>&-
done

start=$(date +%s)
failed=0
# Smallest first. -mmin: leave files alone while they are still being imported.
find "$LIBRARY/movies" "$LIBRARY/tv" -type f -iname '*remux*.mkv' -mmin +60 -printf '%s\t%p\n' |
    sort -n | cut -f2- >/tmp/candidates
log "$(wc -l </tmp/candidates) remuxes in the library"
while IFS= read -r file; do
    if [ $(($(date +%s) - start)) -gt "$RUN_BUDGET" ]; then
        log "run budget used up, the rest waits for the next run"
        break
    fi
    name=$(basename "$file")
    [[ $name != *-$GROUP.mkv ]] || continue
    # Held by process and released once the file is replaced or marked failed.
    exec 9>"$LOCK_DIR/$name.lock"
    if ! flock -n 9; then
        exec 9>&-
        continue
    fi
    # Another job may have replaced or failed the file since the list was made.
    if [ ! -e "$file" ] || [ -e "$(dirname "$file")/.$name$FAILED_SUFFIX" ]; then
        exec 9>&-
        continue
    fi
    if in_use "$WORK_DIR/$name"; then
        log "$name: lock was free but another job's heartbeat is fresh, skipped"
        exec 9>&-
        continue
    fi
    # A hardlink to a seeding download would keep the remux on disk anyway.
    if [ "$(stat -c %h "$file")" -gt 1 ]; then
        log "$name: skipped for now, still hardlinked to a download"
        exec 9>&-
        continue
    fi
    work=$WORK_DIR/$name
    rm -rf "$work"
    mkdir -p "$work"
    # Beats from before the probing until the file is done. It keeps going
    # through failed touches, a CephFS hiccup must not disarm it; touch -c
    # never recreates the file once the work directory is gone.
    touch "$work/$HEARTBEAT"
    (while sleep 60; do touch -c "$work/$HEARTBEAT" 2>/dev/null; done) 9>&- &
    heartbeat_pid=$!
    process "$file" &
    if ! wait $!; then
        failed=1
        # A remux that is gone needs no marker.
        if [ -e "$file" ]; then
            {
                echo "Re-encode failed on $(date '+%F %T'); delete this file to retry."
                tail -n 30 "$work/error.log" 2>/dev/null || true
            } >"$(dirname "$file")/.$name$FAILED_SUFFIX"
        fi
    fi
    kill "$heartbeat_pid" 2>/dev/null || true
    # Also clears what a dry run or a file skipped for space leaves behind.
    rm -rf "$work"
    exec 9>&-
done </tmp/candidates
exit $failed
