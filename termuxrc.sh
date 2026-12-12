# Builder configuration for termux-packages. Its properties.sh sources
# ~/.termuxrc, and the "Build packages" workflow mounts this file there.
#
# It wraps termux_download so a source on a GNU or Savannah server that fails
# to download is fetched from other mirrors of the same file. termux_download
# still checks every file against the recipe's SHA-256.

if declare -F termux_download >/dev/null && ! declare -F cotg_upstream_termux_download >/dev/null; then
	eval "$(declare -f termux_download | sed '1s/^termux_download /cotg_upstream_termux_download /')"

	# A host that failed once is tried last for the rest of the build, so a dead
	# host costs its retries once instead of once per package. Each package is
	# built by a new build-package.sh process, so this has to be a file.
	COTG_FAILED_HOSTS=/tmp/cotg-failed-download-hosts

	# Prints other URLs of the same file, one per line.
	cotg_mirror_urls() {
		local path
		case "$1" in
		http*://mirrors.kernel.org/gnu/* | http*://ftp.gnu.org/gnu/* | http*://ftpmirror.gnu.org/gnu/*)
			path="${1#*/gnu/}"
			printf '%s\n' "https://mirrors.kernel.org/gnu/$path" \
				"https://ftpmirror.gnu.org/gnu/$path" \
				"https://ftp.gnu.org/gnu/$path"
			;;
		http*://download.savannah.gnu.org/releases/* | http*://download.savannah.nongnu.org/releases/*)
			path="${1#*/releases/}"
			printf '%s\n' "https://download-mirror.savannah.gnu.org/releases/$path" \
				"https://mirror.csclub.uwaterloo.ca/nongnu/$path"
			;;
		esac
	}

	cotg_url_host() {
		local host="${1#*://}"
		echo "${host%%/*}"
	}

	termux_download() {
		local url="$1" mirror host
		local -a mirrors=() ordered=() failed=()
		while IFS= read -r mirror; do
			[[ -n "$mirror" ]] && mirrors+=("$mirror")
		done < <(cotg_mirror_urls "$url")
		if [[ ${#mirrors[@]} -eq 0 ]]; then
			cotg_upstream_termux_download "$@"
			return
		fi

		# The recipe's own URL first, then each mirror on another host.
		for mirror in "$url" "${mirrors[@]}"; do
			host=$(cotg_url_host "$mirror")
			if [[ "$mirror" != "$url" && "$host" == "$(cotg_url_host "$url")" ]]; then
				continue
			fi
			if grep -qxF "$host" "$COTG_FAILED_HOSTS" 2>/dev/null; then
				failed+=("$mirror")
			else
				ordered+=("$mirror")
			fi
		done
		ordered+=("${failed[@]}")

		local round
		for round in 1 2; do
			if [[ $round -eq 2 ]]; then
				echo "Every mirror of $url failed, trying them all again in 300 seconds" >&2
				sleep 300
			fi
			for mirror in "${ordered[@]}"; do
				cotg_upstream_termux_download "$mirror" "${@:2}" && return 0
				host=$(cotg_url_host "$mirror")
				grep -qxF "$host" "$COTG_FAILED_HOSTS" 2>/dev/null || echo "$host" >>"$COTG_FAILED_HOSTS"
				echo "Download from $host failed, trying the next mirror" >&2
			done
		done
		return 1
	}
fi
