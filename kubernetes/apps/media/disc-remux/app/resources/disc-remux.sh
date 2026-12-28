#!/bin/sh
# Remuxes Blu-ray/DVD disc images (.iso) and disc folders (BDMV), which Silo
# skips, into MKVs:
#
# - Movies: the main title of every disc in the movie library becomes a single
#   MKV, and Radarr picks it up in place of the disc.
# - Shows: Sonarr cannot import a disc (one disc, many episodes), so season
#   discs are dropped into DROP_DIR/<show [tvdbid-N]>/ instead. The episode
#   titles of a season, in disc and title order, are imported into Sonarr as
#   that season's episodes, but only when their count and runtimes match
#   Sonarr's. A disc whose path says bonus/extras becomes the show's Extras/.
#
# MakeMKV rather than ffmpeg: it reads the disc's playlists, so audio and
# subtitle languages, chapters and the Dolby Vision enhancement layer survive.
# ffmpeg's bluray: input drops all three.
#
# A disc is deleted only once its MKVs are in place. A movie or show that
# fails gets a marker file in its folder and is skipped until the marker is
# deleted.
set -eu

: "${RADARR_URL:?}" "${RADARR_API_KEY:?}" "${SONARR_URL:?}" "${SONARR_API_KEY:?}"
LIBRARY=${LIBRARY:-/media/library/movies}
DROP_DIR=${DROP_DIR:-/media/downloads/discs-tv}
# Outside the library so Silo never sees a half-written MKV, but on the same
# volume so moving the result into place is a rename.
WORK_DIR=${WORK_DIR:-/media/.disc-remux}
# Stop after picking the titles, without writing or deleting anything.
DRY_RUN=${DRY_RUN:-false}
# Titles shorter than these are extras, trailers and menus.
MIN_LENGTH=1800
EPISODE_MIN_LENGTH=600
BONUS_MIN_LENGTH=60
# Smaller titles are stills and menu loops.
MIN_TITLE_BYTES=52428800
FAILED_MARKER=.disc-remux-failed
MAKEMKVCON=/opt/makemkv/bin/makemkvcon

export HOME=/tmp/home
mkdir -p "$HOME/.MakeMKV"
conf=$HOME/.MakeMKV/settings.conf
# Selection: every track but the 3D MVC video stream. Not -sel:havecore: it
# matches the TrueHD/DTS-HD tracks themselves (they "have" a core), and
# dropped every Atmos track from the first two discs.
cat >"$conf" <<EOF
app_DataDir = "$HOME/data"
app_UpdateEnable = "0"
app_DefaultSelectionString = "+sel:all,-sel:mvcvideo"
EOF
# The free beta key, rotated monthly on the MakeMKV forum.
/opt/makemkv/bin/makemkv-update-beta-key "$conf"

log() { echo "$(date '+%F %T') $*"; }

arr_get() { # <base url> <api key> <path>
    wget -qO- --header "X-Api-Key: $2" "$1/api/v3/$3"
}

arr_post() { # <base url> <api key> <path> <json body>
    wget -qO- --header "X-Api-Key: $2" \
        --header "Content-Type: application/json" --post-data "$4" "$1/api/v3/$3"
}

# Runs an *arr command and waits for it to finish.
arr_command() { # <base url> <api key> <json body>
    id=$(arr_post "$1" "$2" command "$3" | tr -d ' \n' | grep -o '"id":[0-9]*' | tail -n 1 | cut -d: -f2)
    [ -n "$id" ] || return 1
    i=0
    while [ $i -lt 120 ]; do
        status=$(arr_get "$1" "$2" "command/$id" | tr -d ' \n' | grep -o '"status":"[a-z]*"' | cut -d'"' -f4)
        case $status in
            completed) return 0 ;;
            failed | aborted | cancelled | orphaned) return 1 ;;
        esac
        sleep 5
        i=$((i + 1))
    done
    return 1
}

radarr_get() { arr_get "$RADARR_URL" "$RADARR_API_KEY" "$1"; }
radarr_command() { arr_command "$RADARR_URL" "$RADARR_API_KEY" "$1"; }
sonarr_get() { arr_get "$SONARR_URL" "$SONARR_API_KEY" "$1"; }
sonarr_command() { arr_command "$SONARR_URL" "$SONARR_API_KEY" "$1"; }

json_escape() {
    printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}

# The makemkv source of a disc: the image, or the folder holding BDMV.
disc_source() { # <disc path>
    case $1 in
        *.[iI][sS][oO]) echo "iso:$1" ;;
        *) echo "file:$(dirname "$1")" ;;
    esac
}

