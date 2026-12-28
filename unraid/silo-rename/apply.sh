#!/usr/bin/env bash
# Applies a plan from plan.sh on Unraid, as root. Without --apply it only
# prints what it would do. Every change is logged to an undo file, and
# --undo <undo file> reverses them.
#
#   bash apply.sh plan.tsv                 # dry run
#   bash apply.sh --apply plan.tsv         # writes undo-<time>-<pid>.tsv beside the plan
#   bash apply.sh --undo undo-<time>-<pid>.tsv [--apply]
#
# Plan rows: dir <folder> <new folder>, file <file> <into folder>, rename
# <file> <new file>, skip <path> <reason>. Never overwrites: a target that
# exists is reported and left alone. A moved or renamed file takes its
# subtitles and nfo along (same name, e.g. movie.de.srt).
set -euo pipefail

apply=false undo=false plan=
for arg in "$@"; do
    case $arg in
        --apply) apply=true ;;
        --undo) undo=true ;;
        *) plan=$arg ;;
    esac
done
[ -f "$plan" ] || { echo "usage: $0 [--apply] [--undo] <plan.tsv>" >&2; exit 2; }

undo_log=/dev/null
if $apply && ! $undo; then
    undo_log=$(dirname "$plan")/undo-$(date +%Y%m%d-%H%M%S)-$$.tsv
    # noclobber: never truncate an earlier run's log.
    (set -o noclobber && : >"$undo_log")
fi
changed=0 problems=0

warn() { echo "WARN: $*" >&2; problems=$((problems + 1)); }

# Moves <from> to <to> and logs it, refusing to overwrite.
move() { # <from> <to>
    if [ -e "$2" ]; then warn "exists, left alone: $2"; return; fi
    echo "mv  $1"
    echo " -> $2"
    if $apply; then
        mv -n -- "$1" "$2"
        printf 'mv\t%s\t%s\n' "$2" "$1" >>"$undo_log"
    fi
    changed=$((changed + 1))
}

make_dir() { # <dir>
    [ ! -d "$1" ] || return 0
    echo "mkdir $1"
    if $apply; then
        mkdir -- "$1"
        # Unraid's share defaults.
        chown nobody:users -- "$1"
        chmod 0777 -- "$1"
        printf 'mkdir\t%s\n' "$1" >>"$undo_log"
    fi
}

shopt -s nocasematch
# movie.srt, movie.de.srt, movie.eng.forced.srt, movie-forced.sub, ...
sidecar_re='^([.-]([a-z]{2,3}|[a-z]{2}-[a-z]{2}|forced|sdh|cc|hi))*\.(srt|ass|ssa|sub|idx|sup|vtt|nfo)$'

if $undo; then
    # Reverses the log, last change first.
    tac "$plan" | while IFS=$'\t' read -r op a b; do
        case $op in
            mv) if [ -e "$a" ]; then move "$a" "$b"; else warn "missing, not moved back: $a"; fi ;;
            mkdir)
                echo "rmdir $a"
                ! $apply || rmdir -- "$a" || warn "not empty, kept: $a"
                ;;
        esac
    done
    $apply || echo "Dry run; add --apply to undo."
    exit 0
fi

while IFS=$'\t' read -r op src dst; do
    case $op in
        skip) continue ;;
        dir)
            if [ ! -d "$src" ]; then warn "missing: $src"; continue; fi
            move "$src" "$dst"
            ;;
        file)
            if [ ! -f "$src" ]; then warn "missing: $src"; continue; fi
            dir=$(dirname -- "$src")
            name=$(basename -- "$src")
            stem=${name%.*}
            make_dir "$dst"
            move "$src" "$dst/$name"
            for f in "$dir/$stem".*; do
                [ -f "$f" ] && [ "$f" != "$src" ] || continue
                rest=${f#"$dir/$stem"}
                [[ $rest =~ $sidecar_re ]] || continue
                move "$f" "$dst/$(basename -- "$f")"
            done
            ;;
        rename)
            if [ ! -f "$src" ]; then warn "missing: $src"; continue; fi
            # Not created: a missing folder is more likely a typo in the plan.
            if [ ! -d "$(dirname -- "$dst")" ]; then warn "no such folder, not renamed: $dst"; continue; fi
            dir=$(dirname -- "$src")
            name=$(basename -- "$src")
            stem=${name%.*}
            new=$(basename -- "$dst")
            new_stem=${new%.*}
            move "$src" "$dst"
            for f in "$dir/$stem".*; do
                [ -f "$f" ] && [ "$f" != "$src" ] || continue
                rest=${f#"$dir/$stem"}
                [[ $rest =~ $sidecar_re ]] || continue
                move "$f" "$(dirname -- "$dst")/$new_stem$rest"
            done
            ;;
        *) warn "unknown plan row: $op" ;;
    esac
done <"$plan"

echo "$changed moves, $problems warnings, $(grep -c '^skip' "$plan" || true) skipped in the plan."
if $apply; then
    echo "Undo log: $undo_log"
else
    echo "Dry run; add --apply to make the changes."
fi
