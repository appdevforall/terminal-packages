#!/usr/bin/env bash

set -euo pipefail

script=$(realpath "$0")
script_dir=$(dirname "$script")

. "$script_dir/common.sh"

for v in R2_ENDPOINT R2_BUCKET AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY TERMUX_PACKAGE_PRIVATE_GPG_KEY; do
    [[ -n "${!v:-}" ]] || scribe_error_exit "$v is not set"
done

prefix="${COTG_REPO#*://*/}"
remote="s3://$R2_BUCKET/$prefix"
# The repository to add to. A rehearsal on stage starts from prod, so stage ends
# up as exactly what prod would become.
base_bucket="${R2_BASE_BUCKET:-$R2_BUCKET}"
base="s3://$base_bucket/$prefix"
current="$COTG_OUTPUT_DIR/current"
listed="$COTG_OUTPUT_DIR/current.sha256"

s3() {
    aws --endpoint-url "$R2_ENDPOINT" s3 "$@" --no-progress
}

# "<sha256>  <path>" for every package in the given Packages files
package_hashes() {
    awk '/^Filename: /{f=$2} /^SHA256: /{s=$2} f && s {print s "  " f; f = s = ""}' "$@"
}

rm -rf "$current"
mkdir -p "$current/dists/stable" "$COTG_OUTPUT_DIR/aarch64" "$COTG_OUTPUT_DIR/arm"

: > "$listed"

# A new repository is started only when nothing at all is stored under its
# prefix. A failed listing stops here, so an outage is never mistaken for an
# empty repository, which would publish an index without the existing packages.
stored=$(aws --endpoint-url "$R2_ENDPOINT" s3api list-objects-v2 --bucket "$base_bucket" \
    --prefix "$prefix/" --max-keys 1 --no-paginate --query KeyCount --output text) ||
    scribe_error_exit "Unable to list $base"

if [[ "$stored" == "0" ]]; then
    scribe_info "Nothing at $base yet, starting a new repository"
else
    scribe_info "Reading the published repository from $base"
    s3 cp "$base/dists/stable/Release" "$current/dists/stable/Release" >/dev/null ||
        scribe_error_exit "No repository at $base"

    for arch in aarch64 arm all; do
        packages="dists/stable/main/binary-$arch/Packages"
        # A repository first published for one architecture has no index for the others.
        grep -q " main/binary-$arch/Packages$" "$current/dists/stable/Release" || continue
        s3 cp "$base/$packages" "$current/$packages" >/dev/null
        package_hashes "$current/$packages" >> "$listed"
    done

    s3 sync "$base/dists/stable/main/" "$current/dists/stable/main/" --exclude '*' --include '*.deb' --only-show-errors
    (cd "$current" && sha256sum --quiet -c "$listed")
    scribe_ok "$(wc -l < "$listed") published packages verified"
fi

declare -A built_version built_files
shopt -s nullglob
for deb in "$COTG_OUTPUT_DIR"/aarch64/*.deb "$COTG_OUTPUT_DIR"/arm/*.deb; do
    key="$(dpkg-deb -f "$deb" Package)|$(dpkg-deb -f "$deb" Architecture)"
    built_version[$key]=$(dpkg-deb -f "$deb" Version)
    built_files[$key]+="$deb"$'\n'
done

while read -r _ path; do
    deb="$current/$path"
    name=$(dpkg-deb -f "$deb" Package)
    arch=$(dpkg-deb -f "$deb" Architecture)
    version=$(dpkg-deb -f "$deb" Version)
    key="$name|$arch"
    if [[ -n "${built_version[$key]:-}" ]]; then
        built="${built_version[$key]}"
        if dpkg --compare-versions "$built" gt "$version"; then
            scribe_info "Updating $name ($arch) $version -> $built"
            continue
        fi
        if dpkg --compare-versions "$built" lt "$version"; then
            echo "::warning title=$name::kept published $version ($arch), built $built is older"
        fi
        while IFS= read -r f; do
            [[ -n "$f" ]] && rm -f "$f"
        done <<< "${built_files[$key]}"
        unset "built_version[$key]"
    fi
    if [[ "$arch" == "arm" ]]; then
        cp -p "$deb" "$COTG_OUTPUT_DIR/arm/"
    else
        cp -p "$deb" "$COTG_OUTPUT_DIR/aarch64/"
    fi
done < "$listed"

for key in "${!built_version[@]}"; do
    scribe_info "Adding ${key%|*} (${key#*|}) ${built_version[$key]}"
done

"$script_dir/generate-apt-repo.sh"

new="$COTG_OUTPUT_DIR/new.sha256"
package_hashes "$COTG_REPO_DIR"/dists/stable/main/binary-*/Packages | LC_ALL=C sort -u > "$new"

