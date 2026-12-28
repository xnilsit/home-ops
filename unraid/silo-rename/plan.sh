#!/usr/bin/env bash
# Writes a rename plan for the Unraid Filme share from what Silo matched, so
# every movie and show folder carries its provider ID. Run it here (it reads
# Silo's database through kubectl), then run apply.sh with the plan on Unraid.
#
#   ./plan.sh > plan.tsv
#   TRUST_MATCHES=1 ./plan.sh > plan.tsv   # matches checked by hand: no title/year check
#
# Plan rows, tab-separated, paths as Unraid sees them:
#   dir   <folder>  <new folder>   rename a folder
#   file  <file>    <new folder>   move a file (and its subtitles/nfo) into a folder
#   skip  <path>    <reason>       left alone
#
# A collection folder named like one of its movies (John Wick/John Wick (2014)
# [tmdbid-245891]/) gets " Collection" appended: Silo otherwise takes it for a
# wrapper of that movie and makes it the movie's root, which has no ID. Those
# renames come last, so the rows before them still see the old path.
set -euo pipefail

# Silo mounts /mnt/user/Filme at /mnt/unraid.
SILO_ROOT=/mnt/unraid
UNRAID_ROOT=/mnt/user/Filme
TRUST_MATCHES=${TRUST_MATCHES:-0}

kubectl -n media exec -i "$(kubectl -n media get cluster media-postgres -o jsonpath='{.status.currentPrimary}')" \
    -c postgres -- psql -d silo -At -F $'\t' <<'SQL' |
select split_part(mf.file_path, '/', 4),
       mf.file_path,
       coalesce(coalesce(si.content_id, mi.content_id)::text, ''),
       coalesce(coalesce(si.title, mi.title), ''),
       coalesce(coalesce(si.year, mi.year)::text, ''),
       coalesce(coalesce(si.tmdb_id, mi.tmdb_id)::text, ''),
       coalesce(coalesce(si.tvdb_id, mi.tvdb_id)::text, ''),
       coalesce(coalesce(si.imdb_id, mi.imdb_id)::text, ''),
       coalesce(coalesce(si.original_title, mi.original_title), '') || ' ' ||
         coalesce((select string_agg(l.title, ' ') from media_item_localizations l
                   where l.content_id = coalesce(si.content_id, mi.content_id)), '')
from media_files mf
left join media_items mi on mi.content_id = mf.content_id and mf.episode_id is null
left join episodes e on e.content_id = mf.episode_id
left join media_items si on si.content_id = e.series_id
where (mf.file_path like '/mnt/unraid/Filme/%' or mf.file_path like '/mnt/unraid/Serien/%')
  and mf.missing_since is null
  and mf.extra_id is null
