#!/bin/bash
#--------------------------------------------------------------------
# mirror-spks.sh
#
# Backs up the third-party .spk files that spkrepo/index.json links to
# in case the repo or user gets deleted.
# Each package version becomes one release in MIRROR_REPO (tag
# <package>-<version>) and each .spk is an asset of that release.
#
# Reads only .packages[].package, .version and .link from index.json.
# Skips links that are not on github.com / raw.githubusercontent.com,
# and links owned by SKIP_OWNERS (your own repos).
# Files already in the mirror are skipped, so it is cheap to run every time.
#
# Env:
#   GH_TOKEN     token that can write to MIRROR_REPO (gh uses it)
#   MIRROR_REPO  e.g. 007revad/spk_mirrors (must already exist, with a commit)
#   REPO_DIR     default: spkrepo
#   SKIP_OWNERS  default: 007revad   (space separated, case-insensitive)
#   CURL_MAX_TIME  seconds allowed per download, default: 300
#   GH_TIMEOUT     seconds allowed per gh upload/create, default: 300
#   REFRESH_NOTES  set to "true" to rewrite the notes and pre-release flag of
#                  releases that already exist in MIRROR_REPO (one-off backfill)
#
# A new mirror release is marked as a pre-release when the upstream release
# is one, and its notes are: the "Mirrored from / Package / Version / Mirrored"
# lines, then the upstream release notes. If the upstream release can't be
# read (repo gone, or the link is not a release download) the pre-release
# flag falls back to the "beta" value in index.json and no notes are added.
#
# Exit status is 1 if any file could not be mirrored, so the workflow
# run shows red. Run it AFTER index.json has been committed and pushed.
#--------------------------------------------------------------------

# No -e: one bad package must not stop the others being mirrored.
set -uo pipefail

REPO_DIR="${REPO_DIR:-spkrepo}"
MIRROR_REPO="${MIRROR_REPO:?MIRROR_REPO is not set}"
SKIP_OWNERS="${SKIP_OWNERS:-007revad}"
CURL_MAX_TIME="${CURL_MAX_TIME:-300}"
GH_TIMEOUT="${GH_TIMEOUT:-300}"
REFRESH_NOTES="${REFRESH_NOTES:-}"
INDEX="${REPO_DIR}/index.json"

if [[ ! -f "$INDEX" ]]; then
    echo "::error::${INDEX} not found"
    exit 1
fi
if ! jq -e '(.packages | length) > 0' "$INDEX" >/dev/null 2>&1; then
    echo "::error::${INDEX} is invalid or has no packages"
    exit 1
fi
if ! timeout 60 gh repo view "$MIRROR_REPO" >/dev/null 2>&1 </dev/null; then
    echo "::error::Cannot access ${MIRROR_REPO} (does it exist, and can the token write to it?)"
    exit 1
fi

# %20 -> space etc. (not '+', which is a literal character in a URL path)
urldecode() { printf '%b' "${1//%/\\x}"; }

# tag -> newline-delimited asset names already in that release,
# or "-" when the release does not exist yet
declare -A tag_assets
declare -A refreshed

# Upstream release info, looked up once per owner/repo/tag.
declare -A up_pre
declare -A up_body_cache
declare -A up_found_cache
up_prerelease="false"
up_body=""
up_found="false"

# get_upstream_release <owner> <repo> <upstream_tag> <fallback_prerelease>
# Sets up_prerelease (true/false), up_body, and up_found (true when the
# upstream release could actually be read).
get_upstream_release() {
    local owner="$1" repo="$2" utag="$3" fallback="$4"
    local key="${owner}/${repo}/${utag}" json
    if [[ -z "${up_pre[$key]+x}" ]]; then
        if [[ -n "$utag" ]] && json=$(timeout 60 gh api "repos/${owner}/${repo}/releases/tags/${utag}" 2>/dev/null </dev/null); then
            up_pre[$key]=$(jq -r '.prerelease // false' <<< "$json")
            up_body_cache[$key]=$(jq -r '.body // ""' <<< "$json")
            up_found_cache[$key]="true"
        else
            echo "INFO: No upstream release info for ${key} - using index.json beta flag, no notes."
            up_pre[$key]="$fallback"
            up_body_cache[$key]=""
            up_found_cache[$key]="false"
        fi
    fi
    up_prerelease="${up_pre[$key]}"
    up_body="${up_body_cache[$key]}"
    up_found="${up_found_cache[$key]}"
}

