#!/bin/bash

REPO_DIR=spkrepo

set -euo pipefail
mkdir -p "${REPO_DIR}/thumbnails"
mkdir -p "${REPO_DIR}/screenshots"

# Upstream repos that could not be read this run, one "owner/repo: reason" per
# line. make_entries runs inside $(...), so it can't set a variable for the main
# shell; it appends to this file and the end of the script reports it.
FAILED_FILE=$(mktemp)
trap 'rm -f "${FAILED_FILE}"' EXIT

# ImageMagick has no default font here, so -annotate needs one named explicitly
BETA_FONT=$(dpkg -L fonts-dejavu-core 2>/dev/null | grep -i 'DejaVuSans-Bold\.ttf$' | head -1 || true)
if [[ -z "${BETA_FONT}" || ! -f "${BETA_FONT}" ]]; then
    echo "ERROR: DejaVu Sans Bold not found (is fonts-dejavu-core installed?)" >&2
    exit 1
fi

# Used for the BETA overlays only: any output from convert counts as a failure
run_convert() {
    local out
    if ! out=$(/usr/bin/convert "$@" 2>&1); then
        echo "ERROR: convert failed: ${out}" >&2
        return 1
    fi
    if [[ -n "${out}" ]]; then
        echo "ERROR: convert printed warnings: ${out}" >&2
        return 1
    fi
}

#--------------------------------------------------------------------
# Helper: sum download counts for all .spk assets across all releases.
# Usage: get_total_downloads <user> <repo>
#--------------------------------------------------------------------
get_total_downloads() {
    local user="$1"
    local repo="$2"
    local total=0
    local page=1
    while true; do
        local page_data
        page_data=$(curl -fsSL \
            -H "Authorization: Bearer ${GH_TOKEN}" \
            -H "Accept: application/vnd.github+json" \
            "https://api.github.com/repos/${user}/${repo}/releases?per_page=100&page=${page}")
        local page_count
        page_count=$(jq 'length' <<< "$page_data")
        if [[ "$page_count" -eq 0 ]]; then break; fi
        local page_total
        page_total=$(jq -r '[.[].assets[] | select(.name | test("\\.spk$"; "i")) |
            .download_count] | add // 0' <<< "$page_data" 2>/dev/null)      
        total=$(( total + page_total )) || true
        if [[ "$page_count" -lt 100 ]]; then break; fi
        (( page++ ))
    done
    printf '%s\n' "$total"
}

#--------------------------------------------------------------------
# Helper: extract a named file from a remote SPK via streaming tar.
# SPKs are uncompressed tars. INFO is near the start of the archive
# so a 3 MB range is sufficient to reach it.
#
# Usage: fetch_info_from_spk <spk_url>
# Output: raw INFO file contents printed to stdout
#--------------------------------------------------------------------
fetch_info_from_spk() {
    local url="$1"
    curl -fsSL --globoff --range 0-3145727 "${url}" | tar -xOf - "INFO" 2>/dev/null
}

#--------------------------------------------------------------------
# Helper: list the .spk download URLs on a vendor's own package page
# (e.g. https://pkgs.tailscale.com/stable/).
#
# Matches file names only (<prefix>-<platform>-<version>-<build>-dsm<N>.spk)
# and prefixes each with the page URL, so it works whether the page's
# hrefs are absolute or relative. Output is sorted (C locale) and
# de-duplicated. Prints nothing if the page can't be fetched or has no
# matching links; the caller decides what to do about that.
#
# Usage: list_pkgsite_spks <page_url> <file_name_prefix>
#--------------------------------------------------------------------
list_pkgsite_spks() {
    local page_url="${1%/}/"
    local prefix="$2"
    curl -fsSL --max-time 30 \
        -A "007revad-spkrepo (+https://github.com/007revad/Synology_package_source)" \
        "${page_url}" \
        | grep -oE "${prefix}-[A-Za-z0-9_]+-[0-9]+\.[0-9]+\.[0-9]+-[0-9]+-dsm[0-9]+\.spk" \
        | LC_ALL=C sort -u \
        | sed "s|^|${page_url}|" || true
}

#--------------------------------------------------------------------
# Helper: extract a single key from INFO content.
# INFO values can legitimately span multiple physical lines (e.g. a
# multi-paragraph changelog with embedded raw newlines inside the
# quotes). A new top-level key always starts at the beginning of a
# line as `identifier=`, so that's used as the block boundary instead
# of matching only the first line. Strips one leading/trailing quote
# (matching the original single-line behaviour) from the whole block.
#
# Usage: info_get <info_content> <key>
#--------------------------------------------------------------------
info_get() {
    local info="$1"
    local key="$2"
    awk -v key="$key" '
    {
        if ($0 ~ /^[A-Za-z_][A-Za-z0-9_]*=/) {
            if (capturing) exit
            if ($0 ~ "^" key "=") {
                capturing = 1
                sub("^" key "=", "")
                print
            }
            next
        }
        if (capturing) print
    }' <<< "$info" | sed '1s/^["'"'"']//; $ s/["'"'"']$//'
}

#--------------------------------------------------------------------
# Helper: sanitize a changelog value taken straight from an SPK's INFO
# file. INFO changelog= values commonly use "<br/>" (or "<br>"/"<br />")
# instead of real newlines between numbered entries; convert those to
# newlines and trim, so the stored value matches the plain
# "1. First item.\n2. Second item." format used everywhere else in
# index.json. Does not touch or re-derive the numbering itself.
#
# Usage: sanitize_changelog_html <raw_value>
#--------------------------------------------------------------------
sanitize_changelog_html() {
    local val="$1"
    val="${val//\\\"/\"}"
    val=$(sed -E 's#<br[[:space:]]*/?>#\n#gI' <<< "$val")
    val=$(sed -E 's/[[:space:]]+$//; s/^[[:space:]]+//' <<< "$val")
    printf '%s' "$val"
}

#--------------------------------------------------------------------
# Helper: extract the English changelog entries for one specific
# version directly from raw changelog text, with no API call.
#
# Used as a fallback when the Anthropic API is unavailable (billing,
# rate limit, network) so a release still gets its OWN correct
# English release notes instead of silently reusing a stale/wrong
# version's changelog. Only produces the "enu" text — translations
# still require the API and are simply omitted when this path is used.
#
# Expects version headers on their own line, optionally prefixed
# with "v" (e.g. "v2.1.32" or "2.1.32"), one version per section,
# with bullet lines (optionally "- " prefixed, optionally indented)
# until the next version header or EOF. This matches the CHANGES.txt
# / CHANGELOG format used across these repos.
#
# Usage: extract_changelog_section <raw_changelog_text> <version>
# Output: numbered-list English changelog text, or empty if the
#         version header wasn't found.
#--------------------------------------------------------------------
extract_changelog_section() {
    local raw="$1"
    local version="$2"
    [[ -z "$raw" || -z "$version" ]] && return
    awk -v ver="$version" '
        BEGIN { in_section = 0; n = 0 }
        {
            line = $0
            gsub(/\r$/, "", line)
            # A version header line: optional "v", the exact version, nothing else
            if (line ~ ("^[[:space:]]*v?" ver "[[:space:]]*$")) {
                if (in_section) exit   # safety: second match of same version, stop
                in_section = 1
                next
            }
            # Any other version-looking header line ends the section
            if (in_section && line ~ /^[[:space:]]*v?[0-9]+\.[0-9]+\.[0-9]+[[:space:]]*$/) {
                exit
            }
            if (in_section) {
                sub(/^[[:space:]]*-[[:space:]]*/, "", line)
                if (line ~ /[^[:space:]]/) {
                    n++
                    printf "%d. %s\n", n, line
                }
            }
        }
    ' <<< "$raw"
}