order by mf.file_path;
SQL
    awk -F'\t' -v OFS='\t' -v silo="$SILO_ROOT" -v unraid="$UNRAID_ROOT" -v trust="$TRUST_MATCHES" '
        function dirname(p) { sub(/\/[^\/]*$/, "", p); return p }
        function basename(p) { sub(/.*\//, "", p); return p }
        function host(p) { return unraid substr(p, length(silo) + 1) }
        function tagged(name) { return name ~ /[\[{](tmdb|tmdbid|imdb|imdbid|tvdb|tvdbid)[-=][^\]}]*[\]}]/ }
        # Safe on SMB clients too.
        function clean(s) {
            gsub(/:/, " -", s); gsub(/\//, "-", s); gsub(/[?*"<>|]/, "", s)
            gsub(/  +/, " ", s); sub(/^ +/, "", s); sub(/[ .]+$/, "", s)
            return s
        }
        # A year in the name that is not within one of the match: likely a mismatch.
        function year_conflict(name, year,   rest, y, found, ok) {
            if (year == "") return 0
            rest = name
            while (match(rest, /(^|[^0-9])(19|20)[0-9][0-9]([^0-9]|$)/)) {
                y = substr(rest, RSTART, RLENGTH); gsub(/[^0-9]/, "", y)
                found = 1
                if (y - year <= 1 && year - y <= 1) ok = 1
                rest = substr(rest, RSTART + RLENGTH - 1)
            }
            return found && !ok
        }
        function fold(s) {
            s = tolower(s)
            gsub(/ä|ae/, "a", s); gsub(/ö|oe/, "o", s); gsub(/ü|ue/, "u", s); gsub(/ß/, "ss", s)
            gsub(/[^a-z0-9]+/, " ", s)
            return s
        }
        # Whether a word of 3+ characters (not a stopword) of the title or the
        # original and German titles appears in the name. A wrong match
        # usually shares none.
        function similar(name, t1, t2,   s, n, w, k) {
            name = fold(name); s = fold(t1) " " fold(t2)
            n = split(s, w, " ")
            for (k = 1; k <= n; k++) {
                if (length(w[k]) < 3 || w[k] in stop) continue
                if (index(name, w[k])) return 1
            }
            return 0
        }
        # A folder name without its year and tags, as comparable words.
        function bare(name,   s, n, w, k, out) {
            gsub(/[\[{](tmdb|tmdbid|imdb|imdbid|tvdb|tvdbid)[-=][^\]}]*[\]}]/, "", name)
            gsub(/\((19|20)[0-9][0-9]\)/, "", name)
            n = split(fold(name), w, " ")
            for (k = 1; k <= n; k++) if (!(w[k] in article)) out = out " " w[k]
            return out
        }
        # Records the folder a movie ends up in, for the collection check.
        function lands_in(folder) {
            coll = dirname(folder)
            if (coll != silo "/Filme" && !tagged(basename(coll)) && bare(basename(coll)) != "" &&
                bare(basename(coll)) == bare(basename(folder)) && !(coll in collection)) {
                collection[coll] = 1; collections[++n_coll] = coll
            }
        }
        function movie_tag(i) {
            if (tmdb[i] != "") return "[tmdbid-" tmdb[i] "]"
            if (imdb[i] != "") return "[imdbid-" imdb[i] "]"
            return ""
        }
        function show_tag(i) {
            if (tvdb[i] != "") return "[tvdbid-" tvdb[i] "]"
            if (tmdb[i] != "") return "[tmdbid-" tmdb[i] "]"
            if (imdb[i] != "") return "[imdbid-" imdb[i] "]"
            return ""
        }
        BEGIN {
            n = split("the and der die das und ein eine von vom with for", w, " ")
            for (k = 1; k <= n; k++) stop[w[k]] = 1
            n = split("the a an der die das", w, " ")
            for (k = 1; k <= n; k++) article[w[k]] = 1
        }
        {
            lib = $1; path = $2; item = $3
            if (item != "") { title[item] = $4; year[item] = $5; tmdb[item] = $6; tvdb[item] = $7; imdb[item] = $8; orig[item] = $9 }
            if (lib == "Filme") {
                n_movies++; mpath[n_movies] = path; mitem[n_movies] = item
                d = dirname(path)
                if (!((d, item) in dir_item)) { dir_item[d, item] = 1; dir_items[d]++ }
                if (item == "") dir_unmatched[d]++
                # Marks every ancestor folder below the library root as holding
                # media deeper down.
                for (a = dirname(d); length(a) > length(silo "/Filme"); a = dirname(a)) nested[a] = 1
            } else if (lib == "Serien") {
                rel = substr(path, length(silo "/Serien/") + 1)
                show = silo "/Serien/" substr(rel, 1, index(rel, "/") - 1)
                if (index(rel, "/") == 0) { print "skip", host(path), "episode file directly in Serien/"; next }
                if (!(show in show_seen)) { show_seen[show] = 1; shows[++n_shows] = show }
                if (item == "") show_unmatched[show]++
                else if (!((show, item) in show_item)) { show_item[show, item] = 1; show_items[show]++; show_one[show] = item }
            }
        }
        END {
            for (i = 1; i <= n_movies; i++) {
                path = mpath[i]; item = mitem[i]; d = dirname(path); f = basename(path)
                if (tagged(basename(d))) { lands_in(d); continue }
                if (item == "") { print "skip", host(path), "not matched in Silo"; continue }
                if (tagged(f)) continue
                tag = movie_tag(item)
                if (tag == "") { print "skip", host(path), "not matched to TMDB or IMDb in Silo"; continue }
                if (!trust && (!similar(f " " (d != silo "/Filme" && dir_items[d] == 1 ? basename(d) : ""), title[item], orig[item]) ||
                    year_conflict(f, year[item]))) {
                    print "skip", host(path), "matched to " title[item] " (" year[item] "), check the match"
                    continue
                }
                name = clean(title[item]) (year[item] != "" ? " (" year[item] ")" : "") " " tag
                # A folder holding only this movie is renamed, once.
                if (d != silo "/Filme" && dir_items[d] == 1 && !dir_unmatched[d] && !(d in nested)) {
                    if (!(d in renamed)) { renamed[d] = 1; print "dir", host(d), host(dirname(d) "/" name) }
                    lands_in(dirname(d) "/" name)
                    continue
                }
                print "file", host(path), host(d "/" name)
                lands_in(d "/" name)
            }
            for (i = 1; i <= n_shows; i++) {
                show = shows[i]; name = basename(show)
                if (tagged(name)) continue
                if (show_unmatched[show]) { print "skip", host(show), show_unmatched[show] " files not matched in Silo"; continue }
                if (show_items[show] != 1) { print "skip", host(show), "files matched to " show_items[show] " different shows"; continue }
                item = show_one[show]
                tag = show_tag(item)
                if (tag == "") { print "skip", host(show), "not matched to a provider in Silo"; continue }
                if (!trust && !similar(name, title[item], orig[item])) {
                    print "skip", host(show), "matched to " title[item] " (" year[item] "), check the match"
                    continue
                }
                base = name
                if (match(base, / *\((19|20)[0-9][0-9]\) *$/)) {
                    y = substr(base, RSTART, RLENGTH); gsub(/[^0-9]/, "", y)
                    if (!trust && year[item] != "" && (y - year[item] > 1 || year[item] - y > 1)) {
                        print "skip", host(show), "matched to " title[item] " (" year[item] "), check the match"
                        continue
                    }
                    base = substr(base, 1, RSTART - 1)
                }
                new = clean(base) (year[item] != "" ? " (" year[item] ")" : "") " " tag
                print "dir", host(show), host(silo "/Serien/" new)
            }
            # Deepest first, so a renamed collection never moves another out
            # from under its row.
            for (i = 1; i <= n_coll; i++)
                for (j = i + 1; j <= n_coll; j++)
                    if (length(collections[j]) > length(collections[i])) { t = collections[i]; collections[i] = collections[j]; collections[j] = t }
            for (i = 1; i <= n_coll; i++) print "dir", host(collections[i]), host(collections[i] " Collection")
        }'
