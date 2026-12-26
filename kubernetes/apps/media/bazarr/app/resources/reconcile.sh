#!/usr/bin/env bash
# Converges Bazarr towards English + German subtitles for the whole library.
# Additive and idempotent: it never removes profiles, languages or providers
# set in the UI (except the dead ones in DEAD_PROVIDERS), and never touches
# items that already have a profile.
set -euo pipefail

: "${BAZARR_URL:?}" "${BAZARR_API_KEY:?}"
PROFILE_NAME="English + German"
EPISODE_MIN_SCORE=80
# Runs inside the Bazarr container; the script is mounted from this ConfigMap.
POSTPROCESSING_CMD="python3 /scripts/silo-notify.py {{episode}}"
# Free providers that need no account. animetosho_xyz covers anime, mostly
# English tracks pulled from fansub releases.
FREE_PROVIDERS=(animetosho_xyz gestdown yifysubtitles)
# animetosho: feed.animetosho.org no longer resolves, animetosho_xyz replaces it.
# tvsubtitles: its search endpoint returns 404.
DEAD_PROVIDERS=(animetosho tvsubtitles)

api() {
    curl -fsS --retry 5 --retry-all-errors --retry-delay 10 --max-time 900 \
        -H "X-API-KEY: ${BAZARR_API_KEY}" "$@"
}
get() { api "${BAZARR_URL}/api/$1"; }
post() { local path=$1; shift; api -X POST "${BAZARR_URL}/api/${path}" "$@"; }
post_form() { # <path> <key=value>...
    local path=$1 args=() kv
    shift
    for kv in "$@"; do args+=(--data-urlencode "$kv"); done
    post "$path" "${args[@]}"
}

changed=false

