#!/usr/bin/env bash
# debian-mirror-select.sh - benchmark Debian mirrors and switch apt to one of them.
#
# Works like the installer's mirror chooser (same Mirrors.masterlist, pick a
# country), but measures every mirror and shows the 5 fastest. Rewrites the
# archive URIs in /etc/apt/sources.list.d/debian*.sources (deb822 format) and
# leaves security.debian.org / debian-security entries alone.
#
# Usage: sudo ./debian-mirror-select.sh [-c CC|ALL] [-s SUITE] [-a ARCH] [-n]
#   -c CC     country code to test (e.g. US), or ALL; prompts if omitted
#   -s SUITE  suite to test against (default: VERSION_CODENAME from os-release)
#   -a ARCH   architecture (default: dpkg --print-architecture)
#   -n        dry run: benchmark and show the diff, but change nothing

set -euo pipefail

MASTERLIST_URL="https://mirror-master.debian.org/status/Mirrors.masterlist"
SOURCES_GLOB="${SOURCES_GLOB:-/etc/apt/sources.list.d/debian*.sources}"
PARALLEL=24          # concurrent latency probes
SPEED_CANDIDATES=10  # how many lowest-latency mirrors get a throughput test
SPEED_SECONDS=6      # max seconds per throughput test
TOP=5

country="" suite="" arch="" dry_run=0

die() { echo "error: $*" >&2; exit 1; }

while getopts ":c:s:a:nh" opt; do
    case $opt in
        c) country=${OPTARG^^} ;;
        s) suite=$OPTARG ;;
        a) arch=$OPTARG ;;
        n) dry_run=1 ;;
        h) sed -n '2,/^$/s/^# \{0,1\}//p' "$0"; exit 0 ;;
        *) die "bad option -$OPTARG (try -h)" ;;
    esac
done

command -v curl >/dev/null || die "curl is required (apt install curl)"
[[ $dry_run -eq 1 || $EUID -eq 0 ]] || die "run with sudo (or use -n for a dry run)"

if [[ -z $suite ]]; then
    # shellcheck disable=SC1091
    suite=$(. /etc/os-release && echo "${VERSION_CODENAME:-}")
    [[ -n $suite ]] || die "could not detect suite; pass -s"
fi
if [[ -z $arch ]]; then
    arch=$(dpkg --print-architecture 2>/dev/null) || die "could not detect architecture; pass -a"
fi