# Deletes a disc: the image, or the BDMV folder with its disc root, unless
# that root is <keep>.
delete_disc() { # <disc path> <keep>
    case $1 in
        *.[iI][sS][oO]) rm -f "$1" ;;
        *)
            disc_root=$(dirname "$1")
            if [ "$disc_root" = "$2" ]; then
                rm -rf "$2/BDMV" "$2/CERTIFICATE"
            else
                rm -rf "$disc_root"
            fi
            ;;
    esac
}

# Remuxes one title into the new directory <out> and sets mkv_file to the MKV,
# or mkv_error to why it failed. <min length> must be the one the title was
# listed with: makemkv numbers only the titles it keeps.
makemkv_title() { # <source> <min length> <title> <out> <expected bytes>
    mkv_file='' mkv_error=''
    rm -rf "$4"
    mkdir -p "$4"
    rc=0
    "$MAKEMKVCON" -r --noscan --minlength="$2" mkv "$1" "$3" "$4" </dev/null >/tmp/makemkv.log 2>&1 || rc=$?
    grep '^MSG:' /tmp/makemkv.log | cut -d'"' -f2 | tail -n 5

    # MSG:5036 is "Copy complete. N titles saved.", 5037 the same with "M failed".
    # The size check only catches a truncated file.
    set -- "$4" "$5" "$4"/*.mkv
    written=0
    [ ! -f "$3" ] || written=$(stat -c %s "$3")
    if [ $rc -ne 0 ] || [ $# -ne 3 ] || [ "$written" -lt $(($2 / 2)) ] ||
        ! grep -q '^MSG:5036,' /tmp/makemkv.log || grep -q '^MSG:5037,' /tmp/makemkv.log; then
        mkv_error="makemkvcon exit $rc, $(($# - 2)) files, $written of $2 bytes
$(grep '^MSG:' /tmp/makemkv.log | cut -d'"' -f2 | tail -n 20)"
        rm -rf "$1"
        return 1
    fi
    mkv_file=$3
}

# Fails when fewer than <bytes> plus 20 GiB of slack are free. The parent,
# as WORK_DIR only exists while a remux runs.
has_space() { # <bytes>
    free_kib=$(df -Pk "$(dirname "$WORK_DIR")" | awk 'NR == 2 { print $4 }')
    if [ -z "$free_kib" ]; then
        log "ERROR: cannot read the free space of $(dirname "$WORK_DIR")"
        exit 1
    fi
    need_kib=$(($1 / 1024 + 20 * 1048576))
    [ "$free_kib" -ge "$need_kib" ] && return 0
    log "skipped: $((free_kib / 1048576)) GiB free but $((need_kib / 1048576)) GiB needed"
    return 1
}

## Movies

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

remux_movie() { # <disc path>
    disc=$1
    rel=${disc#"$LIBRARY"/}
    movie_dir=$LIBRARY/${rel%%/*}
    movie=$(basename "$movie_dir")
    [ ! -e "$movie_dir/$FAILED_MARKER" ] || return 0

    src=$(disc_source "$disc")
    group=
    case $disc in
        *.[iI][sS][oO]) group=$(basename "$disc" | sed -n 's/.*\]\(-[A-Za-z0-9]*\)\.[iI][sS][oO]$/\1/p') ;;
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

    # The disc stays until the MKV is in place, so both need to fit.
    has_space "$size" || return 0

    if ! makemkv_title "$src" $MIN_LENGTH "$title" "$WORK_DIR/$movie" "$size"; then
        log "$movie: remux failed"
        echo "$mkv_error; delete this file to retry." >"$movie_dir/$FAILED_MARKER"
        return 1
    fi

    mv "$mkv_file" "$movie_dir/$movie - [$quality]$group.mkv"
    rmdir "$WORK_DIR/$movie"
    delete_disc "$disc" "$movie_dir"
    log "$movie: remuxed to $movie - [$quality]$group.mkv, disc deleted"
    radarr_refresh "$movie_dir"
}

## Shows

# Prints "<title index> <seconds> <bytes> <video height> <audio languages>"
# for each title of at least <min length>, in makemkv's order. Drops stills,
# titles that repeat another's segments, and play-all titles: those whose
# segments hold two or more other titles.
list_titles() { # <makemkv source> <min length>
    "$MAKEMKVCON" -r --minlength="$2" info "$1" </dev/null | awk -F, -v min_bytes=$MIN_TITLE_BYTES '
        function value(line, skip) {
            while (skip-- > 0) sub(/^[^,]*,/, "", line)
            gsub(/"/, "", line)
            return line
        }
        /^TINFO:/ {
            t = substr($1, 7) + 0
            if (!(t in seen)) { seen[t] = 1; order[n++] = t }
            v = value($0, 3)
            if ($2 == 9) { split(v, hms, ":"); len[t] = hms[1] * 3600 + hms[2] * 60 + hms[3] }
            if ($2 == 11) size[t] = v
            if ($2 == 26) segmap[t] = v
        }
        /^SINFO:/ {
            t = substr($1, 7) + 0
            k = t "," $2
            v = value($0, 4)
            if ($3 == 1) type[k] = $4
            if ($3 == 3) lang[k] = v
            if ($2 == 0 && $3 == 19) { split(v, wh, "x"); height[t] = wh[2] }
        }
        END {
            for (i = 0; i < n; i++) {
                t = order[i]
                m = split(segmap[t], parts, ",")
                for (j = 1; j <= m; j++) {
                    if (split(parts[j], r, "-") == 2) { a = r[1] + 0; b = r[2] + 0 } else a = b = parts[j] + 0
                    for (s = a; s <= b; s++) has[t, s] = 1
                }
            }
            for (i = 0; i < n; i++) {
                t = order[i]
                if (size[t] + 0 < min_bytes) continue
                dup = 0
                for (j = 0; j < i; j++) if (segmap[order[j]] == segmap[t] && size[order[j]] + 0 >= min_bytes) dup = 1
                if (dup) continue
                held = 0
                for (j = 0; j < n; j++) {
                    o = order[j]
                    if (o == t || segmap[o] == segmap[t] || segmap[o] == "") continue
                    m = split(segmap[o], parts, ",")
                    all = 1
                    for (x = 1; x <= m; x++) {
                        if (split(parts[x], r, "-") == 2) { a = r[1] + 0; b = r[2] + 0 } else a = b = parts[x] + 0
                        for (s = a; s <= b; s++) if (!((t, s) in has)) all = 0
                    }
                    if (all) held++
                }
                if (held >= 2) continue
                langs = ""
                for (k in lang) {
                    split(k, ks, ",")
                    if (ks[1] + 0 != t || type[k] != 6202) continue
                    if (index("," langs ",", "," lang[k] ",") == 0) langs = langs (langs == "" ? "" : ",") lang[k]
                }
                print t, len[t], size[t], height[t] + 0, (langs == "" ? "-" : langs)
            }
        }'
}

# Sonarr's quality for a remux of <video height>.
sonarr_quality() { # <height>
    if [ "$1" -ge 2160 ]; then
        echo '{"id":21,"name":"Bluray-2160p Remux"}'
    elif [ "$1" -ge 1080 ]; then
        echo '{"id":20,"name":"Bluray-1080p Remux"}'
    else
        echo '{"id":2,"name":"DVD"}'
    fi
}

# Sonarr's language list for makemkv's comma-separated ISO 639-2 codes.
sonarr_languages() { # <codes>
    echo "$1" | tr ',' '\n' | awk '
        BEGIN {
            split("eng:1 fre:2 fra:2 spa:3 ger:4 deu:4 ita:5 dan:6 dut:7 nld:7 jpn:8 chi:10 zho:10 rus:11 pol:12 swe:14 nor:15 fin:16 tur:17 por:18 kor:21", m, " ")
            for (i in m) { split(m[i], kv, ":"); id[kv[1]] = kv[2] }
        }
        ($1 in id) && !(id[$1] in seen) { seen[id[$1]] = 1; out = out (out == "" ? "" : ",") "{\"id\":" id[$1] "}" }
        END { print "[" (out == "" ? "{\"id\":0}" : out) "]" }'
}

# The season a disc belongs to, from "Season N" or "SNN" in its path.
disc_season() { # <path below the show folder>
    s=$(echo "$1" | sed -n -E 's/.*[Ss]eason[ ._-]*0*([0-9]+).*/\1/p')
    [ -n "$s" ] || s=$(echo "$1" | sed -n -E 's/^(.*[^A-Za-z0-9])?[Ss]0*([0-9]{1,2})([^0-9].*)?$/\2/p')
    echo "$s"
}