#--------------------------------------------------------------------
# Helper: return the version currently recorded in index.json for a
# given package name. Returns empty string if not found.
#
# Usage: current_version <pkg>
#--------------------------------------------------------------------
current_version() {
    local pkg="$1"
    if [[ -f ${REPO_DIR}/index.json ]]; then
        jq -r --arg p "$pkg" \
        '.packages[] | select(.package == $p) | .version' \
        ${REPO_DIR}/index.json | head -1
    fi
}

#--------------------------------------------------------------------
# Helper: update the thumbnail for a package, but only when the
# package version has changed since the last run.
#
# Icon source priority (stops at first success):
#   1. https://api.github.com/repos/<user>/<repo>/contents/PACKAGE_ICON_256.PNG
#   2. https://api.github.com/repos/<user>/<repo>/contents/synology/PACKAGE_ICON_256.PNG
#   3. Full SPK download — tar-extract PACKAGE_ICON_256.PNG
#
# Resizes the icon to 72x72 and writes
# <repo_dir>/thumbnails/<thumb_key>_72.png.
#
# Usage: maybe_update_thumbnail <spk_url> <pkg> <new_version> <thumb_key> <user> <repo>
#--------------------------------------------------------------------
maybe_update_thumbnail() {
    local spk_url="$1"
    local pkg="$2"
    local new_version="$3"
    local thumb_key="${4:-$pkg}"
    local user="$5"
    local repo="$6"
    local is_beta="${7:-false}"
    local branch="${8:-HEAD}"

    local dest72="${REPO_DIR}/thumbnails/${thumb_key}_72.png"
    local dest256="${REPO_DIR}/thumbnails/${thumb_key}_256.png"
    local old_version
    old_version=$(current_version "${pkg}")

    # Skip only if BOTH thumbnails exist and the version has not changed
    if [[ -f "${dest72}" && -f "${dest256}" && "${old_version}" == "${new_version}" ]]; then
        echo "INFO: Thumbnails for ${thumb_key} are current (${new_version}) — skipping." >&2
        return
    fi

    echo "INFO: Updating thumbnail for ${thumb_key} (${old_version:-new} -> ${new_version})." >&2

    local tmp_icon
    tmp_icon=$(mktemp --suffix=.png)

    # ------------------------------------------------------------------
    # Try repo tree locations first (fast, no SPK download needed).
    # Fall back to full SPK download if neither is found.
    # ------------------------------------------------------------------
    local icon_fetched=0
    local api_base="https://api.github.com/repos/${user}/${repo}/contents"
    local icon_ref=""
    [[ "${branch}" != "HEAD" ]] && icon_ref="?ref=${branch}"

    for icon_url in \
        "${api_base}/PACKAGE_ICON_256.PNG${icon_ref}" \
        "${api_base}/synology/PACKAGE_ICON_256.PNG${icon_ref}"; do
            local http_status
            http_status=$(curl -sSL --globoff -o "${tmp_icon}" \
                -H "Authorization: Bearer ${GH_TOKEN}" \
                -H "Accept: application/vnd.github.raw+json" \
                -w "%{http_code}" "${icon_url}" 2>/dev/null)
        if [[ "$http_status" == "200" && -s "${tmp_icon}" ]]; then
            echo "INFO: Got icon from ${icon_url}" >&2
            icon_fetched=1
            break
        fi
    done

    if [[ "$icon_fetched" -eq 0 ]]; then
      echo "INFO: Icon not in repo tree — extracting from SPK (full download): $(basename "${spk_url}")" >&2
      if ! curl -fsSL --globoff "${spk_url}" \
            | tar -xOf - "PACKAGE_ICON_256.PNG" > "${tmp_icon}" 2>/dev/null \
            || [[ ! -s "${tmp_icon}" ]]; then
        echo "WARNING: Could not obtain PACKAGE_ICON_256.PNG for ${thumb_key}" >&2
        rm -f "${tmp_icon}"
        return
      fi
    fi

    # Copy 256px thumbnail, and overlay BETA, if needed
    # 256px: PACKAGE_ICON_256.PNG is used as-is (BETA gets the overlay)
    if [[ "${is_beta}" == "true" ]]; then
        run_convert "${tmp_icon}" \
            -font "${BETA_FONT}" \
            -gravity NorthEast \
            -fill white \
            -stroke red \
            -strokewidth 3 \
            -pointsize 56 \
            -annotate +7+7 "BETA" \
            "${dest256}"
    else
        cp "${tmp_icon}" "${dest256}"
    fi
    echo "INFO: Wrote ${dest256}" >&2

    # Create 72px thumbnail, and overlay BETA, if needed
    # 72px: resize (BETA gets the overlay)
    if [[ "${is_beta}" == "true" ]]; then
        run_convert "${tmp_icon}" \
            -resize 72x72 \
            -gravity center \
            -background none \
            -extent 72x72 \
            -font "${BETA_FONT}" \
            -gravity NorthEast \
            -fill white \
            -stroke red \
            -strokewidth 1 \
            -pointsize 16 \
            -annotate +2+2 "BETA" \
            "${dest72}"
    else
        /usr/bin/convert "${tmp_icon}" \
            -resize 72x72 \
            -gravity center \
            -background none \
            -extent 72x72 \
            "${dest72}"
    fi
    echo "INFO: Wrote ${dest72}" >&2

    rm -f "${tmp_icon}"
}

