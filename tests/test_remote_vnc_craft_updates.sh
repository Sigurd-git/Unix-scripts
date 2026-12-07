#!/usr/bin/env bash

# Run on Linux: bash tests/test_remote_vnc_craft_updates.sh
set -Eeuo pipefail

repository_directory="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
updater="${repository_directory}/remote_vnc/update_craft_apps.sh"
fixture_root="$(mktemp -d)"
trap 'rm -rf "${fixture_root}"' EXIT
mock_bin="${fixture_root}/mock-bin"
release_source="${fixture_root}/releases"
event_log="${fixture_root}/events"
updater_output="${fixture_root}/updater.log"
apps=(wordcraft vectorcraft deckcraft)
declare -A first_installed_cli
mkdir -p "${mock_bin}" "${release_source}"

cat > "${mock_bin}/curl" <<'MOCK_CURL'
#!/bin/bash
set -Eeuo pipefail
url=""
output=""
while [[ "$#" -gt 0 ]]; do
    case "$1" in
        --output|-o) output="$2"; shift 2 ;;
        --output=*) output="${1#*=}"; shift ;;
        https://*) url="$1"; shift ;;
        *) shift ;;
    esac
done

case "${url}" in
    https://api.github.com/repos/storytold/*/releases/latest*)
        app="${url#https://api.github.com/repos/storytold/}"
        app="${app%%/*}"
        relative_file="${app}/latest.json"
        printf 'check %s\n' "${app}" >> "${CRAFT_TEST_EVENTS}"
        ;;
    https://github.com/storytold/*/releases/download/*/*)
        asset="${url#https://github.com/storytold/}"
        app="${asset%%/*}"
        release="${asset#*/releases/download/}"
        relative_file="${app}/${release}"
        printf 'download %s %s\n' "${app}" "${release}" >> "${CRAFT_TEST_EVENTS}"
        ;;
    *) printf 'Unexpected request: %s\n' "${url}" >&2; exit 64 ;;
esac

source_file="${CRAFT_TEST_RELEASES}/${relative_file}"
[[ -f "${source_file}" ]] || exit 22
if [[ -z "${output}" || "${output}" == "-" ]]; then
    cat "${source_file}"
else
    cp "${source_file}" "${output}"
fi
MOCK_CURL

cat > "${mock_bin}/ldd" <<'MOCK_LDD'
#!/bin/bash
# The release fixtures stand in for dynamically linked Linux executables.
[[ "$#" -eq 1 && -x "$1" ]]
MOCK_LDD