# Prod must become exactly what was rehearsed: the same files with the same
# SHA-256, no more and no fewer.
if [[ -n "${R2_REHEARSAL_BUCKET:-}" ]]; then
    rehearsal="$COTG_OUTPUT_DIR/rehearsal"
    rm -rf "$rehearsal"
    s3 cp "s3://$R2_REHEARSAL_BUCKET/$prefix/dists/stable/main/" "$rehearsal/" --recursive --exclude '*' --include 'binary-*/Packages' --only-show-errors
    package_hashes "$rehearsal"/binary-*/Packages | LC_ALL=C sort -u |
        diff --label "rehearsed in $R2_REHEARSAL_BUCKET" --label "about to be published to $R2_BUCKET" -U0 - "$new" ||
        scribe_error_exit "$R2_BUCKET would not match what was rehearsed. Nothing was published. Rehearse again."
    scribe_ok "All $(wc -l < "$new") packages match the rehearsal"
fi

GNUPGHOME=$(mktemp -d)
export GNUPGHOME
trap 'gpgconf --kill gpg-agent; rm -rf "$GNUPGHOME"' EXIT

gpg_args=(--batch --yes --pinentry-mode loopback)
if [[ -n "${TERMUX_PACKAGE_GPG_PASSPHRASE:-}" ]]; then
    printf '%s' "$TERMUX_PACKAGE_GPG_PASSPHRASE" > "$GNUPGHOME/passphrase"
    gpg_args+=(--passphrase-file "$GNUPGHOME/passphrase")
fi
gpg "${gpg_args[@]}" --import <<< "$TERMUX_PACKAGE_PRIVATE_GPG_KEY"

fingerprint=$(gpg --batch --with-colons --show-keys "$COTG_GPG_KEY" | awk -F: '$1 == "fpr" {print $10; exit}')
dist="$COTG_REPO_DIR/dists/stable"
gpg "${gpg_args[@]}" --local-user "$fingerprint" --digest-algo SHA256 --clearsign -o "$dist/InRelease" "$dist/Release"
gpg "${gpg_args[@]}" --local-user "$fingerprint" --digest-algo SHA256 --armor --detach-sign -o "$dist/Release.gpg" "$dist/Release"
gpgv --keyring "$COTG_GPG_KEY" "$dist/InRelease"
gpgv --keyring "$COTG_GPG_KEY" "$dist/Release.gpg" "$dist/Release"

scribe_info "Uploading to $remote"
s3 sync "$COTG_REPO_DIR/" "$remote/" --size-only --exclude '*' --include '*.deb'
# --size-only would keep a different file of the same name and size, left by an
# earlier rehearsal, so the packages this run adds are always uploaded.
LC_ALL=C comm -13 <(LC_ALL=C sort -u "$listed") "$new" | while read -r _ path; do
    s3 cp "$COTG_REPO_DIR/$path" "$remote/$path"
done
s3 cp "$dist/main/" "$remote/dists/stable/main/" --recursive --exclude '*.deb' --cache-control no-cache
for f in Release Release.gpg InRelease; do
    s3 cp "$dist/$f" "$remote/dists/stable/$f" --cache-control no-cache
done
s3 cp "$remote/dists/stable/InRelease" - | cmp - "$dist/InRelease"

readback="$COTG_OUTPUT_DIR/readback"
rm -rf "$readback"
mkdir -p "$readback"
s3 sync "$remote/dists/stable/main/" "$readback/dists/stable/main/" --exclude '*' --include '*.deb' --only-show-errors
(cd "$readback" && sha256sum --quiet -c "$new")
scribe_ok "Read back all $(wc -l < "$new") packages from $remote, and each matches its SHA-256"

scribe_ok "Published $(cat "$dist"/main/binary-*/Packages | grep -c '^Package: ') packages to $remote"
