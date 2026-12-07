#!/usr/bin/env bash

# The image and the live desktop use the same upstream Linux release format.
set -Eeuo pipefail

image_store=/opt/remote-vnc/craft
case "${1:-}" in
    image)
        umask 022
        store="${image_store}"
        bin_directory=/usr/local/bin
        share_directory=/usr/local/share
        log_file=""
        ;;
    user)
        umask 077
        share_directory="${XDG_DATA_HOME:-${HOME}/.local/share}"
        store="${share_directory}/remote-vnc/craft"
        bin_directory="${HOME}/.local/bin"
        log_file="${XDG_STATE_HOME:-${HOME}/.local/state}/remote-vnc/craft-update.log"
        mkdir -p "$(dirname "${log_file}")"
        ;;
    *) printf 'Usage: %s image|user\n' "$0" >&2; exit 2 ;;
esac
[[ "$(uname -sm)" == 'Linux x86_64' ]] || {
    printf 'Craft packages require Linux x86_64.\n' >&2
    exit 2
}

log() {
    local line
    line="[$(date -u +%FT%TZ)] [craft] $*"
    printf '%s\n' "${line}" >&2
    if [[ -n "${log_file}" ]]; then printf '%s\n' "${line}" >> "${log_file}"; fi
}

package_version() {
    local package="$1" version
    [[ -x "${package}/bin/${app}" &&
       -f "${package}/share/applications/${desktop_id}.desktop" ]] || return 1
    version="$(timeout 15 "${package}/bin/${app}-cli" --version)" || return 1
    version="${version##* }"
    [[ "${version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
    printf '%s\n' "${version}"
}

# Stable links serve XFCE, shells and MCP. A single rename of current then
# switches the GUI, CLI and desktop resources together.
public_link() {
    local source_path="$1" link_path="$2"
    if [[ -L "${link_path}" && "$(readlink "${link_path}")" == "${source_path}" ]]; then
        return 0
    fi
    if [[ -e "${link_path}" || -L "${link_path}" ]]; then
        log "${app}: conflicting installation at ${link_path}"
        return 1
    fi
    mkdir -p "$(dirname "${link_path}")"
    ln -s "${source_path}" "${link_path}"
}

activate_package() {
    local package="$1" current="${app_directory}/current" icon relative previous release
    previous="$(readlink -e "${current}" || true)"
    public_link "${current}/bin/${app}" "${bin_directory}/${app}"
    public_link "${current}/bin/${app}-cli" "${bin_directory}/${app}-cli"
    public_link "${current}/share/applications/${desktop_id}.desktop" \
        "${share_directory}/applications/${desktop_id}.desktop"
    for icon in "${package}"/share/icons/hicolor/*/apps/"${desktop_id}".{png,svg}; do
        [[ -f "${icon}" ]] || continue
        relative="${icon#"${package}/share/"}"
        public_link "${current}/share/${relative}" "${share_directory}/${relative}"
    done
    if [[ "${previous}" != "${package}" ]]; then
        ln -s "${package}" "${staging}/next"
        mv -Tf "${staging}/next" "${current}"
        # Keep the preceding release available to processes from this desktop.
        for release in "${app_directory}"/releases/*; do
            [[ "${release}" != "${package}" && "${release}" != "${previous}" &&
               -f "${release}/.remote-vnc-sha256" ]] || continue
            rm -rf -- "${release}"
        done
    fi
}

fetch_release() {
    local version="$1" digest="$2"
    local name="${app}-${version}-linux-x86_64" linked_libraries found_version
    local archive="${download_directory}/${name}.tar.gz"
    log "${app}: downloading ${version}"
    curl --fail --silent --show-error --location --connect-timeout 10 --max-time 300 \
        --output "${archive}" \
        "https://github.com/storytold/${app}/releases/download/v${version}/${name}.tar.gz" || return 1
    printf '%s  %s\n' "${digest}" "${archive}" | sha256sum --check --status || {
        log "${app}: SHA-256 mismatch for ${name}.tar.gz"
        return 1
    }
    tar --no-same-owner -xzf "${archive}" -C "${staging}" "${name}" || return 1
    found_version="$(package_version "${staging}/${name}")" || return 1
    [[ "${found_version}" == "${version}" ]] || {
        log "${app}: archive CLI reports ${found_version}, expected ${version}"
        return 1
    }
    linked_libraries="$(LC_ALL=C ldd "${staging}/${name}/bin/${app}")" || return 1
    if [[ "${linked_libraries}" == *'not found'* ]]; then
        log "${app}: GUI libraries missing: $(awk '/not found/{print $1}' <<< "${linked_libraries}" | paste -sd, -)"
        return 1
    fi
    printf '%s\n' "${digest}" > "${staging}/${name}/.remote-vnc-sha256" || return 1
    downloaded_package="${app_directory}/releases/${version}.${staging##*.}"
    mv -T "${staging}/${name}" "${downloaded_package}" || return 1
}

update_app() (
    app="$1"
    desktop_id="ai.storyteller.${app}"
    app_directory="${store}/${app}"
    mkdir -p "${app_directory}/releases"
    staging="$(mktemp -d "${app_directory}/.incoming.XXXXXXXX")"
    download_directory=""
    trap 'rm -rf -- "${staging}"; if [[ -n "${download_directory}" ]]; then rm -rf -- "${download_directory}"; fi' EXIT
    trap 'exit 1' HUP INT TERM

    installed="" selected="" downloaded_package=""
    candidates=("${app_directory}/current")
    if [[ "${store}" != "${image_store}" ]]; then candidates+=("${image_store}/${app}/current"); fi
    for candidate in "${candidates[@]}"; do
        resolved="$(readlink -e "${candidate}")" || continue
        [[ "${resolved}" != "${selected}" ]] || continue
        version="$(package_version "${resolved}")" || continue
        if [[ -z "${installed}" ]] || dpkg --compare-versions "${version}" gt "${installed}"; then
            selected="${resolved}"
            installed="${version}"
        fi
    done

    log "${app}: checking latest stable Linux release"
    metadata=""
    if metadata="$(curl --fail --silent --show-error --location --connect-timeout 8 --max-time 20 \
        "https://api.github.com/repos/storytold/${app}/releases/latest")" &&
       release="$(jq -er --arg app "${app}" '
            select(.draft == false and .prerelease == false)
            | (.tag_name | capture("^v(?<v>[0-9]+\\.[0-9]+\\.[0-9]+)$").v) as $v
            | .assets[] | select(.name == ($app + "-" + $v + "-linux-x86_64.tar.gz"))
            | [.digest | capture("^sha256:(?<hex>[0-9a-f]{64})$").hex] | [$v, .[0]] | @tsv
        ' <<< "${metadata}")" && [[ "${release}" != *$'\n'* ]]; then
        IFS=$'\t' read -r latest digest <<< "${release}"
        if [[ -n "${installed}" ]] && dpkg --compare-versions "${installed}" ge "${latest}"; then
            activate_package "${selected}"
            log "${app}: installed ${installed}, latest ${latest}; ready"
            return
        fi
        download_directory="$(mktemp -d "${TMPDIR:-/tmp}/remote-vnc-${app}.XXXXXXXX")"
        if fetch_release "${latest}" "${digest}"; then
            activate_package "${downloaded_package}"
            log "${app}: installed and verified ${latest}"
            return
        fi
    fi
    if [[ -n "${selected}" ]]; then
        activate_package "${selected}"
        log "WARNING: ${app} update unavailable; using verified ${installed}"
    else
        log "ERROR: ${app} installation failed and no usable copy is available"
        return 1
    fi
)

mkdir -p "${store}" "${bin_directory}" "${share_directory}/applications"
exec 9>"${store}/update.lock"
flock -w 30 9 || { log "Timed out waiting for ${store}/update.lock"; exit 1; }
pids=()
for app_name in wordcraft vectorcraft deckcraft; do
    update_app "${app_name}" &
    pids+=("$!")
done
status=0
for worker in "${pids[@]}"; do wait "${worker}" || status=1; done
exit "${status}"