cat > "${mock_bin}/readlink" <<'MOCK_READLINK'
#!/bin/bash
# Ignore any Craft releases already baked into the Linux test runner.
for argument in "$@"; do
    [[ "${argument}" != /opt/remote-vnc/craft/* ]] || exit 1
done
exec /usr/bin/readlink "$@"
MOCK_READLINK
chmod +x "${mock_bin}/curl" "${mock_bin}/ldd" "${mock_bin}/readlink"

publish_release() {
    local app="$1" version="$2" checksum_status="${3:-valid}"
    local package="${1}-${2}-linux-x86_64"
    local build_directory="${fixture_root}/build/${package}"
    local release_directory="${release_source}/${app}/v${version}"
    local checksum executable

    mkdir -p "${build_directory}/bin" "${build_directory}/share/applications" "${release_directory}"
    for executable in "${app}" "${app}-cli"; do
        cat > "${build_directory}/bin/${executable}" <<EXECUTABLE
#!/bin/bash
[[ "\${1:-}" == "--version" ]] || exit 64
printf '%s %s\\n' '${executable}' '${version}'
EXECUTABLE
        chmod +x "${build_directory}/bin/${executable}"
    done
    cat > "${build_directory}/share/applications/ai.storyteller.${app}.desktop" <<DESKTOP
[Desktop Entry]
Type=Application
Name=${app}
Exec=${app} %F
Terminal=false
Categories=Office;
DESKTOP
    tar -czf "${release_directory}/${package}.tar.gz" -C "${fixture_root}/build" "${package}"
    checksum="$(sha256sum "${release_directory}/${package}.tar.gz")"
    checksum="${checksum%% *}"
    if [[ "${checksum_status}" == invalid ]]; then
        printf 'corrupt transfer\n' >> "${release_directory}/${package}.tar.gz"
    fi
    printf '%s  %s\n' "${checksum}" "${package}.tar.gz" > "${release_directory}/SHA256SUMS.txt"
    jq -n --arg app "${app}" --arg version "${version}" --arg package "${package}.tar.gz" \
        --arg digest "sha256:${checksum}" \
        '("https://github.com/storytold/" + $app + "/releases/download/v" + $version + "/") as $base |
        {tag_name: ("v" + $version), draft: false, prerelease: false, assets: [
            {id: 1, name: $package, browser_download_url: ($base + $package), digest: $digest},
            {id: 2, name: "SHA256SUMS.txt", browser_download_url: ($base + "SHA256SUMS.txt")}
        ]}' > "${release_source}/${app}/latest.json"
}

fail() {
    printf '%s\n' "$*" >&2
    cat "${updater_output}" "${event_log}" >&2
    exit 1
}

run_updater() {
    local test_home="$1"

    mkdir -p "${test_home}" "${fixture_root}/temp"
    : > "${event_log}"
    env -i HOME="${test_home}" PATH="${mock_bin}:/usr/bin:/bin" LC_ALL=C TMPDIR="${fixture_root}/temp" \
        XDG_CONFIG_HOME="${test_home}/.config" XDG_DATA_HOME="${test_home}/.local/share" \
        XDG_STATE_HOME="${test_home}/.local/state" XDG_CACHE_HOME="${test_home}/.cache" \
        CRAFT_TEST_EVENTS="${event_log}" CRAFT_TEST_RELEASES="${release_source}" \
        /bin/bash "${updater}" user > "${updater_output}" 2>&1
}

assert_checks() {
    local app
    for app in "${apps[@]}"; do
        [[ "$(grep -Fxc "check ${app}" "${event_log}" || true)" -eq 1 ]] ||
            fail "Expected exactly one release check for ${app}"
    done
}

assert_downloads() {
    local expected="$1" actual
    actual="$(grep -Ec '^download .*\.tar\.gz$' "${event_log}" || true)"
    [[ "${actual}" -eq "${expected}" ]] ||
        fail "Expected ${expected} archive downloads, got ${actual}"
}

assert_installed() {
    local test_home="$1" app="$2" version="$3" executable actual desktop desktop_command
    for executable in "${app}" "${app}-cli"; do
        [[ -x "${test_home}/.local/bin/${executable}" ]] ||
            fail "Missing executable ${test_home}/.local/bin/${executable}"
        actual="$(env -i HOME="${test_home}" PATH="${test_home}/.local/bin:/usr/bin:/bin" \
            "${executable}" --version)" || fail "Cannot run ${executable} from the user's PATH"
        [[ "${actual}" == "${executable} ${version}" ]] ||
            fail "Expected ${executable} ${version}, got ${actual}"
    done
    desktop="${test_home}/.local/share/applications/ai.storyteller.${app}.desktop"
    [[ -f "${desktop}" ]] || fail "Missing desktop entry ${desktop}"
    desktop_command="$(sed -n 's/^Exec=//p' "${desktop}")"
    case "${desktop_command}" in
        "${app}"|"${app} "*|"\"${test_home}/.local/bin/${app}\""*|"${test_home}/.local/bin/${app}"*) ;;
        *) fail "Desktop entry does not launch the installed ${app}: ${desktop_command}" ;;
    esac
    grep -Eq '^NoDisplay=true$|^Hidden=true$' "${desktop}" &&
        fail "Desktop entry hides ${app}"
    return 0
}

test_home="${fixture_root}/installed"
for app in "${apps[@]}"; do
    publish_release "${app}" 1.1.0
done
run_updater "${test_home}" || fail 'Initial installation should succeed'
assert_checks
assert_downloads 3
for app in "${apps[@]}"; do
    assert_installed "${test_home}" "${app}" 1.1.0
    first_installed_cli["${app}"]="$(stat -Lc '%d:%i' "${test_home}/.local/bin/${app}-cli")"
done
printf 'PASS: initial installation exposes all three GUI commands, CLIs and desktop entries\n'

run_updater "${test_home}" || fail 'Release checks for installed versions should succeed'
assert_checks
assert_downloads 0
for app in "${apps[@]}"; do
    assert_installed "${test_home}" "${app}" 1.1.0
    [[ "$(stat -Lc '%d:%i' "${test_home}/.local/bin/${app}-cli")" == "${first_installed_cli[${app}]}" ]] ||
        fail "${app} was reinstalled even though the release was unchanged"
done
printf 'PASS: all three releases are checked again and no current package is downloaded\n'

publish_release vectorcraft 1.10.0
run_updater "${test_home}" || fail 'Updating VectorCraft should succeed'
assert_checks
assert_downloads 1
grep -Fxq 'download vectorcraft v1.10.0/vectorcraft-1.10.0-linux-x86_64.tar.gz' "${event_log}" ||
    fail 'Expected only the newer VectorCraft archive'
assert_installed "${test_home}" vectorcraft 1.10.0
assert_installed "${test_home}" wordcraft 1.1.0
assert_installed "${test_home}" deckcraft 1.1.0
printf 'PASS: only VectorCraft is replaced when its version increases\n'

publish_release vectorcraft 1.11.0 invalid
run_updater "${test_home}" || fail 'A failed upgrade should retain a usable installation'
assert_checks
assert_downloads 1
grep -Eiq 'checksum|sha.?256|digest|integrity' "${updater_output}" ||
    fail 'Expected an integrity failure in updater output'
assert_installed "${test_home}" vectorcraft 1.10.0
assert_installed "${test_home}" wordcraft 1.1.0
assert_installed "${test_home}" deckcraft 1.1.0
printf 'PASS: a corrupt update is reported and the previous version still works\n'

empty_test_home="${fixture_root}/fresh"
if run_updater "${empty_test_home}"; then
    fail 'A corrupt release should fail when there is no installed version'
fi
assert_checks
assert_downloads 3
grep -Eiq 'checksum|sha.?256|digest|integrity' "${updater_output}" ||
    fail 'Expected an integrity failure during initial installation'
[[ ! -e "${empty_test_home}/.local/bin/vectorcraft" ]] ||
    fail 'A failed initial installation exposed a VectorCraft launcher'
assert_installed "${empty_test_home}" wordcraft 1.1.0
assert_installed "${empty_test_home}" deckcraft 1.1.0
printf 'PASS: a failed first install returns failure and the other apps still install\n'
