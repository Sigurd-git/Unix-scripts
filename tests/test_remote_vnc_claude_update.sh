#!/usr/bin/env bash

# Run on Linux: bash tests/test_remote_vnc_claude_update.sh
set -Eeuo pipefail

repository_directory="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fixture_directory="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "${fixture_directory}"' EXIT
export HOME="${fixture_directory}/home"
export MOCK_RELEASE="${fixture_directory}/release"
export MOCK_DOWNLOAD_LOG="${fixture_directory}/downloads"
export ANTHROPIC_API_KEY=fixture-value
mock_bin="${fixture_directory}/bin"
seed="${fixture_directory}/image/claude"
system_launcher="${fixture_directory}/system/claude"
user_launcher="${HOME}/.local/bin/claude"
installer="${fixture_directory}/update_claude_code.sh"
mkdir -p "${MOCK_RELEASE}" "${mock_bin}" "${HOME}/.claude"
printf 'keep existing user state\n' > "${HOME}/.claude/settings.json"
sed -e "s|^seed=/opt/remote-vnc/claude/claude$|seed=${seed}|" \
    -e "s|^        launcher=/usr/local/bin/claude$|        launcher=${system_launcher}|" \
    "${repository_directory}/remote_vnc/update_claude_code.sh" > "${installer}"
export PATH="${mock_bin}:${PATH}"

cat > "${mock_bin}/curl" <<'MOCK'
#!/usr/bin/env bash
set -Eeuo pipefail
destination=""
while [[ $# -gt 1 ]]; do
    if [[ "$1" == --output ]]; then destination="$2"; shift; fi
    shift
done
printf '%s\n' "$1" >> "${MOCK_DOWNLOAD_LOG}"
case "$1" in
    https://downloads.claude.ai/claude-code-releases/latest) cat "${MOCK_RELEASE}/latest" ;;
    https://downloads.claude.ai/claude-code-releases/*/manifest.json)
        cat "${MOCK_RELEASE}/manifest.json"
        ;;
    https://downloads.claude.ai/claude-code-releases/*/linux-x64/claude)
        cp "${MOCK_RELEASE}/claude" "${destination:?}"
        ;;
    *) exit 1 ;;
esac
MOCK

cat > "${mock_bin}/od" <<'MOCK'
#!/usr/bin/env bash
set -Eeuo pipefail
for argument in "$@"; do binary="${argument}"; done
grep -qx '# Native ELF fixture' "${binary}" || exit 1
printf ' 7f 45 4c 46 02 01 00 00 00 00 00 00 00 00 00 00\n'
printf ' 02 00 3e 00\n'
MOCK
chmod +x "${mock_bin}/curl" "${mock_bin}/od"

prepare_release() {
    local version="$1" reported_version="${2:-$1}" checksum size
    printf '#!/bin/sh\n# Native ELF fixture\n' > "${MOCK_RELEASE}/claude"
    cat >> "${MOCK_RELEASE}/claude" <<'MOCK'
test "$1" = --version || exit 1
test -z "${ANTHROPIC_API_KEY:-}" || exit 1
test "$CLAUDE_CONFIG_DIR" = "$HOME/.claude" || exit 1
MOCK
    printf 'printf "%%s\\n" "%s (Claude Code)"\n' "${reported_version}" >> "${MOCK_RELEASE}/claude"
    checksum="$(sha256sum < "${MOCK_RELEASE}/claude")"
    size="$(wc -c < "${MOCK_RELEASE}/claude")"
    printf '%s\n' "${version}" > "${MOCK_RELEASE}/latest"
    printf '{"version":"%s","platforms":{"linux-x64":{"binary":"claude","checksum":"%s","size":%d}}}\n' \
        "${version}" "${checksum%% *}" "${size}" > "${MOCK_RELEASE}/manifest.json"
}

run_installer() {
    bash "${installer}" "$1"
}

prepare_release 2.1.335
run_installer image > /dev/null
[[ "$(readlink "${system_launcher}")" == "${seed}" && -x "${seed}" ]]
seed_checksum="$(sha256sum < "${seed}")"

mv "${MOCK_RELEASE}/latest" "${MOCK_RELEASE}/offline"
run_installer user
[[ "$(readlink "${user_launcher}")" == "${seed}" ]]

prepare_release 2.1.336
run_installer user
[[ -x "${user_launcher}" && ! -L "${user_launcher}" ]]
user_checksum="$(sha256sum < "${user_launcher}")"
[[ "$(sha256sum < "${seed}")" == "${seed_checksum}" ]]

prepare_release 2.1.335
: > "${MOCK_DOWNLOAD_LOG}"
run_installer user
[[ "$(sha256sum < "${user_launcher}")" == "${user_checksum}" ]]
[[ "$(wc -l < "${MOCK_DOWNLOAD_LOG}")" -eq 1 ]]

prepare_release 2.1.337
printf '\n# sha mismatch fixture' >> "${MOCK_RELEASE}/claude"
size="$(wc -c < "${MOCK_RELEASE}/claude")"
jq --argjson size "${size}" '.platforms["linux-x64"].size = $size' \
    "${MOCK_RELEASE}/manifest.json" > "${MOCK_RELEASE}/adjusted.json"
mv "${MOCK_RELEASE}/adjusted.json" "${MOCK_RELEASE}/manifest.json"
run_installer user
[[ "$(sha256sum < "${user_launcher}")" == "${user_checksum}" ]]

prepare_release 2.1.337 2.1.332
run_installer user
[[ "$(sha256sum < "${user_launcher}")" == "${user_checksum}" ]]

mv "${user_launcher}" "${fixture_directory}/previous"
printf '#!/bin/sh\ntouch "%s"\n' "${fixture_directory}/external-launcher-invoked" \
    > "${fixture_directory}/external-launcher"
chmod +x "${fixture_directory}/external-launcher"
ln -s "${fixture_directory}/external-launcher" "${user_launcher}"
mv -f "${MOCK_RELEASE}/latest" "${MOCK_RELEASE}/offline"
run_installer user
[[ -x "${fixture_directory}/external-launcher" && ! -e "${fixture_directory}/external-launcher-invoked" ]]
[[ "$(readlink "${user_launcher}")" == "${seed}" ]]

mv "${seed}" "${fixture_directory}/seed-offline"
if run_installer user; then
    printf 'Expected failure with no usable local Claude Code.\n' >&2
    exit 1
fi
grep -Fxq 'keep existing user state' "${HOME}/.claude/settings.json"
printf 'PASS: verified image seed, atomic user update, rollback prevention, and offline fallback\n'
