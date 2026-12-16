#!/usr/bin/env bash

# shellcheck disable=SC2034 # r2_published is read by the scripts that source this.

# Reads, signs and uploads the apt repository on Cloudflare R2, for
# publish-apt-repo.sh and withdraw-apt-repo.sh, so both change the published
# repository the same way. Source it after common.sh.

for v in R2_ENDPOINT R2_BUCKET AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY TERMUX_PACKAGE_PRIVATE_GPG_KEY; do
    [[ -n "${!v:-}" ]] || scribe_error_exit "$v is not set"
done

prefix="${COTG_REPO#*://*/}"
remote="s3://$R2_BUCKET/$prefix"
# The published repository, as read by r2_read_repo.
current="$COTG_OUTPUT_DIR/current"
# One "<sha256>  <path>" line for each package the published index lists,
# with the path relative to $current.
listed="$COTG_OUTPUT_DIR/current.sha256"
# Set by r2_read_repo: whether anything was stored under $remote.
r2_published=false

s3() {
    aws --endpoint-url "$R2_ENDPOINT" s3 "$@" --no-progress
}

# Downloads the published repository into $current and checks every package
# against its index, then lists the packages in $listed. Stops the script if
# any of that fails, so it never returns with a partial copy.
r2_read_repo() {
    local stored arch packages expected release_sha reasons log dist="$current/dists/stable"
    local -a torn=() gpgv_logs=()

    rm -rf "$current"
    mkdir -p "$current/dists/stable"
    : > "$listed"

    # A new repository is started only when nothing at all is stored under its
    # prefix. A failed listing stops here, so an outage is never mistaken for an
    # empty repository, which would publish an index without the existing packages.
    stored=$(aws --endpoint-url "$R2_ENDPOINT" s3api list-objects-v2 --bucket "$R2_BUCKET" \
        --prefix "$prefix/" --max-keys 1 --no-paginate --query KeyCount --output text) ||
        scribe_error_exit "Unable to list $remote"

    if [[ "$stored" == "0" ]]; then
        scribe_info "Nothing at $remote yet"
        r2_published=false
        return 0
    fi

    scribe_info "Reading the published repository from $remote"
    s3 cp "$remote/dists/stable/Release" "$dist/Release" >/dev/null ||
        scribe_error_exit "No repository at $remote"
    release_sha=$(sha256sum < "$dist/Release" | cut -d' ' -f1)

    # The index is uploaded in the order Packages, Release, Release.gpg,
    # InRelease, so a run that stopped partway leaves files that disagree.
    # apt reads InRelease first, so it must be signed by our key and hold
    # exactly this Release.
    if ! s3 cp "$remote/dists/stable/InRelease" "$dist/InRelease" >/dev/null; then
        torn+=("InRelease is missing")
    elif ! gpgv --keyring "$COTG_GPG_KEY" --output "$dist/InRelease.text" "$dist/InRelease" 2>"$current/gpgv-InRelease.log"; then
        torn+=("InRelease is not signed by the key in $(basename "$COTG_GPG_KEY")")
        gpgv_logs+=("$current/gpgv-InRelease.log")
    elif ! cmp -s "$dist/InRelease.text" "$dist/Release"; then
        torn+=("InRelease does not hold the published Release")
    fi
    if ! s3 cp "$remote/dists/stable/Release.gpg" "$dist/Release.gpg" >/dev/null; then
        torn+=("Release.gpg is missing")
    elif ! gpgv --keyring "$COTG_GPG_KEY" "$dist/Release.gpg" "$dist/Release" 2>"$current/gpgv-Release.gpg.log"; then
        torn+=("Release.gpg is not a signature of Release by the key in $(basename "$COTG_GPG_KEY")")
        gpgv_logs+=("$current/gpgv-Release.gpg.log")
    fi

    for arch in aarch64 arm all; do
        packages="dists/stable/main/binary-$arch/Packages"
        # A repository first published for one architecture has no index for the others.
        grep -q " main/binary-$arch/Packages$" "$current/dists/stable/Release" || continue
        s3 cp "$remote/$packages" "$current/$packages" >/dev/null
        expected=$(awk -v p="main/binary-$arch/Packages" \
            '/^[^ ]/{s = ($1 == "SHA256:")} s && $3 == p {print $1}' "$dist/Release")
        [[ "$(sha256sum < "$current/$packages" | cut -d' ' -f1)" == "$expected" ]] ||
            torn+=("main/binary-$arch/Packages does not match Release")
        awk '/^Filename: /{f=$2} /^SHA256: /{s=$2} /^$/{if (f && s) print s "  " f; f = s = ""} END{if (f && s) print s "  " f}' \
            "$current/$packages" >> "$listed"
    done

    if [[ ${#torn[@]} -gt 0 ]]; then
        # Accepted only for this exact Release, so a value left set by mistake
        # never accepts a later tear.
        if [[ "${COTG_ACCEPT_TORN_INDEX:-}" == "$release_sha" ]]; then
            reasons=$(printf '%s; ' "${torn[@]}")
            echo "::warning::The index at $remote is torn (${reasons%; }), and COTG_ACCEPT_TORN_INDEX names this Release, so it is read anyway and the new index replaces it"
        else
            scribe_error "The index at $remote is torn. Nothing changed."
            printf '  %s\n' "${torn[@]}"
            for log in "${gpgv_logs[@]}"; do
                echo "  gpgv said about $(basename "$log" .log | sed 's/^gpgv-//'):"
                sed 's/^/    /' "$log"
            done
            scribe_error_exit "Recover as README.md's \"Torn index\" section says. The SHA256 of this Release is $release_sha"
        fi
    fi

    s3 sync "$remote/dists/stable/main/" "$current/dists/stable/main/" --exclude '*' --include '*.deb' --only-show-errors
    (cd "$current" && sha256sum --quiet -c "$listed")
    scribe_ok "$(wc -l < "$listed") published packages verified"
    r2_published=true
}

# Signs the index that generate-apt-repo.sh wrote to $COTG_REPO_DIR, writing
# InRelease and Release.gpg, with the key that matches $COTG_GPG_KEY.
r2_sign_index() {
    local fingerprint dist="$COTG_REPO_DIR/dists/stable"
    local -a gpg_args=(--batch --yes --pinentry-mode loopback)

    GNUPGHOME=$(mktemp -d)
    export GNUPGHOME
    trap 'gpgconf --kill gpg-agent; rm -rf "$GNUPGHOME"' EXIT

    if [[ -n "${TERMUX_PACKAGE_GPG_PASSPHRASE:-}" ]]; then
        printf '%s' "$TERMUX_PACKAGE_GPG_PASSPHRASE" > "$GNUPGHOME/passphrase"
        gpg_args+=(--passphrase-file "$GNUPGHOME/passphrase")
    fi
    gpg "${gpg_args[@]}" --import <<< "$TERMUX_PACKAGE_PRIVATE_GPG_KEY"

    fingerprint=$(gpg --batch --with-colons --show-keys "$COTG_GPG_KEY" | awk -F: '$1 == "fpr" {print $10; exit}')
    gpg "${gpg_args[@]}" --local-user "$fingerprint" --digest-algo SHA256 --clearsign -o "$dist/InRelease" "$dist/Release"
    gpg "${gpg_args[@]}" --local-user "$fingerprint" --digest-algo SHA256 --armor --detach-sign -o "$dist/Release.gpg" "$dist/Release"
    gpgv --keyring "$COTG_GPG_KEY" "$dist/InRelease"
    gpgv --keyring "$COTG_GPG_KEY" "$dist/Release.gpg" "$dist/Release"
}

# Uploads the signed index from $COTG_REPO_DIR, the Packages and Contents files
# first and the Release files that name their hashes last, then checks that
# the uploaded InRelease is the one signed here. Upload new .deb files before
# calling this.
r2_upload_index() {
    local f dist="$COTG_REPO_DIR/dists/stable"

    s3 cp "$dist/main/" "$remote/dists/stable/main/" --recursive --exclude '*.deb' --cache-control no-cache
    for f in Release Release.gpg InRelease; do
        s3 cp "$dist/$f" "$remote/dists/stable/$f" --cache-control no-cache
    done
    s3 cp "$remote/dists/stable/InRelease" - | cmp - "$dist/InRelease"
}