shopt -s nullglob
# shellcheck disable=SC2206
files=( $SOURCES_GLOB )
shopt -u nullglob
[[ ${#files[@]} -gt 0 ]] || die "no files match $SOURCES_GLOB"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# --- 1. mirror list -------------------------------------------------------

echo "Fetching mirror list..."
curl -fsS --max-time 30 -o "$tmp/masterlist" "$MASTERLIST_URL" \
    || die "could not download $MASTERLIST_URL"

# One line per usable mirror: site<TAB>path<TAB>CC<TAB>country name
awk -v arch="$arch" '
    function flush() {
        if (site != "" && path != "" && (archs == "" || index(" " archs " ", " " arch " ")))
            print site "\t" path "\t" cc "\t" cname
        site = path = cc = cname = archs = ""
    }
    /^$/                     { flush(); next }
    /^Site:/                 { site = $2 }
    /^Archive-http:/         { path = $2 }
    /^Archive-architecture:/ { sub(/^[^:]*: */, ""); archs = $0 }
    /^Country:/              { cc = $2; sub(/^[^:]*: *[^ ]+ */, ""); cname = $0 }
    END                      { flush() }
' "$tmp/masterlist" |
    # only plain hostnames and paths; this text ends up in URLs and sources files
    grep -E $'^[A-Za-z0-9.-]+\t/[A-Za-z0-9._/~-]*\t' > "$tmp/mirrors" || true

[[ -s $tmp/mirrors ]] || die "no mirrors in the list carry $arch"

# Current archive host(s), for the default country and the "current" marker
current_hosts=$(grep -hE '^URIs:' "${files[@]}" | tr ' ' '\n' | grep -E '^https?://' \
    | grep -v security | sed -E 's#^https?://([^/]+).*#\1#' | sort -u)

# --- 2. country -----------------------------------------------------------

if [[ -z $country ]]; then
    default_cc=""
    for h in $current_hosts; do
        default_cc=$(awk -F'\t' -v h="$h" '$1 == h && $3 != "" { print $3; exit }' "$tmp/mirrors")
        [[ -n $default_cc ]] && break
    done

    echo
    echo "Countries with $arch mirrors:"
    awk -F'\t' '$3 != "" { n[$3]++; name[$3] = $4 }
        END { for (c in n) printf "%s  %-24.24s %3d\n", c, name[c], n[c] }' "$tmp/mirrors" \
        | sort | column -c "${COLUMNS:-120}"
    echo
    read -rp "Country code to test, or ALL [${default_cc:-US}]: " country
    country=${country:-${default_cc:-US}}
    country=${country^^}
fi

if [[ $country == ALL ]]; then
    cp "$tmp/mirrors" "$tmp/selected"
else
    awk -F'\t' -v c="$country" '$3 == c' "$tmp/mirrors" > "$tmp/selected"
    [[ -s $tmp/selected ]] || die "no $arch mirrors listed for country '$country'"
fi
# deb.debian.org (CDN) is always worth comparing against
grep -q $'^deb\.debian\.org\t' "$tmp/selected" \
    || grep $'^deb\.debian\.org\t' "$tmp/mirrors" >> "$tmp/selected" || true

# --- 3. latency (parallel) ------------------------------------------------

total=$(wc -l < "$tmp/selected")
echo
echo "Probing $total mirrors for $suite/$arch (latency)..."

# The Release file is small: time-to-first-byte approximates latency, and a
# 200 proves the mirror actually carries this suite.
awk -F'\t' -v s="$suite" '{ print "http://" $1 $2 "dists/" s "/Release" }' "$tmp/selected" \
    | xargs -P "$PARALLEL" -I{} curl -s -o /dev/null --connect-timeout 3 --max-time 5 \
        -w '%{http_code} %{time_starttransfer} %{url_effective}\n' {} \
    > "$tmp/latency" || true

awk '$1 == 200 { sub("dists/.*", "", $3); print $2, $3 }' "$tmp/latency" \
    | sort -n > "$tmp/alive"
alive=$(wc -l < "$tmp/alive")
[[ $alive -gt 0 ]] || die "no mirror answered for $suite (network problem?)"
echo "$alive of $total responded."

# --- 4. throughput (sequential, so tests don't compete) -------------------

echo
echo "Measuring download speed of the $SPEED_CANDIDATES lowest-latency mirrors (up to ${SPEED_SECONDS}s each)..."
: > "$tmp/results"
head -n "$SPEED_CANDIDATES" "$tmp/alive" | while read -r ttfb base; do
    printf '  %-60s ' "$base"
    # Packages.xz is several MB; a timeout still reports the average speed so far.
    read -r code bps < <(curl -s -o /dev/null --connect-timeout 3 --max-time "$SPEED_SECONDS" \
        -w '%{http_code} %{speed_download}\n' \
        "${base}dists/$suite/main/binary-$arch/Packages.xz" || true)
    if [[ ${code:-000} == 200 && ${bps%.*} -gt 0 ]]; then
        mbps=$(awk -v b="$bps" 'BEGIN { printf "%.2f", b / 1048576 }')
        ms=$(awk -v t="$ttfb" 'BEGIN { printf "%d", t * 1000 }')
        echo "$mbps MB/s"
        echo "$bps $ms $base" >> "$tmp/results"
    else
        echo "failed (HTTP ${code:-none})"
    fi
done

[[ -s $tmp/results ]] || die "every throughput test failed"
sort -rn "$tmp/results" | head -n "$TOP" > "$tmp/top"

# --- 5. choose ------------------------------------------------------------

host_of() { sed -E 's#^https?://([^/]+).*#\1#' <<< "$1"; }
country_of() { awk -F'\t' -v h="$1" '$1 == h { print ($3 == "" ? "CDN" : $3); exit }' "$tmp/mirrors"; }

echo
printf '  %-3s %-55s %9s %9s %s\n' "#" "Mirror" "MB/s" "Latency" "CC"
mapfile -t choices < <(awk '{ print $3 }' "$tmp/top")
i=1
while read -r bps ms base; do
    h=$(host_of "$base")
    mark=""; grep -qxF "$h" <<< "$current_hosts" && mark="  (current)"
    printf '  %-3s %-55s %9.2f %7sms %s%s\n' "$i" "$base" \
        "$(awk -v b="$bps" 'BEGIN { print b / 1048576 }')" "$ms" "$(country_of "$h")" "$mark"
    i=$((i + 1))
done < "$tmp/top"
echo "  d   http://deb.debian.org/debian/  (Debian CDN, picks a nearby healthy server for you)"
echo

while :; do
    read -rp "Select mirror [1-${#choices[@]}, d, q to quit]: " pick
    case $pick in
        q|Q) echo "No changes made."; exit 0 ;;
        d|D) new="http://deb.debian.org/debian/"; break ;;
        *) if [[ $pick =~ ^[0-9]+$ ]] && (( pick >= 1 && pick <= ${#choices[@]} )); then
               new=${choices[pick - 1]}; break
           fi ;;
    esac
done

# --- 6. rewrite sources ---------------------------------------------------

# Replace every http(s) URI on a URIs: line except security ones.
rewrite() {
    awk -v new="$new" '
        /^URIs:/ {
            line = "URIs:"
            for (i = 2; i <= NF; i++)
                line = line " " (($i ~ /^https?:\/\// && $i !~ /security/) ? new : $i)
            print line; next
        }
        { print }
    ' "$1"
}

changed=()
for f in "${files[@]}"; do
    rewrite "$f" > "$tmp/new.$(basename "$f")"
    if ! cmp -s "$f" "$tmp/new.$(basename "$f")"; then
        changed+=("$f")
        diff -u "$f" "$tmp/new.$(basename "$f")" || true
    fi
done

if [[ ${#changed[@]} -eq 0 ]]; then
    echo "Sources already point at $new; nothing to change."
    exit 0
fi
if [[ $dry_run -eq 1 ]]; then
    echo "Dry run: no files changed."
    exit 0
fi

echo
read -rp "Apply these changes? [y/N]: " yn
[[ $yn == [yY]* ]] || { echo "No changes made."; exit 0; }

stamp=$(date +%Y%m%d-%H%M%S)
backups=()
for f in "${changed[@]}"; do
    # .bak suffix: apt ignores it silently
    cp -p "$f" "$f.$stamp.bak"
    backups+=("$f.$stamp.bak")
    cat "$tmp/new.$(basename "$f")" > "$f"   # keeps owner and mode
done
echo "Updated ${changed[*]} (backups: ${backups[*]})"

echo
echo "Running apt-get update..."
if apt-get update; then
    echo
    echo "Done. apt now uses $new"
else
    echo
    read -rp "apt-get update failed. Restore the previous sources? [Y/n]: " yn
    if [[ $yn != [nN]* ]]; then
        for b in "${backups[@]}"; do cp -p "$b" "${b%.$stamp.bak}"; done
        echo "Restored. Backups left in place: ${backups[*]}"
    fi
    exit 1
fi
