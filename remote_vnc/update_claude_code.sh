#!/usr/bin/env bash

set -Eeuo pipefail

mode="${1:-}"
release_url=https://downloads.claude.ai/claude-code-releases
seed=/opt/remote-vnc/claude/claude
version_pattern='[0-9]+\.[0-9]+\.[0-9]+'
deadline=$((SECONDS + 450))

case "${mode}" in
    image)
        umask 022
        launcher=/usr/local/bin/claude
        staging_directory="${seed%/*}"
        ;;
    user)
        umask 077
        physical_home="$(cd "${HOME:?HOME is required}" && pwd -P)"
        launcher="${physical_home}/.local/bin/claude"
        staging_directory="${launcher%/*}"
        ;;
    *) printf 'Usage: %s image|user\n' "$0" >&2; exit 2 ;;
esac

log() {
    printf '[claude-code] %s\n' "$*" >&2
}

[[ "$(uname -sm)" == 'Linux x86_64' ]] || {
    log 'The official linux-x64 build requires Linux x86_64.'
    exit 2
}

mkdir -p "${staging_directory}" "${launcher%/*}"
exec 9> "${staging_directory}/.remote-vnc-claude.lock"
flock -w 20 9 || { log 'Timed out waiting for the install lock.'; exit 3; }
staging="$(mktemp -d "${staging_directory}/.claude-incoming.XXXXXXXX")"
trap 'rm -rf -- "${staging}"' EXIT
trap 'exit 1' HUP INT TERM
probe_home="${staging}/probe-home"
mkdir "${probe_home}"

within_deadline() {
    local limit="$1" remaining=$((deadline - SECONDS))
    shift
    ((remaining > 0)) || return 1
    ((remaining >= limit)) || limit="${remaining}"
    timeout --kill-after=3s "${limit}" "$@" 9>&-
}

fetch() {
    local limit="$1" max_size="$2"
    shift 2
    within_deadline "${limit}" curl --fail --silent --show-error --location \
        --proto '=https' --proto-redir '=https' --connect-timeout 10 \
        --max-time "${limit}" --max-filesize "${max_size}" "$@"
}

native_version() {
    local binary="$1" header output
    [[ -f "${binary}" && -x "${binary}" ]] || return 1
    header="$(od -An -N20 -tx1 -- "${binary}" | tr -d '[:space:]')" || return 1
    # ELF64, little endian, with e_machine set to x86-64.
    [[ "${header:0:12}" == 7f454c460201 && "${header:36:4}" == 3e00 ]] || return 1
    output="$(
        cd "${probe_home}" || exit 1
        within_deadline 12 env -i PATH=/usr/local/bin:/usr/bin:/bin \
            HOME="${probe_home}" CLAUDE_CONFIG_DIR="${probe_home}/.claude" \
            DISABLE_AUTOUPDATER=1 "${binary}" --version </dev/null
    )" || return 1
    [[ "${output}" =~ ^(${version_pattern})' (Claude Code)'$ ]] || return 1
    printf '%s\n' "${BASH_REMATCH[1]}"
}

download_binary() {
    local version="$1" metadata checksum size actual_checksum found_version
    metadata="$(
        fetch 20 4194304 "${release_url}/${version}/manifest.json" |
            jq -er --arg version "${version}" '
                select(.version == $version) | .platforms["linux-x64"]
                | select(.binary == "claude" and (.size | type) == "number")
                | [.checksum, .size] | @tsv
            '
    )" || return 1
    IFS=$'\t' read -r checksum size <<< "${metadata}"
    [[ "${checksum}" =~ ^[0-9a-f]{64}$ && "${size}" =~ ^[1-9][0-9]*$ ]] || return 1
    log "Downloading Claude Code ${version} for linux-x64."
    fetch 370 "${size}" --output "${staging}/claude" \
        "${release_url}/${version}/linux-x64/claude" || return 1
    [[ "$(wc -c < "${staging}/claude")" -eq "${size}" ]] || return 1
    actual_checksum="$(within_deadline 30 sha256sum < "${staging}/claude")" || return 1
    [[ "${actual_checksum%% *}" == "${checksum}" ]] || return 1
    chmod 700 "${staging}/claude" || return 1
    found_version="$(native_version "${staging}/claude")" || return 1
    [[ "${found_version}" == "${version}" ]]
}

link_seed() {
    ln -s "${seed}" "${staging}/launcher"
    mv -Tf -- "${staging}/launcher" "${launcher}"
}

selected=""
selected_version=""
if [[ "${mode}" == user ]]; then
    installed_path="$(readlink -e -- "${launcher}" || true)"
    if [[ "${installed_path}" == "${physical_home}/"* ]] &&
       selected_version="$(native_version "${installed_path}" 2>/dev/null)"; then
        selected="${launcher}"
    fi
    if seed_version="$(native_version "${seed}" 2>/dev/null)" &&
       { [[ -z "${selected_version}" ]] ||
           dpkg --compare-versions "${seed_version}" gt "${selected_version}"; }; then
        selected="${seed}"
        selected_version="${seed_version}"
    fi
fi

if latest_version="$(fetch 20 256 "${release_url}/latest")" &&
   [[ "${latest_version}" =~ ^${version_pattern}$ ]]; then
    if [[ -n "${selected_version}" ]] &&
       dpkg --compare-versions "${latest_version}" le "${selected_version}"; then
        log "Claude Code ${selected_version} already meets or exceeds latest ${latest_version}."
    elif download_binary "${latest_version}"; then
        if [[ "${mode}" == image ]]; then
            chmod 555 "${staging}/claude"
            mv -Tf -- "${staging}/claude" "${seed}"
            link_seed
        else
            mv -Tf -- "${staging}/claude" "${launcher}"
        fi
        log "Installed Claude Code ${latest_version}."
        exit 0
    else
        log "Could not download or verify Claude Code ${latest_version}."
    fi
else
    log 'Could not determine the official latest version.'
fi

case "${selected}" in
    "${seed}")
        if [[ "${installed_path}" != "${seed}" ]]; then link_seed; fi
        log "Using Claude Code ${selected_version} from the image."
        ;;
    "${launcher}")
        log "Keeping Claude Code ${selected_version} from the user installation."
        ;;
    *)
        log 'No valid Claude Code binary is available.'
        exit 1
        ;;
esac
