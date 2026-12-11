#!/usr/bin/env bash

# Freezes the old-id apt repo (apt/termux-main) into the R2 "archive" bucket,
# served at https://archive.appdevforall.org/terminal-packages/apt/termux-main/.
#
# Reads the source over HTTPS only, and checks every file against the signed
# Release. Writes only under terminal-packages/apt/termux-main/ in the bucket.
# Never overwrites or deletes: it fails if an archived object differs from
# the source. Running it again resumes an interrupted copy, or verifies a
# finished one.
#
# Needs R2_ACCOUNT_ID, AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY for a key
# that can write to the archive bucket.

set -euo pipefail

script=$(realpath "$0")
script_dir=$(dirname "$script")

. "$script_dir/common.sh"

for v in R2_ACCOUNT_ID AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY; do
    [[ -n "${!v:-}" ]] || scribe_error_exit "$v is not set"
done

src="https://packages.appdevforall.org/apt/termux-main"
bucket="archive"
prefix="terminal-packages/apt/termux-main"
public="https://archive.appdevforall.org/$prefix"
work="$COTG_OUTPUT_DIR/archive-termux-main"
endpoint="https://${R2_ACCOUNT_ID}.r2.cloudflarestorage.com"

export AWS_DEFAULT_REGION=auto AWS_REQUEST_CHECKSUM_CALCULATION=when_required AWS_RESPONSE_CHECKSUM_VALIDATION=when_required
# Single-part uploads, so each object's ETag is its MD5. Kept out of ~/.aws.
AWS_CONFIG_FILE=$(mktemp)
export AWS_CONFIG_FILE
trap 'rm -f "$AWS_CONFIG_FILE"' EXIT
aws configure set default.s3.multipart_threshold 5GB

rm -rf "$work"
mkdir -p "$work"
cd "$work"

fetch() {
    mkdir -p "$(dirname "$1")"
    curl -fsS --retry 3 -o "$1" "$SRC/$1"
}
export -f fetch
export SRC="$src"

scribe_info "Downloading $src"
dist=dists/stable
for f in Release InRelease Release.gpg; do fetch "$dist/$f"; done
gpgv --keyring "$COTG_GPG_KEY" "$dist/Release.gpg" "$dist/Release"
gpgv --keyring "$COTG_GPG_KEY" --output - "$dist/InRelease" | cmp - "$dist/Release"

awk -v d="$dist/" '/^SHA256:/{on=1; next} /^[^ ]/{on=0} on{print $1 "  " d $3}' "$dist/Release" > "$work.indexes"
cut -c67- "$work.indexes" | xargs -P 8 -I{} bash -c 'fetch "$1"' _ {}
sha256sum --quiet -c "$work.indexes"

for arch in aarch64 arm all; do
    awk '/^Filename: /{f=$2} /^SHA256: /{s=$2} /^$/{if (f && s) print s "  " f; f = s = ""} END{if (f && s) print s "  " f}' \
        "$dist/main/binary-$arch/Packages"
done > "$work.debs"
cut -c67- "$work.debs" | xargs -P 8 -I{} bash -c 'fetch "$1"' _ {}
sha256sum --quiet -c "$work.debs"
scribe_ok "Signed index and $(wc -l < "$work.debs") packages verified"

# key <tab> size <tab> md5, relative to the repo root
local_objects() {
    find . -type f | sed 's|^\./||' | LC_ALL=C sort | while IFS= read -r f; do
        printf '%s\t%s\t%s\n' "$f" "$(wc -c < "$f" | tr -d ' ')" "$(openssl dgst -md5 -r "$f" | cut -d' ' -f1)"
    done
}
archived_objects() {
    aws s3api list-objects-v2 --bucket "$bucket" --prefix "$prefix/" --endpoint-url "$endpoint" --output json |
        jq -r --arg p "$prefix/" '.Contents[]? | "\(.Key | ltrimstr($p))\t\(.Size)\t\(.ETag | gsub("\""; ""))"' |
        LC_ALL=C sort
}

local_objects > "$work.local"
archived_objects > "$work.archived"
if [[ -s "$work.archived" ]]; then
    stray=$(LC_ALL=C comm -23 "$work.archived" "$work.local")
    [[ -z "$stray" ]] || scribe_error_exit "The archive differs from the source; refusing to touch it:"$'\n'"$stray"
fi

remote="s3://$bucket/$prefix"
s3() {
    aws --endpoint-url "$endpoint" s3 "$@" --no-progress --only-show-errors
}
scribe_info "Uploading to $remote"
# Packages first, then indexes, then the signed Release files, as publish-apt-repo.sh does.
s3 sync . "$remote/" --size-only --exclude '*' --include '*.deb'
s3 sync . "$remote/" --size-only --exclude '*.deb' --exclude "$dist/Release" --exclude "$dist/InRelease" --exclude "$dist/Release.gpg"
s3 sync . "$remote/" --size-only --exclude '*' --include "$dist/Release" --include "$dist/InRelease" --include "$dist/Release.gpg"

archived_objects > "$work.archived"
diff "$work.local" "$work.archived" || scribe_error_exit "The archive does not match the source"
for f in Release InRelease Release.gpg; do
    curl -fsS "$public/$dist/$f" | cmp - "$dist/$f"
done
scribe_ok "Archived $(wc -l < "$work.local") files at $public (key, size and MD5 match)"
