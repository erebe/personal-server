#!/usr/bin/env bash
# Newest pinned linuxserver/nextcloud build per major, with its build date and php-fpm.
# Usage: tags.sh [min_major]        e.g. tags.sh 31
#
# Reads GitHub releases rather than Docker Hub tags: they list newest first across
# both streams (`<ver>-lsN` and `previous-<ver>-lsN`), whose lsN counters are
# unrelated, so sorting Docker tags by build number picks the wrong one.
set -euo pipefail

repo=linuxserver/docker-nextcloud
min=${1:-0}

gh api "repos/$repo/releases?per_page=100" --paginate \
    --jq '.[] | select(.tag_name | test("^(previous-)?[0-9]+\\.[0-9]+\\.[0-9]+-ls[0-9]+$"))
              | [.tag_name, .published_at[:10]] | @tsv' |
{
    declare -A seen
    while IFS=$'\t' read -r tag date; do
        v=${tag#previous-}
        major=${v%%.*}
        (( major >= min )) || continue
        [[ -z ${seen[$major]:-} ]] || continue
        seen[$major]=1
        php=$(gh api "repos/$repo/contents/package_versions.txt?ref=$tag" \
                -H "Accept: application/vnd.github.raw" 2>/dev/null \
              | awk '$1 ~ /^php8[0-9]-fpm$/ { print $2; exit }')
        # A release whose image never reached Docker Hub would fail `just nextcloud` later.
        crane digest "docker.io/linuxserver/nextcloud:$tag" >/dev/null 2>&1 || tag="$tag (NOT ON DOCKER HUB)"
        printf '%s\t%s\t%s\tphp-fpm %s\n' "$major" "$tag" "$date" "${php:-?}"
    done
} | sort -n