fail_show() { # <message>
    log "$show: $1"
    [ "$DRY_RUN" = true ] || echo "$1
Delete this file to retry." >"$show_dir/$FAILED_MARKER"
}

# Remuxes every title of a bonus disc into the show's Extras/. No episode
# code in the names: Silo keeps an episode-coded file in Extras/ an episode.
remux_bonus() { # <disc path>
    src=$(disc_source "$1")
    case $1 in
        *.[iI][sS][oO]) label=$(basename "$1" | sed 's/\.[^.]*$//') ;;
        *) label=$(basename "$(dirname "$1")") ;;
    esac
    label=$(echo "$label" | sed -E 's/[Ss][0-9]+[Ee][0-9]+//g; s/[/:]/-/g')
    list_titles "$src" $BONUS_MIN_LENGTH >/tmp/titles
    log "$show: bonus disc $1, $(wc -l </tmp/titles) titles"
    [ -s /tmp/titles ] || { fail_show "no title of at least ${BONUS_MIN_LENGTH}s in $1"; return 1; }
    [ "$DRY_RUN" != true ] || return 0
    has_space "$(awk '{ s += $3 } END { print s + 0 }' /tmp/titles)" || return 0

    mkdir -p "$series_path/Extras"
    n=0
    while read -r title _ bytes _; do
        n=$((n + 1))
        target="$series_path/Extras/$label - Title $(printf %02d $n).mkv"
        [ ! -e "$target" ] || continue
        if ! makemkv_title "$src" $BONUS_MIN_LENGTH "$title" "$WORK_DIR/$show/bonus" "$bytes"; then
            fail_show "bonus title $title of $1: $mkv_error"
            return 1
        fi
        mv "$mkv_file" "$target"
    done </tmp/titles
    rmdir "$WORK_DIR/$show/bonus"
    delete_disc "$1" "$show_dir"
    log "$show: $n extras in $series_path/Extras, disc deleted"
}