# Two trailing spaces = Markdown hard line break, so the header keeps its lines.
make_header() {   # <link> <pkg> <ver>
    printf 'Mirrored from %s  \nPackage: %s  \nVersion: %s  \nMirrored: %s' \
        "$1" "$2" "$3" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
}

make_notes() {    # <header> <upstream_body>
    local n="$1" b="$2"
    if [[ -n "$b" ]]; then
        n+=$'\n\n'"${b:0:100000}"
    fi
    printf '%s' "$n"
}

# Rewrite notes + pre-release flag of an existing mirror release, keeping its
# original "Mirrored:" date.
refresh_release() {   # <tag> <link> <pkg> <ver> <owner> <repo> <upstream_tag> <beta>
    local tag="$1" link="$2" pkg="$3" ver="$4" owner="$5" repo="$6" utag="$7" beta="$8"
    local old header notes
    if ! old=$(timeout 60 gh api "repos/${MIRROR_REPO}/releases/tags/${tag}" --jq '.body // ""' 2>/dev/null </dev/null); then
        echo "::warning::Could not read release ${tag} in ${MIRROR_REPO} - notes not refreshed"
        return 1
    fi
    header=$(sed -n '1,/^Mirrored:/p' <<< "$old")
    if grep -q '^Mirrored:' <<< "$header"; then
        header=$(sed 's/[[:space:]]*$/  /' <<< "$header")
        header="${header%  }"
    else
        header=$(make_header "$link" "$pkg" "$ver")
    fi
    get_upstream_release "$owner" "$repo" "$utag" "$beta"
    if [[ "$up_found" != "true" ]]; then
        # Upstream gone (or not a release link): rewriting now would wipe
        # whatever notes the mirror already holds, so leave it alone.
        echo "INFO: Upstream release unavailable for ${tag} - keeping existing notes."
        return 0
    fi
    notes=$(make_notes "$header" "$up_body")
    if timeout "$GH_TIMEOUT" gh release edit "$tag" --repo "$MIRROR_REPO" --notes "$notes" \
            --prerelease="${up_prerelease}" </dev/null >/dev/null; then
        echo "INFO: Refreshed notes for ${tag} (prerelease=${up_prerelease})"
    else
        echo "::warning::Could not edit release ${tag} in ${MIRROR_REPO}"
        return 1
    fi
}

mirrored=0
skipped=0
failed=0

