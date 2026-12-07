#!/usr/bin/env bash

# Run on Linux: bash tests/test_remote_vnc_craft_image.sh
set -Eeuo pipefail

repository_directory="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fixture_directory="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "${fixture_directory}"' EXIT
release_directory="${fixture_directory}/release"
image_path_template="${fixture_directory}/images/vnc-craft.sif"
status_file="${fixture_directory}/state/status"
shared_image="${fixture_directory}/shared.sif"
checksum_file="${fixture_directory}/canonical.sha256"
mkdir -p "${release_directory}" "${fixture_directory}/bin" "${fixture_directory}/job-tmp"
cp "${repository_directory}/remote_vnc/"{build_vnc_image.sh,ubuntu-vnc-xfce-g3_24.04{,-craft}.def} \
    "${release_directory}/"
printf '#!/bin/bash\nexit 0\n' > "${release_directory}/update_craft_apps.sh"
printf '#!/bin/bash\nexit 0\n' > "${release_directory}/update_claude_code.sh"
printf '#!/bin/bash\nexit 0\n' > "${release_directory}/install_codex_seed.sh"
printf '#!/bin/bash\nexit 0\n' > "${release_directory}/install_notion_desktop.sh"
printf '#!/bin/bash\nexit 0\n' > "${release_directory}/install_chatgpt_desktop.sh"
printf 'fixture ChatGPT archive key\n' > "${release_directory}/chatgpt-archive-keyring.asc"
printf 'fixture canonical image\n' > "${shared_image}"
sha256sum "${shared_image}" > "${checksum_file}"
export PATH="${fixture_directory}/bin:${PATH}"
export SLURM_TMPDIR="${fixture_directory}/job-tmp"
export MOCK_SHARED_IMAGE="${shared_image}"
export MOCK_BUILD_LOG="${fixture_directory}/build.log"

cat > "${fixture_directory}/bin/apptainer" <<'MOCK'
#!/usr/bin/env bash
set -Eeuo pipefail
case "$1" in
    inspect)
        if [[ "$3" == "${MOCK_SHARED_IMAGE}" ]]; then
            printf '{"org.label-schema.vcs-ref": "2c27f9f", "any.accetto.version-sticker": "ubuntu24.04.4"}\n'
        else
            awk '$1 ~ /^org\.remote-vnc\./ { printf "\"%s\": \"%s\"\n", $1, $2 }' "$3"
        fi
        ;;
    exec)
        [[ "$3" == "${MOCK_SHARED_IMAGE}" ]]
        ;;
    build)
        [[ "${MOCK_OFFLINE:-}" != yes ]]
        [[ -r update_craft_apps.sh ]]
        [[ -r update_claude_code.sh ]]
        [[ -r install_codex_seed.sh ]]
        [[ -r install_notion_desktop.sh ]]
        [[ -r install_chatgpt_desktop.sh && -r chatgpt-archive-keyring.asc ]]
        grep -q '^    update_claude_code.sh /opt/remote-vnc-claude-installer.sh$' "$5"
        grep -q '^    install_codex_seed.sh /opt/remote-vnc-codex-seed-installer.sh$' "$5"
        grep -q '^    /bin/bash /opt/remote-vnc-codex-seed-installer.sh >/dev/null$' "$5"
        grep -q ' /usr/local/bin/codex --version$' "$5"
        grep -q '^    install_notion_desktop.sh /opt/remote-vnc-notion-installer.sh$' "$5"
        grep -q '^    /bin/bash /opt/remote-vnc-notion-installer.sh image$' "$5"
        grep -q ' /usr/bin/google-chrome-stable --version$' "$5"
        grep -q '^    install_chatgpt_desktop.sh /opt/remote-vnc-chatgpt-installer.sh$' "$5"
        grep -q '^    chatgpt-archive-keyring.asc /opt/chatgpt-archive-keyring.asc$' "$5"
        grep -q '^    /bin/bash /opt/remote-vnc-chatgpt-installer.sh >/dev/null$' "$5"
        grep -Fq 'dpkg-query -W -f=' "$5"
        grep -q '^    test -s /usr/share/applications/chatgpt.desktop$' "$5"
        [[ "${PWD}" == "${SLURM_TMPDIR}/"* ]]
        [[ "${APPTAINER_TMPDIR}" == "${PWD}/tmp" ]]
        [[ "${APPTAINER_CACHEDIR}" == "${PWD}/cache" ]]
        if grep -qx 'Bootstrap: localimage' "$5"; then
            [[ "$(readlink base.sif)" == "${MOCK_SHARED_IMAGE}" ]]
        fi
        head -n 2 "$5" >> "${MOCK_BUILD_LOG}"
        cp "$5" "$4"
        printf 'fixture Apptainer build log\n'
        ;;
    test)
        [[ "$2" == --cleanenv && "$3" == --contain && -r "$4" ]]
        [[ "${MOCK_FAIL_TEST:-}" != yes ]] || exit 5
        printf 'fixture Apptainer test log\n'
        ;;
    *) exit 2 ;;
