#!/usr/bin/env bash

# Withdraws packages from the apt repository on R2.
#
#   withdraw-apt-repo.sh <package>...
#
# It drops every architecture of each named package from the index, signs
# the new index and uploads it, and only then deletes their .deb files. In
# that order a device never sees an index that lists a missing file, and the
# repository stays one that publish-apt-repo.sh can read. If a step fails
# before the index is uploaded, nothing in the bucket has changed.

set -euo pipefail

script=$(realpath "$0")
script_dir=$(dirname "$script")

. "$script_dir/common.sh"

[[ $# -gt 0 ]] || scribe_error_exit "Usage: $0 <package>..."

declare -A withdraw=()
for name in "$@"; do
    [[ "$name" =~ ^[a-z0-9][a-z0-9+.-]*$ ]] || scribe_error_exit "Not a package name: '$name'"
    withdraw[$name]=1
done

# shellcheck source=r2-apt-repo.sh
. "$script_dir/r2-apt-repo.sh"

# generate-apt-repo.sh indexes every .deb in these folders, so a package left
# there by a build would be published with the new index.
shopt -s nullglob
leftover=("$COTG_OUTPUT_DIR"/aarch64/*.deb "$COTG_OUTPUT_DIR"/arm/*.deb)
[[ ${#leftover[@]} -eq 0 ]] ||
    scribe_error_exit "$COTG_OUTPUT_DIR/aarch64 or $COTG_OUTPUT_DIR/arm holds .deb files, which would be published; move them away"
mkdir -p "$COTG_OUTPUT_DIR/aarch64" "$COTG_OUTPUT_DIR/arm"

r2_read_repo
[[ "$r2_published" == "true" ]] || scribe_error_exit "No repository at $remote"

# The packages that stay, as "<sha256>  <path>" lines like $listed.
kept="$COTG_OUTPUT_DIR/kept.sha256"
: > "$kept"
declare -A found=()
removed=()
while read -r sum path; do
    deb="$current/$path"
    name=$(dpkg-deb -f "$deb" Package)
    arch=$(dpkg-deb -f "$deb" Architecture)
    if [[ -n "${withdraw[$name]:-}" ]]; then
        scribe_info "Withdrawing $name ($arch) $(dpkg-deb -f "$deb" Version)"
        found[$name]=1
        removed+=("$path")
        continue
    fi
    printf '%s  %s\n' "$sum" "$path" >> "$kept"
done < "$listed"

missing=()
for name in "$@"; do
    [[ -n "${found[$name]:-}" ]] || missing+=("$name")
done
[[ ${#missing[@]} -eq 0 ]] ||
    scribe_error_exit "Not in the index at $remote, nothing changed: ${missing[*]}"
[[ -s "$kept" ]] || scribe_error_exit "Withdrawing $* would leave $remote empty, nothing changed"

# Where publish-apt-repo.sh puts the packages it keeps, for generate-apt-repo.sh.
while read -r _ path; do
    if [[ "$(dpkg-deb -f "$current/$path" Architecture)" == "arm" ]]; then
        cp -p "$current/$path" "$COTG_OUTPUT_DIR/arm/"
    else
        cp -p "$current/$path" "$COTG_OUTPUT_DIR/aarch64/"
    fi
done < "$kept"

"$script_dir/generate-apt-repo.sh"

# The new index must list exactly the packages that stay, with the same files.
dist="$COTG_REPO_DIR/dists/stable"
awk '/^Filename: /{f=$2} /^SHA256: /{s=$2} /^$/{if (f && s) print s "  " f; f = s = ""} END{if (f && s) print s "  " f}' \
    "$dist"/main/binary-*/Packages | LC_ALL=C sort > "$COTG_OUTPUT_DIR/indexed.sha256"
LC_ALL=C sort "$kept" | diff - "$COTG_OUTPUT_DIR/indexed.sha256" ||
    scribe_error_exit "The new index does not list exactly the packages that stay, nothing changed"

# No package that stays may depend on one that goes, even as one of
# alternatives, or on a name that only withdrawn packages provide: devices
# that install it would be left unable to. Reads the published index, where
# every entry not withdrawn is one that stays.
dependents=$(awk -v gone=" ${!withdraw[*]} " '
    function strip(d) { sub(/\(.*/, "", d); sub(/:.*/, "", d); gsub(/[ \t]/, "", d); return d }
    function value(   v) { v = $0; sub(/^[^:]*:[ \t]*/, "", v); return v }
    function is_gone(d) { return index(gone, " " d " ") > 0 }
    function has(store, a, d) { return ((a, d) in store) || (("all", d) in store) }
    # Whether d can no longer be installed for architecture a.
    function lost(a, d) {
        if (is_gone(d)) return 1
        if (a == "all") return lost("aarch64", d) || lost("arm", d)
        return has(gone_provides, a, d) && !has(kept_provides, a, d) && !has(kept_names, a, d)
    }
    function flush(   a, f, n, i, items, d) {
        if (name != "") {
            a = arch
            n = split(provides, items, ",")
            for (i = 1; i <= n; i++) {
                if ((d = strip(items[i])) == "") continue
                if (is_gone(name)) gone_provides[a, d] = 1; else kept_provides[a, d] = 1
            }
            if (!is_gone(name)) {
                kept_names[a, name] = 1
                for (f in deps) { count++; who[count] = name " (" a ") " f; dep_arch[count] = a; dep[count] = deps[f] }
            }
        }
        split("", deps); name = arch = provides = field = ""
    }
    /^[^ \t]/ {field = ""}
    /^Package:/ {name = value()}
    /^Architecture:/ {arch = value()}
    /^Provides:/ {field = "Provides"; provides = value()}
    /^(Pre-)?Depends:/ {field = $0; sub(/:.*/, "", field); deps[field] = value()}
    /^[ \t]/ && field == "Provides" {provides = provides " " $0}
    /^[ \t]/ && field ~ /Depends$/ {deps[field] = deps[field] " " $0}
    /^$/ {flush()}
    END {
        flush()
        for (i = 1; i <= count; i++) {
            n = split(dep[i], items, ",")
            for (j = 1; j <= n; j++) {
                m = split(items[j], alts, "|")
                for (k = 1; k <= m; k++) {
                    d = strip(alts[k])
                    if (d == "" || !lost(dep_arch[i], d)) continue
                    item = items[j]; gsub(/[ \t]+/, " ", item); gsub(/^ | $/, "", item)
                    print "  " who[i] ": " item (is_gone(d) ? "" : "  (" d " is provided only by withdrawn packages)")
                    break
                }
            }
        }
    }
' "$current"/dists/stable/main/binary-*/Packages)
if [[ -n "$dependents" ]]; then
    scribe_error "Packages that stay depend on ones being withdrawn, nothing changed:"
    printf '%s\n' "$dependents"
    exit 1
fi

# The files to delete once the new index is up: the withdrawn .deb files, and
# the index of an architecture left with no packages, often "all". That
# architecture is no longer in Release, but its old index would still list the
# withdrawn packages.
to_delete=("${removed[@]}")
for arch in aarch64 arm all; do
    grep -q " main/binary-$arch/Packages$" "$current/dists/stable/Release" || continue
    grep -q " main/binary-$arch/Packages$" "$dist/Release" && continue
    scribe_info "No packages left for $arch, so its index will be deleted too"
    for path in "binary-$arch/Packages" "binary-$arch/Packages.xz" "Contents-$arch" "Contents-$arch.xz"; do
        to_delete+=("dists/stable/main/$path")
    done
done

# Listed before the upload: if the run stops between the upload and the
# deletes, these files stay in the bucket, and running Withdraw again can't
# find them in the new index. They must then be deleted by hand.
scribe_info "After uploading the index, these files will be deleted from $remote:"
printf '  %s\n' "${to_delete[@]}"

r2_sign_index

scribe_info "Uploading the index to $remote"
r2_upload_index

# Only now that no index lists them. Every delete is tried; a file that fails
# to delete is listed nowhere, so it is harmless, but someone must delete it.
not_deleted=()
delete() {
    aws --endpoint-url "$R2_ENDPOINT" s3 rm "$remote/$1" || not_deleted+=("$remote/$1")
}

scribe_info "Deleting the withdrawn files from $remote"
for path in "${to_delete[@]}"; do
    delete "$path"
done

if [[ ${#not_deleted[@]} -gt 0 ]]; then
    scribe_error "The new index is published, but ${#not_deleted[@]} files that no index lists failed to delete. Delete them by hand:"
    printf '%s\n' "${not_deleted[@]}"
    exit 1
fi

scribe_ok "Withdrew ${#removed[@]} files of ${#withdraw[@]} packages from $remote, $(wc -l < "$kept") packages remain"