# --- Languages --------------------------------------------------------------
mapfile -t enabled < <(get system/languages | jq -r '.[] | select(.enabled) | .code2')
mapfile -t wanted < <(printf '%s\n' "${enabled[@]}" en de | sed '/^$/d' | sort -u)
if [[ ${#wanted[@]} -ne ${#enabled[@]} ]]; then
    echo "Enabling languages: ${wanted[*]}"
    post_form system/settings "${wanted[@]/#/languages-enabled=}"
fi

# --- Language profile -------------------------------------------------------
profiles=$(get system/languages/profiles)
profile_id=$(jq --arg n "$PROFILE_NAME" 'map(select(.name == $n))[0].profileId // empty' <<<"$profiles")
if [[ -z $profile_id ]]; then
    profile_id=$(jq '(map(.profileId) | max // 0) + 1' <<<"$profiles")
    echo "Creating profile '${PROFILE_NAME}' (id ${profile_id})"
    # The endpoint replaces the whole list, so send the existing profiles back with it.
    all=$(jq -c --arg n "$PROFILE_NAME" --argjson id "$profile_id" '
        def item($i; $l): {id: $i, language: $l, hi: "False", forced: "False",
                           audio_exclude: "False", audio_only_include: "False"};
        . + [{profileId: $id, name: $n, cutoff: null,
              items: [item(1; "en"), item(2; "de")],
              mustContain: [], mustNotContain: [], originalFormat: null, tag: null}]
    ' <<<"$profiles")
    post_form system/settings "languages-profiles=${all}"
    changed=true
fi

# --- Settings: default profile and providers --------------------------------
settings=$(get system/settings)
updates=()
for kind in serie movie; do
    if [[ $(jq -r ".general.${kind}_default_enabled" <<<"$settings") != true ]] ||
        [[ $(jq -r ".general.${kind}_default_profile" <<<"$settings") != "$profile_id" ]]; then
        updates+=("settings-general-${kind}_default_enabled=true" "settings-general-${kind}_default_profile=${profile_id}")
    fi
done
# Anime releases rarely have subtitles cut for the exact release, which costs
# them the release-group points of the default 90.
if [[ $(jq -r '.general.minimum_score' <<<"$settings") != "$EPISODE_MIN_SCORE" ]]; then
    echo "Setting episode minimum score to ${EPISODE_MIN_SCORE}"
    updates+=("settings-general-minimum_score=${EPISODE_MIN_SCORE}")
    changed=true
fi
# Silo does not watch the filesystem; tell it about every new subtitle.
if [[ $(jq -r '.general.use_postprocessing' <<<"$settings") != true ]] ||
    [[ $(jq -r '.general.postprocessing_cmd' <<<"$settings") != "$POSTPROCESSING_CMD" ]]; then
    echo "Setting post-processing command: ${POSTPROCESSING_CMD}"
    updates+=("settings-general-use_postprocessing=true"
              "settings-general-use_postprocessing_threshold=false"
              "settings-general-use_postprocessing_threshold_movie=false"
              "settings-general-postprocessing_cmd=${POSTPROCESSING_CMD}")
fi

providers=("${FREE_PROVIDERS[@]}")
if [[ -n ${OPENSUBTITLESCOM_USERNAME:-} && -n ${OPENSUBTITLESCOM_PASSWORD:-} ]]; then
    providers+=(opensubtitlescom)
    if [[ $(jq -r '.opensubtitlescom.username' <<<"$settings") != "$OPENSUBTITLESCOM_USERNAME" ||
          $(jq -r '.opensubtitlescom.password' <<<"$settings") != "$OPENSUBTITLESCOM_PASSWORD" ]]; then
        updates+=("settings-opensubtitlescom-username=${OPENSUBTITLESCOM_USERNAME}"
                  "settings-opensubtitlescom-password=${OPENSUBTITLESCOM_PASSWORD}")
    fi
fi
if [[ -n ${SUBDL_API_KEY:-} ]]; then
    providers+=(subdl)
    if [[ $(jq -r '.subdl.api_key' <<<"$settings") != "$SUBDL_API_KEY" ]]; then
        updates+=("settings-subdl-api_key=${SUBDL_API_KEY}")
    fi
fi
# animetosho maps series to AniDB ids through the AniDB HTTP API, which needs a
# registered client name. Without it the provider finds almost nothing.
if [[ -n ${ANIDB_API_CLIENT:-} ]]; then
    anidb_ver=${ANIDB_API_CLIENT_VER:-1}
    if [[ $(jq -r '.anidb.api_client' <<<"$settings") != "$ANIDB_API_CLIENT" ]] ||
        [[ $(jq -r '.anidb.api_client_ver' <<<"$settings") != "$anidb_ver" ]]; then
        updates+=("settings-anidb-api_client=${ANIDB_API_CLIENT}"
                  "settings-anidb-api_client_ver=${anidb_ver}"
                  "settings-animetosho-anidb_api_client=${ANIDB_API_CLIENT}"
                  "settings-animetosho-anidb_api_client_ver=${anidb_ver}")
        changed=true
    fi
fi
mapfile -t current < <(jq -r '.general.enabled_providers[] | select(. != "")' <<<"$settings" | sort -u)
mapfile -t merged < <(printf '%s\n' "${current[@]}" "${providers[@]}" | sed '/^$/d' | sort -u |
    grep -vxF -f <(printf '%s\n' "${DEAD_PROVIDERS[@]}"))
if [[ "${merged[*]}" != "${current[*]}" ]]; then
    echo "Enabling providers: ${merged[*]}"
    updates+=("${merged[@]/#/settings-general-enabled_providers=}")
    changed=true
fi

if [[ ${#updates[@]} -gt 0 ]]; then
    post_form system/settings "${updates[@]}"
fi

# --- Assign the profile to everything that has none -------------------------
assign() { # <endpoint> <id field> <form id key>
    local ids
    mapfile -t ids < <(get "$1" | jq -r --arg f "$2" '.data[] | select(.profileId == null) | .[$f]')
    [[ ${#ids[@]} -eq 0 ]] && return 0
    echo "Assigning profile to ${#ids[@]} item(s) in $1"
    # Each item rescans its files server-side; small batches keep requests short.
    for ((i = 0; i < ${#ids[@]}; i += 25)); do
        local batch=("${ids[@]:i:25}") fields=()
        for id in "${batch[@]}"; do fields+=("$3=${id}" "profileid=${profile_id}"); done
        post_form "$1" "${fields[@]}"
    done
    changed=true
}
assign series sonarrSeriesId seriesid
assign movies radarrId radarrid

# --- Search right away instead of waiting for the next scheduled run --------
if [[ $changed == true ]]; then
    echo "Triggering searches for missing subtitles"
    post_form system/tasks taskid=wanted_search_missing_subtitles_series
    post_form system/tasks taskid=wanted_search_missing_subtitles_movies
fi
echo "Done (profile id ${profile_id})"