esac
MOCK
chmod +x "${fixture_directory}/bin/apptainer"

run_builder() {
    bash "${release_directory}/build_vnc_image.sh" "${shared_image}" \
        "${image_path_template}" "${checksum_file}" \
        "${release_directory}/ubuntu-vnc-xfce-g3_24.04.def" "${status_file}" 30 \
        2> "${fixture_directory}/stderr"
}

derived_image="$(run_builder)"
[[ "${derived_image}" == "${image_path_template%.sif}"-*.sif && -s "${derived_image}" ]]
grep -qx 'Bootstrap: localimage' "${MOCK_BUILD_LOG}"
grep -qx 'IMAGE_READY:built' "${status_file}"
grep -q 'fixture Apptainer build log' "${fixture_directory}/stderr"
grep -q 'fixture Apptainer test log' "${fixture_directory}/stderr"
(cd "$(dirname "${derived_image}")" && sha256sum -c "$(basename "${derived_image}").sha256")

mv "${shared_image}" "${shared_image}.offline"
[[ "$(export MOCK_OFFLINE=yes; run_builder)" == "${derived_image}" ]]
grep -qx 'IMAGE_READY:user' "${status_file}"
[[ "$(wc -l < "${MOCK_BUILD_LOG}")" -eq 2 ]]

# Change the ChatGPT archive key so a fresh image is needed. A corrupt shared image
# must fall back to the digest-pinned OCI base.
printf '# changed fixture\n' >> "${release_directory}/chatgpt-archive-keyring.asc"
printf 'wrong canonical bytes\n' > "${shared_image}"
export MOCK_FAIL_TEST=yes
if run_builder > "${fixture_directory}/failed-stdout"; then
    cat "${fixture_directory}/failed-stdout" "${fixture_directory}/stderr" >&2
    printf 'Expected failed runtime validation to reject the derived SIF.\n' >&2
    exit 1
fi
unset MOCK_FAIL_TEST
[[ ! -s "${fixture_directory}/failed-stdout" ]]
shopt -s nullglob
private_images=("$(dirname "${derived_image}")/"*.sif)
incoming_directories=("$(dirname "${derived_image}")/".incoming.*)
[[ "${#private_images[@]}" -eq 1 && "${#incoming_directories[@]}" -eq 0 ]]
fallback_image="$(run_builder)"
[[ "${fallback_image}" != "${derived_image}" && -s "${fallback_image}" ]]
grep -qx 'Bootstrap: docker' "${MOCK_BUILD_LOG}"
grep -qx 'From: accetto/ubuntu-vnc-xfce-g3@sha256:99e3b0197ec645ac616f67a55768330955529c9da43f39f8c8cc4c4d0c28a3fa' \
    "${MOCK_BUILD_LOG}"
printf 'PASS: verified shared base, offline reuse, pinned fallback, and runtime validation before publication\n'