# Remuxes a season's discs and imports their titles as its episodes.
remux_season() { # <season> <discs file>
    season=$1 season_discs=$2
    se=$(printf 'S%02d' "$season")
    : >/tmp/titles
    while IFS= read -r disc; do
        src=$(disc_source "$disc")
        list_titles "$src" $EPISODE_MIN_LENGTH | while read -r line; do
            printf '%s\t%s\n' "$src" "$line"
        done >>/tmp/titles
    done <"$season_discs"

    # "<episode number> <runtime in minutes> <episode id>" of the season,
    # from Sonarr's indented JSON: an episode's "id" is its last field.
    sonarr_get "episode?seriesId=$series_id&seasonNumber=$season" | awk '
        function num(line) { sub(/^[^:]*: */, "", line); sub(/,.*/, "", line); return line + 0 }
        /^    "episodeNumber":/ { e = num($0) }
        /^    "runtime":/ { r = num($0) }
        /^    "id":/ { if (e > 0) print e, r, num($0); e = 0; r = 0 }
    ' | sort -n >/tmp/episodes

    titles=$(wc -l </tmp/titles)
    episodes=$(wc -l </tmp/episodes)
    log "$show: $se has $titles episode titles on $(wc -l <"$season_discs") discs, Sonarr lists $episodes episodes"
    awk -F'\t' '{ split($2, f, " "); printf "  %s title %s: %d min, %dp, %s\n", $1, f[1], f[2] / 60, f[4], f[5] }' /tmp/titles
    if [ "$titles" -ne "$episodes" ] || [ "$titles" -eq 0 ]; then
        fail_show "$se: $titles episode titles on the discs but $episodes episodes in Sonarr; import them by hand"
        return 1
    fi

    # Pairs the titles with the episodes in order. A runtime that is off by
    # more than half means a missing, doubled or play-all title.
    paste /tmp/titles /tmp/episodes >/tmp/pairs
    off=$(awk -F'\t' '{
        split($2, f, " "); split($3, e, " ")
        if (e[2] > 0 && (f[2] / 60 < e[2] * 0.5 || f[2] / 60 > e[2] * 1.5)) printf "E%02d %d min vs %d; ", e[1], f[2] / 60, e[2]
    }' /tmp/pairs)
    if [ -n "$off" ]; then
        fail_show "$se: title runtimes do not match Sonarr's ($off); import them by hand"
        return 1
    fi
    [ "$DRY_RUN" != true ] || return 0
    has_space "$(awk -F'\t' '{ split($2, f, " "); s += f[3] } END { print s + 0 }' /tmp/pairs)" || return 0

    out=$WORK_DIR/$show/$se
    rm -rf "$out"
    mkdir -p "$out"
    files=
    while IFS="$(printf '\t')" read -r src title_line episode_line; do
        set -- $title_line
        title=$1 bytes=$3 height=$4 langs=$5
        set -- $episode_line
        name=$(printf '%sE%02d.mkv' "$se" "$1")
        episode_id=$3
        if ! makemkv_title "$src" $EPISODE_MIN_LENGTH "$title" "$out/.title" "$bytes"; then
            rm -rf "$out"
            fail_show "$se title $title of $src: $mkv_error"
            return 1
        fi
        mv "$mkv_file" "$out/$name"
        rmdir "$out/.title"
        files="$files${files:+,}{\"path\":\"$(json_escape "$out/$name")\",\"seriesId\":$series_id,\"episodeIds\":[$episode_id],\"quality\":{\"quality\":$(sonarr_quality "$height"),\"revision\":{\"version\":1,\"real\":0,\"isRepack\":false}},\"languages\":$(sonarr_languages "$langs"),\"releaseGroup\":\"\",\"indexerFlags\":0,\"releaseType\":\"singleEpisode\"}"
    done </tmp/pairs

    # ManualImport, not a folder scan: it imports these exact episodes and
    # skips the profile checks, which would turn a remux away from a WEB or
    # encode profile.
    sonarr_command "{\"name\":\"ManualImport\",\"importMode\":\"move\",\"files\":[$files]}" || true
    left=$(find "$out" -name '*.mkv' | wc -l)
    if [ "$left" -ne 0 ]; then
        fail_show "$se: Sonarr did not import $left of $titles episodes; they are in $out"
        return 1
    fi
    rmdir "$out"
    while IFS= read -r disc; do delete_disc "$disc" "$show_dir"; done <"$season_discs"
    log "$show: $se imported, $titles episodes, discs deleted"
}

