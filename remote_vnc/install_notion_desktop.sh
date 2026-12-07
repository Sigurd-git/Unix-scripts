#!/usr/bin/env bash

set -Eeuo pipefail

app_id=com.notion.app.desktop.notion
remote_url=https://app.linux-packages.notion.com
remote_name=notion-desktop
signing_fingerprint=7B67273DAE0520508D6B8B0E1BF8637650053829
app_ref="app/${app_id}/x86_64/stable"
native_path="files/lib/${app_id}/Notion"
desktop_path="files/share/applications/${app_id}.desktop"
icon_relative="icons/hicolor/256x256/apps/${app_id}.png"
image_store=/opt/remote-vnc/notion
deadline=$((SECONDS + 420))

case "${1:-}" in
    image)
        umask 022
        store="${image_store}"
        data_directory=/usr/local/share
        launcher=/usr/local/bin/notion
        deadline=$((SECONDS + 650))
        ;;
    user)
        umask 077
        data_directory="${XDG_DATA_HOME:-${HOME}/.local/share}"
        store="${data_directory}/remote-vnc/notion"
        launcher="${HOME}/.local/bin/notion"
        ;;
    *) printf 'Usage: %s image|user\n' "$0" >&2; exit 2 ;;
esac
mode="$1"

log() {
    printf '[notion-desktop] %s\n' "$*" >&2
}

[[ "$(uname -sm)" == 'Linux x86_64' ]] || {
    log 'This recipe uses the official Notion Desktop Linux x86_64 release.'
    exit 2
}
mkdir -p "${store}/releases" "${launcher%/*}" "${data_directory}/applications" \
    "${data_directory}/${icon_relative%/*}"
store="$(cd "${store}" && pwd -P)"
exec 9> "${store}/.install.lock"
flock -w 20 9 || { log 'Timed out waiting for the install lock.'; exit 3; }
staging="$(mktemp -d "${store}/.incoming.XXXXXXXX")"
trap 'rm -rf -- "${staging}"' EXIT
trap 'exit 1' HUP INT TERM

within_deadline() {
    local limit="$1" remaining=$((deadline - SECONDS))
    shift
    ((remaining > 0)) || return 1
    ((remaining >= limit)) || limit="${remaining}"
    timeout --kill-after=5s "${limit}" "$@" 9>&-
}

fetch() {
    within_deadline 20 curl --fail --silent --show-error --location \
        --proto '=https' --proto-redir '=https' --connect-timeout 10 "$@"
}

install_chrome() {
    local chrome_directory="${staging}/chrome"
    local chrome_key=EB4C1BFD4F042F6DDDCCEC917721F63BD38B4796
    local key_home="${chrome_directory}/gnupg" keyring="${chrome_directory}/google.gpg"
    local -a google_apt packages

    if [[ -x /usr/bin/google-chrome-stable ]] &&
       within_deadline 15 /usr/bin/google-chrome-stable --version; then
        return 0
    fi
    mkdir -p "${chrome_directory}/lists"
    mkdir -m 700 "${key_home}"
    fetch --max-filesize 65536 --output "${chrome_directory}/google.asc" \
        https://dl.google.com/linux/linux_signing_key.pub
    within_deadline 15 gpg --batch --no-options --no-autostart --homedir "${key_home}" \
        --import "${chrome_directory}/google.asc"
    within_deadline 15 gpg --batch --no-options --no-autostart --homedir "${key_home}" \
        --export "${chrome_key}" > "${keyring}"
    [[ -s "${keyring}" ]] || { log 'Google package-signing key is unavailable.'; return 1; }
    printf 'deb [arch=amd64 signed-by=%s] https://dl.google.com/linux/chrome/deb/ stable main\n' \
        "${keyring}" > "${chrome_directory}/google.list"
    google_apt=(
        -o APT::Sandbox::User=root -o Acquire::Retries=1 -o Acquire::https::Timeout=25
        -o "Dir::Etc::sourcelist=${chrome_directory}/google.list"
        -o Dir::Etc::sourceparts=-
        -o "Dir::State::lists=${chrome_directory}/lists"
    )
    log 'Installing Chrome stable from the signed Google APT repository.'
    within_deadline 60 apt-get "${google_apt[@]}" -o APT::Update::Error-Mode=any update
    (
        cd "${chrome_directory}"
        within_deadline 150 apt-get "${google_apt[@]}" download google-chrome-stable
    )
    packages=("${chrome_directory}"/google-chrome-stable_*.deb)
    [[ "${#packages[@]}" == 1 && -s "${packages[0]}" ]] || return 1
    if ! within_deadline 90 apt-get -o APT::Sandbox::User=root install -y "${packages[0]}"; then
        within_deadline 90 apt-get -o APT::Sandbox::User=root update
        within_deadline 90 apt-get -o APT::Sandbox::User=root install -y "${packages[0]}"
    fi
    within_deadline 15 /usr/bin/google-chrome-stable --version
}

snapshot_commit() {
    local directory="$1" fingerprint commit
    [[ -x "${directory}/${native_path}" && -s "${directory}/${desktop_path}" &&
       -s "${directory}/files/share/${icon_relative}" &&
       -r "${directory}/.remote-vnc-verified" ]] || return 1
    read -r fingerprint commit < "${directory}/.remote-vnc-verified" || return 1
    [[ "${fingerprint}" == "${signing_fingerprint}" && "${commit}" =~ ^[0-9a-f]{64}$ ]] ||
        return 1
    printf '%s\n' "${commit}"
}