while IFS=$'\t' read -r pkg ver link beta; do
    [[ -z "$pkg" || -z "$ver" || -z "$link" ]] && continue
    [[ "$beta" == "true" ]] || beta="false"

    if [[ ! "$link" =~ ^https://(github\.com|raw\.githubusercontent\.com)/([^/]+)/([^/]+)/ ]]; then
        echo "INFO: Not a GitHub link, not mirroring: ${link}"
        continue
    fi
    owner="${BASH_REMATCH[2]}"
    repo="${BASH_REMATCH[3]}"

    # Upstream release tag, for release links only (.../releases/download/<tag>/<file>)
    utag=""
    if [[ "$link" =~ /releases/download/([^/]+)/ ]]; then
        utag=$(urldecode "${BASH_REMATCH[1]}")
    fi

    own=0
    for o in $SKIP_OWNERS; do
        [[ "${owner,,}" == "${o,,}" ]] && own=1
    done
    if [[ "$own" -eq 1 ]]; then
        continue
    fi

    fname=$(urldecode "$(basename "$link")")
    fname="${fname//[^A-Za-z0-9._-]/_}"
    tag="${pkg}-${ver}"
    tag="${tag//[^A-Za-z0-9._-]/_}"

    # Look up what the mirror already holds for this tag (once per tag)
    if [[ -z "${tag_assets[$tag]+x}" ]]; then
        if names=$(timeout 60 gh release view "$tag" --repo "$MIRROR_REPO" --json assets --jq '.assets[].name' 2>/dev/null </dev/null); then
            tag_assets[$tag]=$'\n'"${names}"$'\n'
        else
            tag_assets[$tag]="-"
        fi
    fi

    if [[ "$REFRESH_NOTES" == "true" && "${tag_assets[$tag]}" != "-" && -z "${refreshed[$tag]+x}" ]]; then
        refreshed[$tag]=1
        refresh_release "$tag" "$link" "$pkg" "$ver" "$owner" "$repo" "$utag" "$beta" \
            || failed=$(( failed + 1 ))
    fi

    if [[ "${tag_assets[$tag]}" == *$'\n'"${fname}"$'\n'* ]]; then
        echo "INFO: Already mirrored: ${tag}/${fname}"
        skipped=$(( skipped + 1 ))
        continue
    fi

    tmpdir=$(mktemp -d)
    f="${tmpdir}/${fname}"

    echo "INFO: Downloading ${link}"
    if ! curl -fsSL --globoff --retry 3 --connect-timeout 20 --max-time "$CURL_MAX_TIME" \
            -o "$f" "$link" </dev/null || [[ ! -s "$f" ]]; then
        echo "::error::Could not download ${link}"
        failed=$(( failed + 1 ))
        rm -rf "$tmpdir"
        continue
    fi

    # Every SPK has an INFO file at its root (update-spkrepo.sh reads it the same way)
    if ! tar -tf "$f" INFO >/dev/null 2>&1 </dev/null; then
        echo "::error::${fname} from ${link} is not a valid SPK (no INFO file) - not mirroring"
        failed=$(( failed + 1 ))
        rm -rf "$tmpdir"
        continue
    fi

    echo "INFO: Uploading ${fname} to ${MIRROR_REPO} (${tag})"
    ok=0
    if [[ "${tag_assets[$tag]}" == "-" ]]; then
        get_upstream_release "$owner" "$repo" "$utag" "$beta"
        notes=$(make_notes "$(make_header "$link" "$pkg" "$ver")" "$up_body")
        pre_flag=()
        [[ "$up_prerelease" == "true" ]] && pre_flag=(--prerelease)
        timeout "$GH_TIMEOUT" gh release create "$tag" "$f" --repo "$MIRROR_REPO" \
            --title "${pkg} ${ver}" --notes "$notes" --latest=false \
            ${pre_flag[@]+"${pre_flag[@]}"} </dev/null && ok=1
    fi
    if [[ "$ok" -eq 0 ]]; then
        timeout "$GH_TIMEOUT" gh release upload "$tag" "$f" --repo "$MIRROR_REPO" --clobber </dev/null && ok=1
    fi

    if [[ "$ok" -eq 1 ]]; then
        echo "INFO: Mirrored ${tag}/${fname}"
        if [[ "${tag_assets[$tag]}" == "-" ]]; then
            tag_assets[$tag]=$'\n'"${fname}"$'\n'
        else
            tag_assets[$tag]+="${fname}"$'\n'
        fi
        mirrored=$(( mirrored + 1 ))
    else
        echo "::error::Failed to upload ${fname} to ${MIRROR_REPO} (${tag})"
        # A timed-out upload can leave a partial asset behind, which the
        # next run would wrongly treat as "already mirrored". Remove it.
        timeout 60 gh release delete-asset "$tag" "$fname" --repo "$MIRROR_REPO" --yes \
            >/dev/null 2>&1 </dev/null || true
        failed=$(( failed + 1 ))
    fi
    rm -rf "$tmpdir"
done < <(jq -r '.packages[] | select((.link // "") != "") | [.package, .version, .link, (.beta // false)] | @tsv' "$INDEX")

echo "Mirror summary: ${mirrored} uploaded, ${skipped} already mirrored, ${failed} failed."
exit $(( failed > 0 ? 1 : 0 ))
