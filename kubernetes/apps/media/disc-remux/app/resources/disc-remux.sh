#!/bin/sh
# Remuxes the main title of every Blu-ray/DVD disc image (.iso) and disc
# folder (BDMV) in the movie library into a single MKV, which Silo can catalog
# (it skips discs), then has Radarr pick the MKV up in place of the disc.
#
# MakeMKV rather than ffmpeg: it reads the disc's playlists, so audio and
# subtitle languages, chapters and the Dolby Vision enhancement layer survive.
# ffmpeg's bluray: input drops all three.
#
# The disc is deleted only once MakeMKV succeeded and the MKV is in place. A
# disc that fails gets a marker file in its movie folder and is skipped until
# the marker is deleted.
set -eu

: "${RADARR_URL:?}" "${RADARR_API_KEY:?}"
LIBRARY=${LIBRARY:-/media/library/movies}
# Outside the library so Silo never sees a half-written MKV, but on the same
# volume so moving the result into place is a rename.
WORK_DIR=${WORK_DIR:-/media/.disc-remux}
# Stop after picking the title, without writing or deleting anything.
DRY_RUN=${DRY_RUN:-false}
# Titles shorter than this are extras, trailers and menus.
MIN_LENGTH=1800
FAILED_MARKER=.disc-remux-failed
MAKEMKVCON=/opt/makemkv/bin/makemkvcon

export HOME=/tmp/home
mkdir -p "$HOME/.MakeMKV"
conf=$HOME/.MakeMKV/settings.conf
# Selection: every track, minus the AC-3/DTS cores MakeMKV splits out of
# TrueHD/DTS-HD tracks and the 3D MVC video stream.
cat >"$conf" <<EOF
app_DataDir = "$HOME/data"
app_UpdateEnable = "0"
app_DefaultSelectionString = "+sel:all,-sel:(havecore|mvcvideo)"
EOF
# The free beta key, rotated monthly on the MakeMKV forum.
/opt/makemkv/bin/makemkv-update-beta-key "$conf"

log() { echo "$(date '+%F %T') $*"; }

radarr_get() {
    wget -qO- --header "X-Api-Key: $RADARR_API_KEY" "$RADARR_URL/api/v3/$1"
}

radarr_post() {
    wget -qO- --header "X-Api-Key: $RADARR_API_KEY" \
        --header "Content-Type: application/json" --post-data "$2" "$RADARR_URL/api/v3/$1"
}

# Runs a Radarr command and waits for it to finish.
radarr_command() { # <json body>
    id=$(radarr_post command "$1" | tr -d ' \n' | grep -o '"id":[0-9]*' | tail -n 1 | cut -d: -f2)
    [ -n "$id" ] || return 1
    i=0
    while [ $i -lt 120 ]; do
        status=$(radarr_get "command/$id" | tr -d ' \n' | grep -o '"status":"[a-z]*"' | cut -d'"' -f4)
        case $status in
            completed) return 0 ;;
            failed | aborted | cancelled | orphaned) return 1 ;;
        esac
        sleep 5
        i=$((i + 1))
    done
    return 1
}

# Rescans the movie so Radarr drops the disc and imports the MKV, then renames
# the MKV to the naming scheme. The rename also fires Radarr's Silo webhook.
radarr_refresh() { # <movie dir>
    tmdb_id=$(basename "$1" | sed -n 's/.*\[tmdbid-\([0-9]*\)\].*/\1/p')
    if [ -z "$tmdb_id" ]; then
        log "no tmdbid in folder name, leaving the rescan to Radarr's schedule"
        return 0
    fi
    movie=$(radarr_get "movie?tmdbId=$tmdb_id" | tr -d ' \n')
    movie_id=$(echo "$movie" | grep -o '"movieId":[0-9]*' | head -n 1 | cut -d: -f2)
    [ -n "$movie_id" ] || movie_id=$(echo "$movie" | grep -o '"id":[0-9]*' | tail -n 1 | cut -d: -f2)
    if [ -z "$movie_id" ]; then
        log "movie tmdbid-$tmdb_id not in Radarr"
        return 0
    fi
    radarr_command "{\"name\":\"RescanMovie\",\"movieId\":$movie_id}" &&
        radarr_command "{\"name\":\"RenameMovie\",\"movieIds\":[$movie_id]}" &&
        log "Radarr rescanned and renamed movie $movie_id" ||
        log "WARNING: Radarr rescan/rename of movie $movie_id failed"
}

