#!/usr/bin/env bash

set -Eeuo pipefail
umask 022

codex_cli_version="0.150.1"
codex_target="x86_64-unknown-linux-musl"
codex_package_name="codex-package-${codex_target}.tar.gz"
codex_package_url="https://releases.openai.com/codex/releases/${codex_cli_version}/${codex_package_name}"
codex_package_sha256="00aba704f029f6dc0d948be407a756e0c97cc840132fd691353b2c6b0a505b17"
standalone_root=/opt/codex-home/packages/standalone
release_name="${codex_cli_version}-${codex_target}"
release_directory="${standalone_root}/releases/${release_name}"
launcher=/usr/local/bin/codex
archive_digest_file=.remote-vnc-package-sha256
package_executables=(bin/codex bin/codex-code-mode-host codex-path/rg codex-resources/bwrap)

codex_version_matches() {
    local executable="$1" actual_version

    actual_version="$(timeout 20 "${executable}" --version | awk '{ print $NF; exit }')" ||
        return 1
    [[ "${actual_version}" == "${codex_cli_version}" ]]
}

codex_release_is_valid() {
    local directory="$1" relative_path

    [[ -d "${directory}" && ! -L "${directory}" &&
       -s "${directory}/codex-package.json" &&
       -r "${directory}/${archive_digest_file}" ]] || return 1
    [[ "$(< "${directory}/${archive_digest_file}")" == "${codex_package_sha256}" &&
       "$(readlink "${directory}/codex")" == bin/codex ]] || return 1
    for relative_path in "${package_executables[@]}"; do
        [[ -f "${directory}/${relative_path}" && -x "${directory}/${relative_path}" ]] ||
            return 1
    done
    codex_version_matches "${directory}/bin/codex"
}

if ! codex_release_is_valid "${release_directory}"; then
    printf '[bh-env] Installing standalone Codex CLI %s.\n' "${codex_cli_version}" >&2
    mkdir -p "${standalone_root}/releases"
    staging="$(mktemp -d "${standalone_root}/releases/.incoming.XXXXXXXX")"
    cleanup_staging() {
        if [[ -e "${staging}/previous" || -L "${staging}/previous" ]] &&
           [[ ! -e "${release_directory}" && ! -L "${release_directory}" ]]; then
            mv -T -- "${staging}/previous" "${release_directory}" || return 1
        fi
        rm -rf -- "${staging}"
    }
    trap cleanup_staging EXIT
    trap 'exit 1' HUP INT TERM

    archive="${staging}/${codex_package_name}"
    curl --fail --location --retry 3 --retry-all-errors --connect-timeout 30 \
        --output "${archive}" "${codex_package_url}"
    actual_sha256="$(sha256sum < "${archive}" | awk '{ print $1; exit }')"
    [[ "${actual_sha256}" == "${codex_package_sha256}" ]] || {
        printf 'Codex package checksum mismatch: expected %s, found %s.\n' \
            "${codex_package_sha256}" "${actual_sha256}" >&2
        exit 3
    }

    mkdir "${staging}/release"
    tar -xzf "${archive}" -C "${staging}/release"
    for executable in "${package_executables[@]}"; do
        chmod 0755 "${staging}/release/${executable}"
    done
    ln -s bin/codex "${staging}/release/codex"
    printf '%s\n' "${actual_sha256}" > "${staging}/release/${archive_digest_file}"
    codex_release_is_valid "${staging}/release" || {
        printf 'Standalone Codex package failed validation.\n' >&2
        exit 3
    }

    if [[ -e "${release_directory}" || -L "${release_directory}" ]]; then
        mv -T -- "${release_directory}" "${staging}/previous"
    fi
    mv -T -- "${staging}/release" "${release_directory}"
else
    printf '[bh-env] Reusing standalone Codex CLI %s.\n' "${codex_cli_version}" >&2
fi

if [[ "$(readlink "${standalone_root}/current" || true)" != "releases/${release_name}" ]]; then
    ln -sfnT "releases/${release_name}" "${standalone_root}/current"
fi
mkdir -p "${launcher%/*}"
if [[ "$(readlink "${launcher}" || true)" != "${standalone_root}/current/bin/codex" ]]; then
    ln -sfnT "${standalone_root}/current/bin/codex" "${launcher}"
fi
codex_version_matches "${launcher}" || {
    printf 'Standalone Codex CLI version validation failed.\n' >&2
    exit 3
}

# These keys are consumed by the writable environment's existing manifest.
printf 'CODEX_CLI_VERSION=%s\nCODEX_PACKAGE_SHA256=%s\n' \
    "${codex_cli_version}" "${codex_package_sha256}"
