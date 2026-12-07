#!/usr/bin/env bash

set -Eeuo pipefail
repository_directory="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fixture_directory="$(mktemp -d)"
trap 'rm -rf "${fixture_directory}"' EXIT

export HOME="${fixture_directory}/home"
export XDG_CONFIG_HOME="${HOME}/.config"
export XDG_DATA_HOME="${HOME}/.local/share"
export XDG_DATA_DIRS="${fixture_directory}/system"
export XDG_CACHE_HOME="${HOME}/.cache"
export XDG_CURRENT_DESKTOP=XFCE
unset BROWSER
export TEST_HANDLER_DIRECTORY="${fixture_directory}/handlers"
export PATH="${fixture_directory}/bin:${PATH}"
mkdir -p "${TEST_HANDLER_DIRECTORY}" "${XDG_CONFIG_HOME}/xfce4" \
    "${XDG_DATA_HOME}/applications" "${XDG_DATA_DIRS}/applications" "${fixture_directory}/bin"

cat > "${fixture_directory}/bin/xdg-mime" <<'MOCK'
#!/usr/bin/env bash
set -eu
case "$1" in
    query) cat "${TEST_HANDLER_DIRECTORY}/${3##*/}" ;;
    default)
        printf '%s\n' "$2" > "${TEST_HANDLER_DIRECTORY}/${3##*/}"
        printf '%s %s\n' "$2" "$3" >> "${TEST_HANDLER_DIRECTORY}/writes"
        ;;
esac
MOCK
cat > "${fixture_directory}/bin/xdg-settings" <<'MOCK'
#!/usr/bin/env bash
set -eu
[[ "$*" == 'get default-web-browser' ]]
cat "${TEST_HANDLER_DIRECTORY}/http"
MOCK
chmod +x "${fixture_directory}/bin/xdg-mime" "${fixture_directory}/bin/xdg-settings"
ln -s "$(type -P true)" "${fixture_directory}/bin/google-chrome-stable"
ln -s "$(type -P true)" "${fixture_directory}/bin/firefox"

notion_id=com.notion.app.desktop.notion.desktop
printf '[Desktop Entry]\nMimeType=x-scheme-handler/notion;\n' \
    > "${XDG_DATA_HOME}/applications/${notion_id}"
printf '[Desktop Entry]\nExec=/usr/bin/google-chrome-stable %%U\n' \
    > "${XDG_DATA_DIRS}/applications/google-chrome.desktop"
printf '[Desktop Entry]\nExec=/usr/bin/google-chrome-stable %%U\n' \
    > "${XDG_DATA_DIRS}/applications/com.google.Chrome.desktop"
printf '[Desktop Entry]\nExec=firefox %%u\n' > "${XDG_DATA_DIRS}/applications/firefox.desktop"
printf 'WebBrowser=debian-sensible-browser\n' > "${XDG_CONFIG_HOME}/xfce4/helpers.rc"
printf 'chatgpt.desktop\n' > "${TEST_HANDLER_DIRECTORY}/http"
printf 'chatgpt.desktop\n' > "${TEST_HANDLER_DIRECTORY}/https"
printf 'old-notion.desktop\n' > "${TEST_HANDLER_DIRECTORY}/notion"

repair() {
    bash "${repository_directory}/remote_vnc/configure_desktop.sh" repair-web-handlers
}
repair
grep -Fxq "${notion_id}" "${TEST_HANDLER_DIRECTORY}/notion"
grep -Fxq 'com.google.Chrome.desktop' "${TEST_HANDLER_DIRECTORY}/http"
grep -Fxq 'com.google.Chrome.desktop' "${TEST_HANDLER_DIRECTORY}/https"
repair
[[ "$(wc -l < "${TEST_HANDLER_DIRECTORY}/writes")" -eq 3 ]]

# The prior Chrome desktop ID still serves images with the older packaging.
rm "${XDG_DATA_DIRS}/applications/com.google.Chrome.desktop"
printf 'chatgpt.desktop\n' > "${TEST_HANDLER_DIRECTORY}/http"
printf 'chatgpt.desktop\n' > "${TEST_HANDLER_DIRECTORY}/https"
repair
grep -Fxq 'google-chrome.desktop' "${TEST_HANDLER_DIRECTORY}/http"
grep -Fxq 'google-chrome.desktop' "${TEST_HANDLER_DIRECTORY}/https"

# Reusing an existing desktop profile still repairs a newly broken scheme.
: > "${TEST_HANDLER_DIRECTORY}/writes"
printf 'firefox.desktop\n' > "${TEST_HANDLER_DIRECTORY}/http"
printf 'chatgpt.desktop\n' > "${TEST_HANDLER_DIRECTORY}/https"
profile_version="$(sed -n 's/^profile_version="\([^"]*\)"$/\1/p' "${repository_directory}/remote_vnc/configure_desktop.sh")"
printf '%s:Greybird:Default:UNAVAILABLE\n' "${profile_version}" \
    > "${XDG_CACHE_HOME}/remote-vnc/desktop-profile-version"
bash "${repository_directory}/remote_vnc/configure_desktop.sh" apply
[[ "$(cat "${TEST_HANDLER_DIRECTORY}/writes")" == 'firefox.desktop x-scheme-handler/https' ]]

# Even a default currently resolving to ChatGPT can be an explicit user choice.
for mime_file in "${XDG_CONFIG_HOME}/mimeapps.list" "${XDG_CONFIG_HOME}/xfce-mimeapps.list" \
    "${XDG_DATA_HOME}/applications/mimeapps.list"; do
    : > "${TEST_HANDLER_DIRECTORY}/writes"
    printf 'chatgpt.desktop\n' > "${TEST_HANDLER_DIRECTORY}/https"
    printf '[Default Applications]\nx-scheme-handler/https=chatgpt.desktop;\n' > "${mime_file}"
    repair
    [[ ! -s "${TEST_HANDLER_DIRECTORY}/writes" ]]
    rm "${mime_file}"
done
printf 'WebBrowser=firefox\n' > "${XDG_CONFIG_HOME}/xfce4/helpers.rc"
repair
[[ ! -s "${TEST_HANDLER_DIRECTORY}/writes" ]]

printf 'WebBrowser=debian-sensible-browser\n' > "${XDG_CONFIG_HOME}/xfce4/helpers.rc"
rm "${XDG_DATA_DIRS}/applications/google-chrome.desktop" \
    "${XDG_DATA_DIRS}/applications/firefox.desktop"
if repair; then
    printf 'FAIL: browser repair reported success without an installed browser\n' >&2
    exit 1
fi
[[ ! -s "${TEST_HANDLER_DIRECTORY}/writes" ]]
printf 'PASS: official Notion callback, browser fallback, existing user defaults and missing browser handling\n'