download_snapshot() {
    local repo="${staging}/repo" key_directory="${staging}/gnupg"
    local fingerprint key_file="${staging}/notion.gpg" checked_out_commit dependencies

    for command_name in ostree gpg; do
        command -v "${command_name}" >/dev/null || {
            log "Installing a new signed snapshot requires ${command_name}."
            return 1
        }
    done
    mkdir -m 700 "${key_directory}" || return 1
    fetch --max-filesize 16384 "${remote_url}/notion.flatpakrepo" |
        awk '/^GPGKey=/ {sub(/^GPGKey=/, ""); print; exit}' |
        base64 -d > "${key_file}" || return 1
    fingerprint="$(
        within_deadline 15 gpg --batch --no-options --homedir "${key_directory}" --show-keys \
            --with-colons "${key_file}" |
            awk -F: '$1 == "pub" { primary=1 } primary && $1 == "fpr" { print $10; primary=0 }'
    )" || return 1
    [[ "${fingerprint}" == "${signing_fingerprint}" ]] || {
        log "The official Notion remote's GPG key differs from the pinned fingerprint."
        return 1
    }

    within_deadline 15 ostree --repo="${repo}" init --mode=bare-user-only || return 1
    within_deadline 20 ostree --repo="${repo}" remote add --gpg-import="${key_file}" \
        --set=gpg-verify=true --set=gpg-verify-summary=true \
        "${remote_name}" "${remote_url}/" || return 1
    log "Downloading the signed Notion Desktop stable snapshot."
    within_deadline 360 ostree --repo="${repo}" pull "${remote_name}" "${app_ref}" >&2 ||
        return 1
    checked_out_commit="$(within_deadline 15 ostree --repo="${repo}" \
        rev-parse "${remote_name}:${app_ref}")" ||
        return 1
    [[ "${checked_out_commit}" =~ ^[0-9a-f]{64}$ ]] || return 1
    within_deadline 45 ostree --repo="${repo}" checkout --user-mode \
        "${checked_out_commit}" "${staging}/checkout" || return 1
    grep -Fxq "name=${app_id}" "${staging}/checkout/metadata" || return 1
    dependencies="$(LC_ALL=C within_deadline 20 ldd "${staging}/checkout/${native_path}")" ||
        return 1
    if [[ "${dependencies}" == *'not found'* ]]; then
        log "Runtime libraries missing: $(awk '/not found/ {print $1}' <<< "${dependencies}" | paste -sd, -)"
        return 1
    fi
    printf '%s %s\n' "${signing_fingerprint}" "${checked_out_commit}" \
        > "${staging}/checkout/.remote-vnc-verified" || return 1
    snapshot_commit "${staging}/checkout" >/dev/null || return 1

    downloaded_snapshot="${store}/releases/${checked_out_commit}"
    if [[ -e "${downloaded_snapshot}" || -L "${downloaded_snapshot}" ]]; then
        downloaded_snapshot+=".${staging##*.}"
    fi
    mv -T -- "${staging}/checkout" "${downloaded_snapshot}" || return 1
}

activate_snapshot() {
    local snapshot="$1"

    printf '#!/bin/bash\nexec %q "$@"\n' "${snapshot}/${native_path}" > "${staging}/notion"
    chmod 755 "${staging}/notion"
    # Keep the signed app name, icon, categories and supported URL schemes.
    sed -e 's/^Exec=.*/Exec=notion %u/' -e '/^X-Flatpak=/d' \
        "${snapshot}/${desktop_path}" > "${staging}/notion.desktop"
    chmod 644 "${staging}/notion.desktop"
    ln -sfnT "${snapshot}/files/share/${icon_relative}" "${data_directory}/${icon_relative}"
    mv -Tf -- "${staging}/notion" "${launcher}"
    mv -Tf -- "${staging}/notion.desktop" "${data_directory}/applications/${app_id}.desktop"
    ln -sfnT "${snapshot}" "${store}/current"
}

selected="$(readlink -e "${store}/current" || true)"
selected_commit="$(snapshot_commit "${selected}" || true)"
if [[ -z "${selected_commit}" ]]; then
    selected=""
    if [[ "${mode}" == user ]]; then
        seed="$(readlink -e "${image_store}/current" || true)"
        if selected_commit="$(snapshot_commit "${seed}")"; then selected="${seed}"; fi
    fi
fi

# This HTTPS check only avoids redundant downloads. OSTree verifies the
# signed summary and commit before any new snapshot is activated.
latest="$(fetch --max-filesize 256 "${remote_url}/refs/heads/${app_ref}" || true)"
if [[ -z "${selected}" ||
      ( "${latest}" =~ ^[0-9a-f]{64}$ && "${latest}" != "${selected_commit}" ) ]]; then
    if download_snapshot; then
        selected="${downloaded_snapshot}"
        selected_commit="$(snapshot_commit "${selected}")"
    else
        log 'Could not download or verify a compatible Notion Desktop snapshot.'
    fi
elif [[ ! "${latest}" =~ ^[0-9a-f]{64}$ ]]; then
    log 'Could not read the official Notion Desktop stable ref.'
fi

[[ -n "${selected}" ]] || { log 'No verified Notion Desktop snapshot is available.'; exit 1; }
if [[ "${mode}" == image ]]; then
    install_chrome
fi
activate_snapshot "${selected}"
log "Notion Desktop stable ${selected_commit} is available through ${launcher}."