process_show() { # <show dir>
    show_dir=$1
    show=$(basename "$show_dir")
    [ ! -e "$show_dir/$FAILED_MARKER" ] || return 0
    # Waits for the whole set to finish copying.
    if [ -n "$(find "$show_dir" -mmin -10 | head -n 1)" ]; then
        log "$show: still being copied"
        return 0
    fi
    find "$show_dir" -mindepth 1 \( -type f -iname '*.iso' -o -type d -name BDMV \) | sort -V >/tmp/show-discs
    [ -s /tmp/show-discs ] || return 0

    tvdb_id=$(echo "$show" | sed -n 's/.*\[tvdbid-\([0-9]*\)\].*/\1/p')
    if [ -z "$tvdb_id" ]; then
        fail_show "no [tvdbid-N] in the folder name"
        return 1
    fi
    # Top-level fields of Sonarr's indented JSON.
    series=$(sonarr_get "series?tvdbId=$tvdb_id" || true)
    series_id=$(echo "$series" | sed -n 's/^    "id": *\([0-9]*\).*/\1/p' | head -n 1)
    series_path=$(echo "$series" | sed -n 's/^    "path": *"\(.*\)",\{0,1\}$/\1/p' | head -n 1)
    if [ -z "$series_id" ] || [ -z "$series_path" ]; then
        fail_show "tvdbid-$tvdb_id is not in Sonarr; add the show first"
        return 1
    fi

    : >/tmp/bonus-discs
    rm -f /tmp/season-discs-*
    while IFS= read -r disc; do
        rel=${disc#"$show_dir"/}
        if echo "$rel" | grep -qiE 'bonus|extras|special features|featurettes'; then
            echo "$disc" >>/tmp/bonus-discs
            continue
        fi
        season=$(disc_season "$rel")
        if [ -z "$season" ]; then
            fail_show "no season (Season N or SNN) in the path of $rel"
            return 1
        fi
        echo "$disc" >>"/tmp/season-discs-$season"
    done </tmp/show-discs

    while IFS= read -r disc; do
        remux_bonus "$disc" || return 1
    done </tmp/bonus-discs
    for f in /tmp/season-discs-*; do
        [ -e "$f" ] || continue
        echo "${f#/tmp/season-discs-}"
    done | sort -n >/tmp/seasons
    while IFS= read -r season; do
        remux_season "$season" "/tmp/season-discs-$season" || return 1
    done </tmp/seasons

    [ "$DRY_RUN" = true ] || find "$show_dir" -depth -type d -exec rmdir {} \; 2>/dev/null || true
    rmdir "$WORK_DIR/$show" 2>/dev/null || true
}

failed=0
# -mmin: leave discs alone while they are still being imported.
find "$LIBRARY" -mindepth 2 -mmin +10 \( -type f -iname '*.iso' -o -type d -name BDMV \) >/tmp/discs
while IFS= read -r disc; do
    remux_movie "$disc" || failed=1
done </tmp/discs

mkdir -p "$DROP_DIR"
find "$DROP_DIR" -mindepth 1 -maxdepth 1 -type d | sort >/tmp/shows
while IFS= read -r show_dir; do
    process_show "$show_dir" || failed=1
done </tmp/shows
rmdir "$WORK_DIR" 2>/dev/null || true
exit $failed
