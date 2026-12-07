#!/usr/bin/env bash

set -Eeuo pipefail
umask 022

script_directory="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
archive_key="${1:-${script_directory}/chatgpt-archive-keyring.asc}"
repo_url=https://persistent.oaistatic.com/codex-app-prod/linux/deb
signing_fingerprint=3BFA0E4AE8B8CC16A2D9BA684A3B4A566C4660E4
seed_record=/etc/bh-env/chatgpt-desktop.env
desktop_file=/usr/share/applications/chatgpt.desktop

log() {
    printf '[chatgpt-desktop] %s\n' "$*" >&2
}

installed_version() {
    local state launcher
    state="$(dpkg-query -W -f='${Status}\t${Version}' chatgpt 2>/dev/null)" || return 1
    [[ "${state%%$'\t'*}" == 'install ok installed' && "${state#*$'\t'}" != "${state}" ]] ||
        return 1
    launcher="$(command -v chatgpt)" || return 1
    [[ -x "${launcher}" && -s "${desktop_file}" ]] || return 1
    printf '%s\n' "${state#*$'\t'}"
}

[[ "$(dpkg --print-architecture)" == amd64 ]] || {
    log 'This recipe uses the official ChatGPT Desktop Debian amd64 release.'
    exit 2
}
[[ -r "${archive_key}" ]] || { log "Missing signing key ${archive_key}."; exit 2; }
if [[ -s "${seed_record}" ]] && version="$(installed_version)" &&
   grep -Fxq 'CHATGPT_PACKAGE=chatgpt' "${seed_record}" &&
   grep -Fxq "CHATGPT_VERSION=${version}" "${seed_record}" &&
   grep -Eq '^CHATGPT_DEB_SHA256=[0-9a-f]{64}$' "${seed_record}"; then
    log "Reusing ChatGPT Desktop ${version} from the verified seed."
    cat "${seed_record}"
    exit 0
fi

staging="$(mktemp -d "${TMPDIR:-/tmp}/chatgpt-desktop.XXXXXXXX")"
record_staging=""
cleanup() {
    rm -rf -- "${staging}"
    if [[ -n "${record_staging}" ]]; then rm -f -- "${record_staging}"; fi
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
mkdir -m 700 "${staging}/gnupg"
mkdir "${staging}/lists"
: > "${staging}/status"
keyring="${staging}/chatgpt.gpg"
export DEBIAN_FRONTEND=noninteractive

if ! command -v gpg >/dev/null; then
    timeout --kill-after=5s 120 apt-get -o APT::Sandbox::User=root \
        install -y --no-install-recommends gpg >&2
fi
fingerprint="$(
    gpg --batch --no-options --homedir "${staging}/gnupg" --show-keys \
        --with-colons "${archive_key}" |
        awk -F: '$1 == "pub" { primary=1 } primary && $1 == "fpr" { print $10; primary=0 }'
)"
[[ "${fingerprint}" == "${signing_fingerprint}" ]] || {
    log 'Signing key fingerprint does not match the OpenAI archive key.'
    exit 3
}
gpg --batch --no-options --homedir "${staging}/gnupg" --dearmor \
    --output "${keyring}" "${archive_key}"
printf 'deb [arch=amd64 signed-by=%s] %s stable main\n' "${keyring}" "${repo_url}" \
    > "${staging}/chatgpt.list"

# Use the vendor repository alone when selecting/downloading the .deb.
# Install it against the regular Ubuntu sources to resolve dependencies.
openai_apt=(
    -o APT::Sandbox::User=root -o Acquire::Retries=1 -o Acquire::https::Timeout=25
    -o APT::Get::AllowUnauthenticated=false -o Acquire::AllowInsecureRepositories=false
    -o "Dir::Etc::sourcelist=${staging}/chatgpt.list" -o Dir::Etc::sourceparts=-
    -o "Dir::State::lists=${staging}/lists" -o "Dir::State::status=${staging}/status"
    -o Dir::Cache::pkgcache= -o Dir::Cache::srcpkgcache=
)
log 'Checking the signed OpenAI stable APT repository.'
timeout --kill-after=5s 60 apt-get "${openai_apt[@]}" -o APT::Update::Error-Mode=any update >&2
(
    cd "${staging}"
    timeout --kill-after=5s 360 apt-get "${openai_apt[@]}" download chatgpt >&2
)
packages=("${staging}"/chatgpt_*_amd64.deb)
[[ "${#packages[@]}" == 1 && -s "${packages[0]}" ]] || {
    log 'Expected one verified ChatGPT Desktop amd64 Debian package.'
    exit 3
}
[[ "$(dpkg-deb -f "${packages[0]}" Package)" == chatgpt &&
   "$(dpkg-deb -f "${packages[0]}" Architecture)" == amd64 ]] || {
    log 'The fetched Debian package has an unexpected name or architecture.'
    exit 3
}
expected_version="$(dpkg-deb -f "${packages[0]}" Version)"
archive_checksum="$(sha256sum < "${packages[0]}" | awk '{ print $1; exit }')"
log "Installing ChatGPT Desktop ${expected_version}."
if ! timeout --kill-after=5s 120 apt-get -o APT::Sandbox::User=root \
    install -y "${packages[0]}" >&2; then
    timeout --kill-after=5s 90 apt-get -o APT::Sandbox::User=root update >&2
    timeout --kill-after=5s 120 apt-get -o APT::Sandbox::User=root install -y "${packages[0]}" >&2
fi
[[ "$(installed_version)" == "${expected_version}" ]] || {
    log 'The installed package, launcher or desktop entry did not pass validation.'
    exit 4
}

mkdir -p "${seed_record%/*}"
record_staging="$(mktemp "${seed_record%/*}/.chatgpt-desktop.XXXXXXXX")"
printf 'CHATGPT_PACKAGE=chatgpt\nCHATGPT_VERSION=%s\nCHATGPT_DEB_SHA256=%s\n' \
    "${expected_version}" "${archive_checksum}" > "${record_staging}"
chmod 644 "${record_staging}"
mv -fT -- "${record_staging}" "${seed_record}"
record_staging=""
cat "${seed_record}"