# Prints "<title index> <size in bytes> <video height>" of the longest title.
# On a tie the first one wins: the alternatives are usually the same cut with
# localized credits.
pick_title() { # <makemkv source>
    "$MAKEMKVCON" -r --minlength=$MIN_LENGTH info "$1" </dev/null | awk -F, '
        /^TINFO:/ {
            t = substr($1, 7) + 0
            v = $4; gsub(/"/, "", v)
            if ($2 == 9) { n = split(v, hms, ":"); len[t] = hms[1] * 3600 + hms[2] * 60 + hms[3] }
            if ($2 == 11) size[t] = v
        }
        /^SINFO:/ {
            t = substr($1, 7) + 0
            if ($2 == 0 && $3 == 19) { v = $5; gsub(/"/, "", v); split(v, wh, "x"); height[t] = wh[2] }
        }
        END {
            best = -1
            for (t in len)
                if (best < 0 || len[t] > len[best] || (len[t] == len[best] && t + 0 < best + 0)) best = t
            if (best >= 0) print best, size[best], height[best]
        }'
}

remux() { # <disc path>
    disc=$1
    rel=${disc#"$LIBRARY"/}
    movie_dir=$LIBRARY/${rel%%/*}
    movie=$(basename "$movie_dir")
    [ ! -e "$movie_dir/$FAILED_MARKER" ] || return 0

    group=
    case $disc in
        *.[iI][sS][oO])
            src="iso:$disc"
            group=$(basename "$disc" | sed -n 's/.*\]\(-[A-Za-z0-9]*\)\.[iI][sS][oO]$/\1/p')
            ;;
        *)
            src="file:$(dirname "$disc")"
            ;;
    esac
    log "$movie: reading $disc"

    set -- $(pick_title "$src")
    if [ $# -lt 2 ]; then
        log "$movie: no title of at least ${MIN_LENGTH}s found"
        [ "$DRY_RUN" = true ] ||
            echo "no title of at least ${MIN_LENGTH}s found in $disc; delete this file to retry." >"$movie_dir/$FAILED_MARKER"
        return 1
    fi
    title=$1 size=$2 height=${3:-0}
    if [ "$height" -ge 2160 ]; then
        quality=Remux-2160p
    elif [ "$height" -ge 1080 ]; then
        quality=Remux-1080p
    else
        quality=DVD
    fi
    log "$movie: title $title, ${height}p, $((size / 1073741824)) GiB"
    [ "$DRY_RUN" != true ] || return 0

    # The disc stays until the MKV is in place, so both need to fit, plus slack.
    free_kib=$(df -Pk "$LIBRARY" | awk 'NR == 2 { print $4 }')
    need_kib=$((size / 1024 + 20 * 1048576))
    if [ "$free_kib" -lt "$need_kib" ]; then
        log "$movie: skipped, $((free_kib / 1048576)) GiB free but $((need_kib / 1048576)) GiB needed"
        return 0
    fi

    out=$WORK_DIR/$movie
    rm -rf "$out"
    mkdir -p "$out"
    rc=0
    "$MAKEMKVCON" -r --noscan --minlength=$MIN_LENGTH mkv "$src" "$title" "$out" </dev/null >/tmp/makemkv.log 2>&1 || rc=$?
    grep '^MSG:' /tmp/makemkv.log | cut -d'"' -f2 | tail -n 5

    # MSG:5036 is "Copy complete. N titles saved.", 5037 the same with "M failed".
    # The size estimate counts the TrueHD/DTS-HD cores left out above (Dune:
    # 76 of 95 GB), so the size check only catches a truncated file.
    set -- "$out"/*.mkv
    written=0
    [ ! -f "$1" ] || written=$(stat -c %s "$1")
    if [ $rc -ne 0 ] || [ $# -ne 1 ] || [ "$written" -lt $((size / 2)) ] ||
        ! grep -q '^MSG:5036,' /tmp/makemkv.log || grep -q '^MSG:5037,' /tmp/makemkv.log; then
        log "$movie: remux failed (exit $rc, $# files, $written of $size bytes)"
        {
            echo "makemkvcon exit $rc, $# files, $written of $size bytes; delete this file to retry."
            grep '^MSG:' /tmp/makemkv.log | cut -d'"' -f2 | tail -n 20
        } >"$movie_dir/$FAILED_MARKER"
        rm -rf "$out"
        return 1
    fi

    mv "$1" "$movie_dir/$movie - [$quality]$group.mkv"
    rmdir "$out"
    case $disc in
        *.[iI][sS][oO]) rm -f "$disc" ;;
        *)
            disc_root=$(dirname "$disc")
            if [ "$disc_root" = "$movie_dir" ]; then
                rm -rf "$movie_dir/BDMV" "$movie_dir/CERTIFICATE"
            else
                rm -rf "$disc_root"
            fi
            ;;
    esac
    log "$movie: remuxed to $movie - [$quality]$group.mkv, disc deleted"
    radarr_refresh "$movie_dir"
}

failed=0
# -mmin: leave discs alone while they are still being imported.
find "$LIBRARY" -mindepth 2 -mmin +10 \( -type f -iname '*.iso' -o -type d -name BDMV \) >/tmp/discs
while IFS= read -r disc; do
    remux "$disc" || failed=1
done </tmp/discs
rmdir "$WORK_DIR" 2>/dev/null || true
exit $failed