#--------------------------------------------------------------------
# Helper: copy a package's screenshots from its repo into the spkrepo
# and print the JSON array of snapshot URLs for index.json.
#
# Screenshots live in a "screenshots" folder in the package repo's root:
#   screenshots/*.png|jpg|jpeg    default (DSM 7+) SPKs
#   screenshots/DSM6/*            DSM 6 SPKs (falls back to the root folder)
#   screenshots/SRM/*             SRM SPKs   (falls back to the root folder)
#
# Files are ordered with sort -V (so _2 comes before _10) and copied to
# <repo_dir>/screenshots/<shot_key>_<n>.<ext>. Unchanged files are not
# rewritten, and files that are no longer in the repo are removed.
# If the GitHub API fails (not a 404), nothing is touched and the
# snapshot array already in index.json is reused.
#
# Always prints a JSON array ("[]" if there are none). Logs go to stderr.
#
# Usage: maybe_update_screenshots <user> <repo> <shot_key> <variant> <branch>
#--------------------------------------------------------------------
maybe_update_screenshots() {
    local user="$1"
    local repo="$2"
    local shot_key="$3"
    local variant="${4:-}"
    local branch="${5:-HEAD}"
    local dest_dir="${REPO_DIR}/screenshots"
    local url_base="https://007revad.github.io/${REPO_DIR}/screenshots"

    local ref_arg=""
    [[ "$branch" != "HEAD" ]] && ref_arg="?ref=${branch}"

    local listing="" api_failed=0 dir resp code body
    for dir in ${variant:+"screenshots/${variant}"} "screenshots"; do
        resp=$(curl -sSL --max-time 20 \
            -H "Authorization: Bearer ${GH_TOKEN}" \
            -H "Accept: application/vnd.github+json" \
            -w "\n%{http_code}" \
            "https://api.github.com/repos/${user}/${repo}/contents/${dir}${ref_arg}" 2>/dev/null || true)
        code="${resp##*$'\n'}"
        body="${resp%$'\n'*}"
        if [[ "$code" != "200" ]]; then
            [[ "$code" != "404" ]] && api_failed=1
            continue
        fi
        listing=$(jq -r '
            if type == "array" then
                .[] | select(.type == "file" and (.name | test("\\.(png|jpe?g)$"; "i")))
                | [.name, .url] | @tsv
            else empty end' <<< "$body" 2>/dev/null | LC_ALL=C sort -V || true)
        if [[ -n "$listing" ]]; then
            [[ "$dir" != "screenshots" ]] && echo "INFO: Using ${dir}/ screenshots for ${shot_key}" >&2
            break
        fi
    done

    if [[ -z "$listing" && "$api_failed" -eq 1 ]]; then
        echo "WARNING: GitHub API error listing screenshots for ${user}/${repo} — reusing snapshot from index.json." >&2
        local prev='[]'
        if [[ -f "${REPO_DIR}/index.json" ]]; then
            prev=$(jq -c --arg k "$shot_key" '
                first(.packages[] | select((.snapshot // []) |
                    any(test("/screenshots/" + $k + "_[0-9]+\\.(png|jpg)$")))) | .snapshot
                // []' "${REPO_DIR}/index.json" 2>/dev/null || echo '[]')
        fi
        printf '%s\n' "${prev:-[]}"
        return 0
    fi

    local urls=() kept=() n=0 name url ext fname tmp
    if [[ -n "$listing" ]]; then
        while IFS=$'\t' read -r name url; do
            [[ -z "$name" || -z "$url" || "$url" == "null" ]] && continue
            ext="${name##*.}"
            ext="${ext,,}"
            [[ "$ext" == "jpeg" ]] && ext="jpg"
            n=$(( n + 1 ))
            fname="${shot_key}_${n}.${ext}"
            tmp=$(mktemp)
            if curl -fsSL --globoff --max-time 60 \
                -H "Authorization: Bearer ${GH_TOKEN}" \
                -H "Accept: application/vnd.github.raw+json" \
                -o "${tmp}" "${url}" 2>/dev/null && [[ -s "${tmp}" ]]; then
                if [[ ! -f "${dest_dir}/${fname}" ]] || ! cmp -s "${tmp}" "${dest_dir}/${fname}"; then
                    mv "${tmp}" "${dest_dir}/${fname}"
                    echo "INFO: Wrote ${dest_dir}/${fname}" >&2
                else
                    rm -f "${tmp}"
                fi
            else
                rm -f "${tmp}"
                if [[ ! -f "${dest_dir}/${fname}" ]]; then
                    echo "WARNING: Could not download ${url} — skipping." >&2
                    continue
                fi
                echo "WARNING: Could not download ${url} — keeping existing ${fname}." >&2
            fi
            kept+=( "${fname}" )
            urls+=( "${url_base}/${fname}" )
        done <<< "$listing"
    fi

    # Remove screenshots for this key that are no longer in the repo.
    # The suffix check keeps "<pkg>_<n>.png" from matching "<pkg>_DSM6_<n>.png".
    local f rest k keep
    for f in "${dest_dir}/${shot_key}_"[0-9]*; do
        [[ -e "$f" ]] || continue
        rest="${f#"${dest_dir}/${shot_key}_"}"
        [[ "$rest" =~ ^[0-9]+\.(png|jpg)$ ]] || continue
        keep=0
        for k in ${kept[@]+"${kept[@]}"}; do
            [[ "$k" == "${f##*/}" ]] && keep=1
        done
        if [[ "$keep" -eq 0 ]]; then
            rm -f "$f"
            echo "INFO: Removed stale ${f}" >&2
        fi
    done

    jq -nc '$ARGS.positional' --args ${urls[@]+"${urls[@]}"}
}

#--------------------------------------------------------------------
# Helper: called when a repo gives make_entries nothing to publish (GitHub
# API error, repo deleted/renamed/made private, no releases, no .spk files).
#
# Without this the package silently vanishes from index.json, and so from
# Package Center. If index.json already has entries for the repo they are
# printed again, exactly as make_entries would print them, so the package
# stays listed. Entries are matched on the start of "link":
#   https://github.com/<user>/<repo>/                  (releases)
#   https://raw.githubusercontent.com/<user>/<repo>/   (noreleases repos)
#
#   hard  upstream could not be read: ::error:: annotation, and the repo is
#         added to FAILED_FILE so the workflow ends red once everything else
#         (index update, commit, mirror) has run.
#   soft  upstream answered but has nothing to publish (a new repo, a release
#         whose assets are still uploading): ::warning:: only.
#
# Logs go to stderr, kept entries to stdout.
#
# Usage: keep_previous_entries <user> <repo> <hard|soft> <reason>
#--------------------------------------------------------------------
keep_previous_entries() {
    local user="$1" repo="$2" severity="$3" reason="$4"
    local prev="" n=0 outcome

    if [[ -f "${REPO_DIR}/index.json" ]]; then
        prev=$(jq -c \
            --arg a "https://github.com/${user}/${repo}/" \
            --arg b "https://raw.githubusercontent.com/${user}/${repo}/" '
            .packages[]
            | select((.link // "" | ascii_downcase) as $l
                | ($l | startswith($a | ascii_downcase))
                  or ($l | startswith($b | ascii_downcase)))
        ' "${REPO_DIR}/index.json" 2>/dev/null || true)
    fi

    if [[ -n "$prev" ]]; then
        n=$(grep -c . <<< "$prev" || true)
        outcome="Keeping its ${n} existing index.json entries."
    else
        outcome="Nothing in index.json to keep."
    fi

    if [[ "$severity" == "hard" ]]; then
        echo "::error::${user}/${repo}: ${reason}. ${outcome}" >&2
        printf '%s: %s\n' "${user}/${repo}" "${reason}" >> "${FAILED_FILE}"
    else
        echo "::warning::${user}/${repo}: ${reason}. ${outcome}" >&2
    fi

    if [[ -n "$prev" ]]; then
        printf '%s\n' "$prev"
    fi
}

#--------------------------------------------------------------------
# Helper: one-line reason for a failed GitHub API request, from the HTTP
# status curl reported (000 = no response at all).
#
# Usage: api_failure_reason <http_code> <what was requested>
#--------------------------------------------------------------------
api_failure_reason() {
    case "$1" in
        200)     echo "unexpected response from the GitHub API for the $2" ;;
        000|"")  echo "no response from the GitHub API for the $2 (network error or timeout)" ;;
        *)       echo "GitHub API returned HTTP $1 for the $2 (deleted, renamed, made private, or API down?)" ;;
    esac
}

#--------------------------------------------------------------------
# Helper: fetch latest release SPKs for a repo and emit one
# index.json entry per unique SPK.
#
# Fetches both the latest full release and the latest pre-release
# (if they differ). Pre-release SPKs are always emitted with
# beta=true, overriding whatever the INFO file says.
#
# Deduplication rules:
#   - If a noarch SPK exists for a firmware range, it takes that range
#     exclusively and all arch-specific SPKs for the same range are
#     skipped (noarch wins).
#   - If no noarch exists, each arch gets its own entry (e.g. x86_64,
#     armv8, armv7 all with the same firmware range are all emitted).
#   - Duplicate SPKs with identical pkg+version+arch+firmware range
#     are skipped (safety net for repos that accidentally ship two
#     identically-named assets).
#
# For repos with legitimate multiple SPKs (e.g. one per DSM version
# with different os_min_ver/os_max_ver), each produces its own entry.
#
# Thumbnails are updated only when the package version has changed.
#
# pkgsite mode (4th arg = "pkgsite"): the .spk links come from scanning a
# vendor's package page (6th arg) for files starting with the 7th arg,
# instead of from GitHub. Nothing is mirrored: each entry's "link" points
# at the vendor's own server. An spk whose URL is already in index.json
# is reused as-is (its URL contains the version), so a daily run costs one
# page fetch until the vendor publishes a new version. Set
# SPK_FORCE_REFRESH=1 to rebuild everything. If the page yields no links,
# the entries already in index.json for that page are carried forward.
#
# If the repo can't be read (HTTP error, deleted/renamed/private repo, API
# outage) or has nothing to publish, make_entries does not let the package
# drop out of index.json: see keep_previous_entries. Unreadable repos also
# make the workflow finish red; the index update itself is never held back.
#
# Usage: make_entries <user> <repo> [changelog_spec] [noreleases|pkgsite] [branch] [page_url] [file_prefix]
#--------------------------------------------------------------------
make_entries() {
    local user="$1"
    local repo="$2"
    local changelog_spec="${3:-}"
    local noreleases="${4:-}"
    local branch="${5:-HEAD}"
    local pkgsite_url="${6:-}"
    local pkgsite_prefix="${7:-}"
    local tag version=""

    if [[ -z "$noreleases" ]]; then
        # Fetch recent releases and pick the latest full release and
        # latest pre-release separately (they may be the same release).
        local recent_releases rel_resp rel_code
        # -f matters: without it curl 8.x prints the body of every retried 5xx
        # attempt before the final one, which would corrupt the JSON.
        rel_resp=$(curl -fsSL --max-time 60 --retry 3 --retry-delay 5 \
            -H "Authorization: Bearer ${GH_TOKEN}" \
            -H "Accept: application/vnd.github+json" \
            -w "\n%{http_code}" \
            "https://api.github.com/repos/${user}/${repo}/releases?per_page=20" || true)
        rel_code="${rel_resp##*$'\n'}"
        recent_releases="${rel_resp%$'\n'*}"
        if [[ "$rel_code" != "200" ]] || ! jq -e 'type == "array"' <<< "$recent_releases" >/dev/null 2>&1; then
            keep_previous_entries "${user}" "${repo}" hard \
                "$(api_failure_reason "${rel_code}" "releases list")"
            return
        fi

        local latest_release latest_prerelease
        latest_release=$(   jq '[.[] | select(.prerelease == false)] | .[0] // empty' <<< "$recent_releases")
        latest_prerelease=$( jq --argjson r "${latest_release:-null}" '
            def parse_ver: ltrimstr("v") | gsub("-"; ".") | split(".") | map(tonumber? // 0);
            [.[] | select(.prerelease == true)] | .[0] |
            if . != null and ($r == null or
                (.tag_name | parse_ver) > ($r.tag_name | parse_ver)
            )
            then . else empty end' <<< "$recent_releases")

        echo "DEBUG latest_prerelease tag=$(jq -r '.tag_name // "empty"' <<< "${latest_prerelease:-null}")" >&2
        echo "DEBUG parse_ver check: $(jq -n '
          def parse_ver: ltrimstr("v") | split("[-.]") | map(tonumber? // 0);
          {
              prerelease: ("v1.5.99.3-beta" | parse_ver),
              stable: ("v1.5.2" | parse_ver),
              result: (("v1.5.99.3-beta" | parse_ver) > ("v1.5.2" | parse_ver))
          }')" >&2

        # Combine into a deduplicated array of releases to process
        local releases_to_process
        releases_to_process=$(jq -n \
            --argjson r  "${latest_release:-null}" \
            --argjson pr "${latest_prerelease:-null}" \
            '[$r, $pr] | map(select(. != null)) | unique_by(.id)')

        echo "DEBUG ${user}/${repo} releases_to_process:" >&2
        jq -r '.[] | "\(.tag_name) prerelease=\(.prerelease)"' <<< "$releases_to_process" >&2

        if [[ $(jq 'length' <<< "$releases_to_process") -eq 0 ]]; then
            keep_previous_entries "${user}" "${repo}" soft "no releases found"
            return
        fi

        # Use the latest full release tag as the canonical version;
        # fall back to the pre-release tag if there is no full release.
        tag=$(jq -r '
            (map(select(.prerelease == false)) | .[0].tag_name) //
            (.[0].tag_name) //
            empty' <<< "$releases_to_process")
        version="${tag#v}"

        local download_count
        download_count=$(get_total_downloads "${user}" "${repo}")

        # Collect all .spk asset URLs from both releases, noarch first
        local all_spk_urls=()
        while IFS= read -r spk_url; do
            all_spk_urls+=( "$spk_url" )
        done < <(jq -r '
            [.[].assets[] | select(.name | test("\\.spk$"; "i"))] |
            sort_by(if (.name | test("noarch"; "i")) then 0 else 1 end) |
            .[].browser_download_url' <<< "$releases_to_process")

        if [[ ${#all_spk_urls[@]} -eq 0 ]]; then
            keep_previous_entries "${user}" "${repo}" soft "release ${tag} has no .spk assets"
            return
        fi
    elif [[ "$noreleases" == "pkgsite" ]]; then
        # Vendor package page - scan it for .spk links (see header comment).
        # download_count will be 0 and size 0, same as the noreleases mode.
        local download_count=0
        local releases_to_process="[]"

        local all_spk_urls=()
        while IFS= read -r spk_url; do
            all_spk_urls+=( "$spk_url" )
        done < <(list_pkgsite_spks "${pkgsite_url}" "${pkgsite_prefix}")

        if [[ ${#all_spk_urls[@]} -eq 0 ]]; then
            echo "WARNING: No .spk links found at ${pkgsite_url} (fetch failed or page layout changed) — keeping the entries already in index.json." >&2
            if [[ -f "${REPO_DIR}/index.json" ]]; then
                jq -c --arg u "${pkgsite_url%/}/" \
                    '.packages[] | select((.link // "") | startswith($u))' \
                    "${REPO_DIR}/index.json" || true
            fi
            return
        fi
    else
        # No releases (noreleases) - find .spk files directly in the repo file tree.
        # download_count will be 0 (no releases = no release download stats).
        local download_count=0
        local releases_to_process="[]"

        local tree_resp tree_code tree_json
        tree_resp=$(curl -fsSL --max-time 60 --retry 3 --retry-delay 5 \
            -H "Authorization: Bearer ${GH_TOKEN}" \
            -H "Accept: application/vnd.github+json" \
            -w "\n%{http_code}" \
            "https://api.github.com/repos/${user}/${repo}/git/trees/${branch}?recursive=1" || true)
        tree_code="${tree_resp##*$'\n'}"
        tree_json="${tree_resp%$'\n'*}"
        if [[ "$tree_code" != "200" ]] || ! jq -e 'has("tree")' <<< "$tree_json" >/dev/null 2>&1; then
            keep_previous_entries "${user}" "${repo}" hard \
                "$(api_failure_reason "${tree_code}" "${branch} file tree")"
            return
        fi

        local all_spk_urls=()
        while IFS= read -r spk_url; do
            all_spk_urls+=( "$spk_url" )
        done < <(jq -r '
              [.tree[] | select(.type == "blob" and (.path | test("\\.spk$"; "i")))] |
              sort_by(if (.path | test("noarch"; "i")) then 0 else 1 end) |
              .[].path' <<< "$tree_json" \
            | grep -v '\[' \
            | sed 's| |%20|g; s|^|https://raw.githubusercontent.com/'"${user}"'/'"${repo}"'/'"${branch}"'/|')

        if [[ ${#all_spk_urls[@]} -eq 0 ]]; then
            keep_previous_entries "${user}" "${repo}" soft "no .spk files found in the ${branch} file tree"
            return
        fi
    fi

    # Fetch raw changelog content once for this repo.
    local change_raw=""
    if [[ -n "$changelog_spec" ]]; then
        for cl_branch in main master; do
            local try_url="https://raw.githubusercontent.com/${user}/${repo}/${cl_branch}/${changelog_spec##*:}"
            # changelog_spec may be bare filename or "6:path 7:path" — try bare first
            # (DSM-split paths are resolved per-SPK below)
            if [[ "$changelog_spec" != *:* ]]; then
                change_raw=$(curl -sSL --max-time 10 -w "\n%{http_code}" "$try_url" 2>/dev/null || true)
                local http_code="${change_raw##*$'\n'}"
                change_raw="${change_raw%$'\n'*}"
                if [[ "$http_code" == "200" && -n "$change_raw" ]]; then
                    break
                fi
                change_raw=""
            fi
        done
        echo "DEBUG change_raw length=${#change_raw} for ${user}/${repo}" >&2
    fi

    # Drop -static- SPKs when a non-static equivalent exists.
    # Strategy: for each -static- URL, derive the expected non-static
    # URL by removing "-static" from the filename, and check if that
    # URL is present in the list. If yes, skip the static one.
    local filtered_spk_urls=()
    for u in "${all_spk_urls[@]}"; do
        local basename_u
        basename_u=$(basename "$u")
        if [[ "$basename_u" == *-static-* ]]; then
            local non_static_basename="${basename_u/-static-/-}"
            local found=0
            for v in "${all_spk_urls[@]}"; do
                if [[ "$(basename "$v")" == "$non_static_basename" ]]; then
                    found=1
                    break
                fi
            done
            if [[ "$found" -eq 1 ]]; then
                echo "INFO: Dropping -static- SPK (non-static counterpart exists): ${basename_u}" >&2
                continue
            fi
        fi
        filtered_spk_urls+=( "$u" )
    done
    all_spk_urls=( "${filtered_spk_urls[@]}" )

    # seen_noarch_ranges tracks firmware ranges already claimed by a
    # noarch SPK.  Key: pkg|version|os_min_ver|os_max_ver
    # Once set, any arch-specific SPK with the same key is skipped.
    declare -A seen_noarch_ranges
    declare -A api_cache

    # seen_arch_keys prevents duplicate entries for the same
    # pkg+version+arch+firmware range (safety net).
    # Key: pkg|version|arch|os_min_ver|os_max_ver
    declare -A seen_arch_keys

    # Track which package names have had their thumbnail processed this
    # run, so multi-SPK repos (e.g. Transcode DSM 7.2 + 7.3) only
    # attempt the thumbnail once per thumb_key.
    declare -A thumbnail_done

    # Screenshot snapshot arrays, one per shot_key, fetched once per run.
    declare -A snapshot_cache

    local spk_url
    for spk_url in "${all_spk_urls[@]}"; do
        # pkgsite mode: this exact URL (version included) is already in
        # index.json, so reuse the entry and skip the INFO/icon downloads.
        if [[ "$noreleases" == "pkgsite" && -z "${SPK_FORCE_REFRESH:-}" && -f "${REPO_DIR}/index.json" ]]; then
            local cached
            cached=$(jq -c --arg l "${spk_url}" \
                'first(.packages[] | select(.link == $l)) // empty' \
                "${REPO_DIR}/index.json" 2>/dev/null || true)
            if [[ -n "$cached" ]]; then
                echo "INFO: ${spk_url##*/} is already in index.json — reusing entry." >&2
                printf '%s\n' "$cached"
                continue
            fi
        fi

        local info
        info=$(fetch_info_from_spk "${spk_url}")

        if [[ -z "$info" ]]; then
            echo "WARNING: Could not extract INFO from ${spk_url}" >&2
            continue
        fi

        # Read core fields from INFO
        local pkg arch exclude_arch exclude_model os_min_ver os_max_ver
        pkg=$(        info_get "$info" "package")
        arch=$(       info_get "$info" "arch")
        exclude_arch=$(info_get "$info" "exclude_arch")
        exclude_model=$(info_get "$info" "exclude_model")
        os_min_ver=$( info_get "$info" "os_min_ver")
        os_max_ver=$( info_get "$info" "os_max_ver")

        # For noreleases repos, version comes from INFO rather than a release tag
        [[ -n "$noreleases" ]] && version=$(info_get "$info" "version")

        # Skip packages older than DSM 6, except SRM (1.x/2.x, small build numbers)
        # and DSM Enterprise (1.x, build >= 100000).
        local min_ver="${os_min_ver:-$(info_get "$info" "firmware")}"
        local min_build="${min_ver##*-}"
        local os_family="dsm"
        if [[ -n "$min_ver" && "${min_ver%%.*}" -lt 6 ]]; then
           if [[ "${min_ver%%.*}" =~ ^[12]$ && "$min_build" =~ ^[0-9]+$ ]]; then
              if [[ "$min_build" -ge 100000 ]]; then
                 os_family="dsm_enterprise"
              else
                 os_family="srm"
              fi
              echo "INFO: Keeping ${os_family} SPK $(basename "${spk_url}") (os_min_ver=${min_ver})" >&2
              if [[ "$arch" == "noarch" ]]; then
                 echo "WARNING: ${os_family} SPK $(basename "${spk_url}") has arch=noarch; it should list its platforms in INFO" >&2
              fi
           else
              echo "INFO: Skipping $(basename "${spk_url}") (os_min_ver=${min_ver} < 6)" >&2
              continue
           fi
        fi

        # Deduplication — see function header comment for rules.
        local spk_version
        spk_version=$(info_get "$info" "version")
        [[ -z "$spk_version" ]] && spk_version="${version}"
        local range_key="${pkg}|${spk_version}|${os_min_ver}|${os_max_ver}"
        local arch_key="${pkg}|${spk_version}|${arch}|${os_min_ver}|${os_max_ver}"

        if [[ "$arch" == "noarch" ]]; then
            # noarch claims this firmware range; mark it so arch-specifics skip it
            seen_noarch_ranges[$range_key]=1
        else
            # Skip if a noarch SPK already claimed this firmware range
            if [[ -n "${seen_noarch_ranges[$range_key]+x}" ]]; then
                echo "INFO: Skipping ${arch} SPK (noarch covers ${os_min_ver}..${os_max_ver}): $(basename "${spk_url}")" >&2
                continue
            fi
        fi

        echo "DEBUG arch_key='${arch_key}' seen=${seen_arch_keys[$arch_key]+set}" >&2

        # Skip exact duplicate (same pkg+version+arch+firmware range)
        if [[ -n "${seen_arch_keys[$arch_key]+x}" ]]; then
            echo "INFO: Skipping duplicate ${arch} SPK: $(basename "${spk_url}")" >&2
            continue
        fi
        seen_arch_keys[$arch_key]=1

        # beta: GitHub pre-release flag is authoritative.
        # If GitHub marks it as a pre-release, beta=true regardless of INFO.
        # If it's a full release, fall back to the INFO beta= field.
        # Normalise any non-standard INFO values (1, yes, True, etc).
        local is_prerelease
        is_prerelease=$(jq -r --arg url "${spk_url}" \
            'map(select(any(.assets[]; .browser_download_url == $url))) | .[0].prerelease // false' \
            <<< "$releases_to_process" | head -1)

        local beta
        beta=$(info_get "$info" "beta")

        echo "DEBUG beta from INFO='${beta}' for $(basename "${spk_url}")" >&2

        echo "DEBUG is_prerelease='${is_prerelease}' for ${spk_url}" >&2

        if [[ "${is_prerelease}" == "true" ]]; then
            beta="true"
        elif [[ -z "$beta" ]]; then
            beta="false"
        fi
        case "${beta,,}" in
            true|1|yes) beta="true" ;;
            *)          beta="false" ;;
        esac

        # Derive a unique thumbnail key per DSM/SRM version.
        # Packages with an os_max_ver (e.g. DSM6) get a _DSM<major> suffix
        # so they get their own thumbnail file and URL distinct from DSM7+.
        local thumb_key="${pkg}"
        if [[ "$os_family" == "srm" ]]; then
            thumb_key="${pkg}_SRM"
        elif [[ "$os_family" == "dsm" && -n "$os_max_ver" && ! "$os_max_ver" =~ ^9\.9-9{5,6}$ ]]; then
            local dsm_major="${os_max_ver%%.*}"
            thumb_key="${pkg}_DSM${dsm_major}"
        fi

        # Screenshots are shared by stable and beta, so key them on the
        # thumb_key before the -beta suffix is added. The variant is the
        # part after "<pkg>_" ("" for DSM 7+, "DSM6", "SRM") and is also the
        # name of the optional screenshots/ sub-folder in the package repo.
        local shot_key="${thumb_key}"
        local shot_variant="${thumb_key#"${pkg}"}"
        shot_variant="${shot_variant#_}"

        # Append -beta suffix for pre-release packages so they get a distinct
        # thumbnail with a BETA overlay rather than sharing the stable thumbnail.
        if [[ "${is_prerelease}" == "true" ]]; then
            thumb_key="${thumb_key}-beta"
        fi

        # Update thumbnail once per thumb_key, only if version changed
        if [[ -z "${thumbnail_done[$thumb_key]+x}" ]]; then
            maybe_update_thumbnail "${spk_url}" "${pkg}" "${version}" "${thumb_key}" "${user}" "${repo}" "${is_prerelease}" "${branch}"
            thumbnail_done[$thumb_key]=1
        fi

        # Screenshots: copied from the package repo's screenshots/ folder.
        # Vendor package pages (pkgsite) have no repo to read from.
        if [[ -z "${snapshot_cache[$shot_key]+x}" ]]; then
            if [[ "$noreleases" == "pkgsite" ]]; then
                snapshot_cache[$shot_key]='[]'
            else
                snapshot_cache[$shot_key]=$(maybe_update_screenshots "${user}" "${repo}" "${shot_key}" "${shot_variant}" "${branch}")
            fi
        fi
        local snapshot_json="${snapshot_cache[$shot_key]}"

        #---- Changelog extraction ------------------------------------------------
        local changelog_json='{}'

        # Prefer the changelog embedded directly in the SPK's own INFO file.
        # Many 3rd-party packages ship a changelog= key (and sometimes
        # localised changelog_<lang>= keys, same convention as
        # displayname_<lang>= / description_<lang>=). It's always correct
        # for this exact version/SPK, so when present it wins over
        # changelog_spec, needs no external file fetch, and no API call —
        # this is what keeps the workflow from breaking every time a repo
        # renames or restructures its changelog file.
        local info_changelog
        info_changelog=$(info_get "$info" "changelog")

        if [[ -n "$info_changelog" ]]; then
            echo "INFO: Using changelog from ${pkg}'s INFO file (skipping changelog_spec)." >&2

            local info_changelog_langs
            info_changelog_langs=$(echo "$info" | grep -E '^changelog_[a-z]+=' | \
                sed 's/^changelog_\([a-z]*\)=\(.*\)$/\1 \2/' | \
                while IFS=' ' read -r lang val; do
                    val="${val#\"}" ; val="${val%\"}"
                    val="${val#\'}" ; val="${val%\'}"
                    val=$(sanitize_changelog_html "$val")
                    jq -n --arg k "changelog_${lang}" --arg v "$val" '{($k): $v}'
                done | jq -s 'add // {}')
            [[ -z "$info_changelog_langs" ]] && info_changelog_langs='{}'

            changelog_json=$(jq -n \
                --arg cl "$(sanitize_changelog_html "$info_changelog")" \
                --argjson extra "${info_changelog_langs}" \
                '{changelog: $cl} + $extra')

        elif [[ -n "$changelog_spec" ]]; then
            local spk_change_raw="$change_raw"
            echo "DEBUG spk_change_raw assigned length=${#spk_change_raw} changelog_spec='${changelog_spec}'" >&2

            # For DSM-split specs ("6:PKG_DSM6/CHANGELOG 7:PKG_DSM7/CHANGELOG"),
            # pick the path matching this SPK's DSM major version.
            if [[ "$changelog_spec" == *:* ]]; then
            local dsm_major="${os_min_ver%%.*}"
            local matched_path=""
            for entry in $changelog_spec; do
                local prefix="${entry%%:*}"
                local path="${entry##*:}"
                if [[ "$prefix" == "$dsm_major" ]]; then
                    matched_path="$path"
                    break
                fi
            done

            # For beta SPKs try CHANGELOG_CURRENT_BETA first, fall back to CHANGELOG
            local paths_to_try=()
            if [[ "${is_prerelease}" == "true" && -n "$matched_path" ]]; then
                paths_to_try+=( "${matched_path}_CURRENT_BETA" "$matched_path" )
            elif [[ -n "$matched_path" ]]; then
                paths_to_try+=( "$matched_path" )
            fi

            spk_change_raw=""
            for path in "${paths_to_try[@]}"; do
                for cl_branch in main master; do
                    local try_url="https://raw.githubusercontent.com/${user}/${repo}/${cl_branch}/${path}"
                    local raw
                    raw=$(curl -sSL --max-time 10 -w "\n%{http_code}" "$try_url" 2>/dev/null || true)
                    local http_code="${raw##*$'\n'}"
                    raw="${raw%$'\n'*}"
                    if [[ "$http_code" == "200" && -n "$raw" ]]; then
                        spk_change_raw="$raw"
                        break 2
                    fi
                done
            done
        fi

        # For version matching, also prepare a date-stripped fallback version
        local match_version="${spk_version}"
        local match_version_short=""
        #if [[ "$match_version" =~ ^([0-9]+\.[0-9]+\.[0-9]+)-[0-9]{8}$ ]]; then
        if [[ "$match_version" =~ ^([0-9]+\.[0-9]+\.[0-9]+)-[0-9]+$ ]]; then
            match_version_short="${BASH_REMATCH[1]}"
        fi

        echo "DEBUG spk_change_raw length=${#spk_change_raw} for ${user}/${repo}" >&2

        # Call the Anthropic API to extract changelog for this version + all languages
        if [[ -n "$spk_change_raw" ]]; then
            local prompt
            prompt="Extract the changelog entries for version ${match_version} from this changelog file.
        If version ${match_version} is not found, try matching ${match_version_short:-${match_version}} instead (ignoring any date suffix).
        Return ONLY a raw JSON object with no markdown formatting, no code fences, no backticks.
        Map DSM language codes to numbered lists, using these codes: enu, ger, fre, ita, spn, jpn, cht, chs, krn, dan, nor, sve, nld, rus, plk, ptb, hun, trk, csy.
        Only include languages actually present in the changelog. Always include enu (use English entries, or translate from the only language present if English is absent).
        Format each value as a plain numbered list: \"1. First item.\n2. Second item.\"
        Indented sub-bullets are separate items: give every bullet, including indented sub-bullets, its own number, in the order they appear in the file.
        No markdown, no preamble, no version header, no language label. If the version is not found return {}.
        Example output: {\"enu\":\"1. Fixed login bug.\n2. Improved performance.\",\"ger\":\"1. Login-Fehler behoben.\n2. Leistung verbessert.\"}

        Changelog:
        ${spk_change_raw}"
        # ^^^ closing quote of prompt string is above

            local api_response=""
            local api_cache_key
            api_cache_key=$(printf '%s' "$prompt" | md5sum | cut -d' ' -f1)
            if [[ -n "${api_cache[$api_cache_key]+x}" ]]; then
                echo "INFO: Reusing changelog API result for ${pkg} ${spk_version}." >&2
                api_response="${api_cache[$api_cache_key]}"
            else
                local _delay=15
                for _retry in 1 2 3; do
                    api_response=$(curl -s https://api.anthropic.com/v1/messages \
                        -H "x-api-key: ${ANTHROPIC_API_KEY}" \
                        -H "anthropic-version: 2023-06-01" \
                        -H "content-type: application/json" \
                        -d "$(jq -n --arg prompt "$prompt" '{
                            model: "claude-haiku-4-5-20251001",
                            max_tokens: 512,
                            temperature: 0,
                            messages: [{ role: "user", content: $prompt }]
                        }')" 2>/dev/null || true)
                    if ! echo "$api_response" | jq -e '.error.type == "overloaded_error"' >/dev/null 2>&1; then
                        break
                    fi
                    echo "WARNING: API overloaded, retrying in ${_delay}s (attempt ${_retry}/3)..." >&2
                    sleep "${_delay}"
                    _delay=$(( _delay * 2 ))
                done
                # Only cache real responses, not errors
                if jq -e '.content[0].text' >/dev/null 2>&1 <<< "$api_response"; then
                    api_cache[$api_cache_key]="$api_response"
                fi
            fi

            echo "DEBUG api_response=${api_response}" >&2

            # Strip markdown code fences if present
            lang_map=$(echo "$api_response" \
                | jq -r '.content[0].text // ""' 2>/dev/null \
                | sed '/^```/d' \
                || true)

            echo "DEBUG lang_map='${lang_map}'" >&2

            if echo "$lang_map" | jq -e 'type == "object"' >/dev/null 2>&1; then
                changelog_json=$(echo "$lang_map" | jq -c '
                    to_entries |
                    map(if .key == "enu"
                        then { key: "changelog", value: .value }
                        else { key: ("changelog_" + .key), value: .value }
                        end) |
                    from_entries')
            else
                echo "WARNING: Unexpected changelog API response for ${user}/${repo} ${spk_version}" >&2
                changelog_json='{}'
            fi
        fi
    fi
    #---- End changelog extraction --------------------------------------------

    # Fall back 1: if the API extraction failed (billing, rate limit, network,
    # unexpected response), parse the raw changelog file directly in bash to
    # get THIS version's own English release notes. No translations, but
    # correct and specific to the version being processed — never a stale
    # or unrelated version's text.
    if [[ "$changelog_json" == '{}' && -n "${spk_change_raw:-}" ]]; then
        local extracted_enu
        extracted_enu=$(extract_changelog_section "${spk_change_raw}" "${match_version}")
        if [[ -z "$extracted_enu" && -n "$match_version_short" ]]; then
            extracted_enu=$(extract_changelog_section "${spk_change_raw}" "${match_version_short}")
        fi
        if [[ -n "$extracted_enu" ]]; then
            echo "INFO: API changelog extraction failed for ${pkg} ${spk_version} — using bash-parsed English changelog instead." >&2
            changelog_json=$(jq -n --arg cl "$extracted_enu" '{changelog: $cl}')
        else
            echo "WARNING: Could not locate version ${match_version} header in changelog for ${pkg} — bash fallback found nothing." >&2
        fi
    fi

    # Fall back 2: only reached if the bash parse above also came up empty
    # (e.g. non-standard changelog format). Reuse a previous changelog from
    # index.json, but ONLY if it was recorded for this exact version — never
    # substitute a different version's text.
    if [[ "$changelog_json" == '{}' && -f "${REPO_DIR}/index.json" ]]; then
        local existing_cl
        existing_cl=$(jq -rc --arg pkg "$pkg" --arg ver "$spk_version" '
            first(
                .packages[] | select(.package == $pkg and .version == $ver and (.changelog // "") != "") |
                { changelog: .changelog } +
                (to_entries | map(select(.key | startswith("changelog_"))) | from_entries)
            ) // {}
        ' "${REPO_DIR}/index.json" 2>/dev/null || echo '{}')
        if [[ "$existing_cl" != '{}' ]]; then
            echo "INFO: Reusing previously-recorded changelog for ${pkg} ${spk_version} (same version already in index.json)." >&2
            changelog_json="$existing_cl"
        fi
    fi

    # Read remaining metadata from INFO — all fields verbatim, no substitution
    local dname desc maintainer maintainer_url distributor distributor_url support_url
    dname=$(           info_get "$info" "displayname")
    [[ -z "$dname" ]]  && dname="$pkg"
    desc=$(            info_get "$info" "description")
    maintainer=$(      info_get "$info" "maintainer")
    maintainer_url=$(  info_get "$info" "maintainer_url")
    distributor=$(     info_get "$info" "distributor")
    distributor_url=$( info_get "$info" "distributor_url")
    support_url=$(     info_get "$info" "support_url")

    # Collect localised displayname_<lang> fields from INFO
    local dname_langs
    dname_langs=$(echo "$info" | grep -E '^displayname_[a-z]+=' | \
        sed 's/^displayname_\([a-z]*\)=\(.*\)$/\1 \2/' | \
        while IFS=' ' read -r lang val; do
            val="${val#\"}" ; val="${val%\"}"
            val="${val#\'}" ; val="${val%\'}"
            printf '"%s":"%s"\n' "dname_${lang}" "$val"
        done | paste -sd ',' | sed 's/^/{/;s/$/}/')
    [[ -z "$dname_langs" || "$dname_langs" == "{}" ]] && dname_langs="{}"

    # Collect localised description_<lang> fields from INFO
    local desc_langs
    desc_langs=$(echo "$info" | grep -E '^description_[a-z]+=' | \
        sed 's/^description_\([a-z]*\)=\(.*\)$/\1 \2/' | \
        while IFS=' ' read -r lang val; do
            val="${val#\"}" ; val="${val%\"}"
            val="${val#\'}" ; val="${val%\'}"
            printf '"%s":"%s"\n' "desc_${lang}" "$val"
        done | paste -sd ',' | sed 's/^/{/;s/$/}/')
    [[ -z "$desc_langs" || "$desc_langs" == "{}" ]] && desc_langs="{}"

    # Firmware: prefer os_min_ver; fall back to the INFO firmware= key
    # (DSM6 packages use firmware= instead of os_min_ver=); last
    # resort is a safe default.
    local firmware="${os_min_ver}"
    [[ -z "$firmware" ]] && firmware=$(info_get "$info" "firmware")
    [[ -z "$firmware" ]] && firmware="7.0-0000"

    # os_max_ver: treat "9.9-99999" or absent as no upper bound
    local max_ver_json="null"
    if [[ -n "$os_max_ver" && ! "$os_max_ver" =~ ^9\.9-9{5,6}$ ]]; then
        max_ver_json="\"${os_max_ver}\""
    fi

    local size=0
    if [[ -z "$noreleases" ]]; then
        size=$(jq -r --arg url "${spk_url}" \
            '.[].assets[] | select(.browser_download_url == $url) | .size' \
            <<< "$releases_to_process" | head -1)
        size="${size:-0}"
    fi

    local thumb_base="https://007revad.github.io/${REPO_DIR}/thumbnails/${thumb_key}"
    local thumbnail_72="${thumb_base}_72.png"
    local thumbnail_256="${thumb_base}_256.png"

    echo "DEBUG changelog_json='${changelog_json}'" >&2

    local changelog_enu=""
    local changelog_extra="{}"
    if printf '%s' "${changelog_json}" | jq -e 'type == "object"' >/dev/null 2>&1; then
        changelog_enu=$(printf '%s' "${changelog_json}" | jq -r '.changelog // ""')
        changelog_extra=$(printf '%s' "${changelog_json}" | jq -c 'del(.changelog)')
    fi

    # Package Center renders the changelog field as HTML, not plain text,
    # so a bare "\n" between numbered entries collapses to nothing and the
    # whole changelog runs together on one line. Everything above this
    # point (extraction, INFO sanitization, reuse-from-index.json) stores
    # changelogs in the plain "1. First.\n2. Second." format on purpose,
    # so it stays comparable and reusable across runs. Convert to real
    # <br/> line breaks only here, right before publishing.
    changelog_enu="${changelog_enu//$'\n'/<br/> }"
    changelog_extra=$(printf '%s' "${changelog_extra}" | jq -c 'map_values(gsub("\n"; "<br/> "))')

    jq -n \
        --arg package              "${pkg}" \
        --arg version              "${spk_version}" \
        --arg dname                "${dname}" \
        --argjson dname_langs      "${dname_langs}" \
        --arg desc                 "${desc}" \
        --argjson desc_langs       "${desc_langs}" \
        --arg maintainer           "${maintainer}" \
        --arg maintainer_url       "${maintainer_url}" \
        --arg distributor          "${distributor}" \
        --arg dist_url             "${distributor_url}" \
        --arg support_url          "${support_url}" \
        --arg report_url           "${support_url}" \
        --arg link                 "${spk_url}" \
        --arg arch                 "${arch}" \
        --arg exclude_arch         "${exclude_arch}" \
        --arg exclude_model        "${exclude_model}" \
        --arg firmware             "${firmware}" \
        --argjson os_max_ver       "${max_ver_json}" \
        --arg thumbnail_72         "${thumbnail_72}" \
        --arg thumbnail_256        "${thumbnail_256}" \
        --argjson beta             "${beta}" \
        --argjson size             "${size}" \
        --argjson snapshot         "${snapshot_json}" \
        --argjson download_count   "${download_count}" \
        --arg changelog            "${changelog_enu}" \
        --argjson changelog_extra  "${changelog_extra}" \
        '{
            package:               $package,
            version:               $version,
            dname:                 $dname,
            desc:                  $desc,
            maintainer:            $maintainer,
            maintainer_url:        $maintainer_url,
            distributor:           $distributor,
            distributor_url:       $dist_url,
            support_url:           $support_url,
            report_url:            $report_url,
            link:                  $link,
            arch:                  $arch,
            exclude_arch:          (if $exclude_arch == "" then null else $exclude_arch end),
            exclude_model:         (if $exclude_model == "" then null else $exclude_model end),
            firmware:              $firmware,
            os_max_ver:            $os_max_ver,
            thumbnail:             [$thumbnail_72, $thumbnail_256],
            snapshot:              $snapshot,
            beta:                  $beta,
            size:                  $size,
            download_count:        $download_count,
            recent_download_count: $download_count
        } + $dname_langs + $desc_langs + $changelog_extra + {changelog: $changelog}'
    done
}

#--------------------------------------------------------------------
# Build each package entry.
# To add a new package, append one make_entries line here.
#--------------------------------------------------------------------
entries=()

# 007revad repos
entries+=( "$(make_entries "007revad" "Synology_Ookla_Speedtest"     "CHANGES.txt")" )
entries+=( "$(make_entries "007revad" "Synology_Open_Speedtest"      "CHANGES.txt")" )
entries+=( "$(make_entries "007revad" "Synology_Libre_Speedtest"     "CHANGES.txt")" )
entries+=( "$(make_entries "007revad" "Transcode_for_x25"            "CHANGES.txt")" )
entries+=( "$(make_entries "007revad" "DSM_Notify"                   "CHANGES.txt")" )
entries+=( "$(make_entries "007revad" "Synology_drive_info"          "CHANGES.txt")" )
entries+=( "$(make_entries "007revad" "Synology_AQC_Unlock"          "CHANGES.txt")" )
entries+=( "$(make_entries "007revad" "Syno_Package_Source_Manager"  "CHANGES.txt")" )
entries+=( "$(make_entries "007revad" "Syno_CPU_Temperature"         "CHANGES.txt")" )
entries+=( "$(make_entries "007revad" "Synology_iperf3_Speedtest"    "CHANGES.txt")" )
entries+=( "$(make_entries "007revad" "Syno_Toolbox"                 "CHANGES.txt")" )
entries+=( "$(make_entries "007revad" "Syno_App_Mover"               "CHANGES.txt")" )
entries+=( "$(make_entries "007revad" "Synology_Medusa"              "CHANGES.txt")" )
entries+=( "$(make_entries "007revad" "Syno_reduce_eMMC_wear"        "CHANGES.txt")" )
entries+=( "$(make_entries "007revad" "Syno_Tailscale_Updater"       "CHANGES.txt")" )
#entries+=( "$(make_entries "007revad" "DSM_email_styler"             "CHANGES.txt")" )

# Friends' repos
entries+=( "$(make_entries "PeterSuh-Q3" "SynoSmartInfo"             "")" )
entries+=( "$(make_entries "toafez"      "AutoPilot"                 "CHANGELOG")" )
entries+=( "$(make_entries "toafez"      "LogAnalysis"               "CHANGELOG")" )
entries+=( "$(make_entries "schmidhorst" "synology-autorun"          "CHANGELOG")" )
entries+=( "$(make_entries "geimist"     "synOCR"                    "6:PKG_DSM6/CHANGELOG 7:PKG_DSM7/CHANGELOG")" )
entries+=( "$(make_entries "geimist"     "Update_Blocklist"          "spk/CHANGELOG")" )
entries+=( "$(make_entries "dei79"       "disk-shell"                "")" )
entries+=( "$(make_entries "holg"        "ds-video-hevc"             "")" )

entries+=( "$(make_entries "eizedev"     "AirConnect-Synology"       "")" )
entries+=( "$(make_entries "eizedev"     "SpotConnect-Synology"      "")" )

entries+=( "$(make_entries "rylos"       "synofile"                  "CHANGES.txt")" )
entries+=( "$(make_entries "rylos"       "btrbk-nas"                 "CHANGES.txt")" )

entries+=( "$(make_entries "jbdemonte"   "synology-archive-station"  "")" )

entries+=( "$(make_entries "Drax1984"     "DS-Video-Revival"         "")" )

entries+=( "$(make_entries "SoulInfernoDE" "synology-dsm-dark-mode"  "")" )
entries+=( "$(make_entries "SoulInfernoDE" "synology-advanced-acme"  "")" )

#entries+=( "$(make_entries "bb-qq"          "aqc111"                "")" )
#entries+=( "$(make_entries "bb-qq"          "r8152"                 "")" )
#entries+=( "$(make_entries "bb-qq"          "uas"                   "")" )
#entries+=( "$(make_entries "efren-builder"  "synology-uptime-kuma   "CHANGELOG.md")" )  # Newer version on synocommunity

# Company's repos
entries+=( "$(make_entries "homebridge"  "homebridge-syno-spk"       "")" )
#entries+=( "$(make_entries "TechHutTV"  "netbird-dsm"               "")" )
entries+=( "$(make_entries "netbirdio"   "netbird-synology"          "")" )

# repos with spk files in repo file tree
#entries+=( "$(make_entries "BenjV" "SYNO-packages" ""                "noreleases")" )

# repos with spk files in repo branch file tree
entries+=( "$(make_entries "phamduybk" "rabitpos" "" "noreleases" "synology-spk")" )

# Vendor package pages: the spk files stay on the vendor's server and index.json
# only links to them. Tailscale's own spks (DSM 6 and DSM 7) from pkgs.tailscale.com.
#entries+=( "$(make_entries "tailscale" "tailscale" "" "pkgsite" "HEAD" "https://pkgs.tailscale.com/stable/" "tailscale")" )

#--------------------------------------------------------------------
# Combine into final index.json
#--------------------------------------------------------------------
printf '%s\n' "${entries[@]}" | jq -s '{"packages": .}' > ${REPO_DIR}/index.json

echo "Generated ${REPO_DIR}/index.json:"
cat ${REPO_DIR}/index.json

#--------------------------------------------------------------------
# Report upstream repos that could not be read (see keep_previous_entries).
# The script still exits 0 here so the index update, commit and mirror steps
# run; the workflow's last step fails the run when upstream_failures is set.
#--------------------------------------------------------------------
if [[ -s "${FAILED_FILE}" ]]; then
    n_failed=$(grep -c . "${FAILED_FILE}" || true)
    echo "" >&2
    echo "::error::${n_failed} upstream repo(s) could not be read; their previous index.json entries were kept:" >&2
    sed 's/^/    /' "${FAILED_FILE}" >&2
    if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
        {
            echo "### Upstream repos that could not be read"
            echo
            sed 's/^/- /' "${FAILED_FILE}"
            echo
            echo "Their previous index.json entries were kept, so the packages are still listed."
        } >> "${GITHUB_STEP_SUMMARY}"
    fi
    if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
        echo "upstream_failures=${n_failed}" >> "${GITHUB_OUTPUT}"
    fi
fi
