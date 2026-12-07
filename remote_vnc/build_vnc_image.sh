#!/usr/bin/env bash

set -Eeuo pipefail
umask 077

shared_image_path="${1:?shared image path is required}"
image_path_template="${2:?private image path is required}"
canonical_checksum_file="${3:?canonical checksum file is required}"
base_definition_file="${4:?Apptainer base definition file is required}"
image_status_file="${5:?image status file is required}"
build_timeout_seconds="${6:-1800}"

bundle_directory="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
craft_definition_file="${bundle_directory}/ubuntu-vnc-xfce-g3_24.04-craft.def"
craft_installer="${bundle_directory}/update_craft_apps.sh"
claude_installer="${bundle_directory}/update_claude_code.sh"
codex_seed_installer="${bundle_directory}/install_codex_seed.sh"
notion_installer="${bundle_directory}/install_notion_desktop.sh"
chatgpt_installer="${bundle_directory}/install_chatgpt_desktop.sh"
chatgpt_archive_key="${bundle_directory}/chatgpt-archive-keyring.asc"
expected_source_digest="sha256:99e3b0197ec645ac616f67a55768330955529c9da43f39f8c8cc4c4d0c28a3fa"
expected_vcs_reference="2c27f9f"
expected_version_sticker="ubuntu24.04.4"
image_directory="$(dirname "${image_path_template}")"

[[ "${build_timeout_seconds}" =~ ^[1-9][0-9]*$ ]] || {
    printf 'Invalid image build timeout: %s\n' "${build_timeout_seconds}" >&2
    exit 2
}
for required_file in "${canonical_checksum_file}" "${base_definition_file}" \
    "${craft_definition_file}" "${craft_installer}" "${claude_installer}" \
    "${codex_seed_installer}" "${notion_installer}" \
    "${chatgpt_installer}" "${chatgpt_archive_key}"; do
    [[ -r "${required_file}" ]] || {
        printf 'Required image file is missing: %s\n' "${required_file}" >&2
        exit 2
    }
done
for required_command in awk sha256sum flock timeout; do
    command -v "${required_command}" >/dev/null 2>&1 || {
        printf 'Required image command is unavailable: %s\n' "${required_command}" >&2
        exit 2
    }
done

mkdir -p "${image_directory}" "$(dirname "${image_status_file}")"
chmod 700 "${image_directory}" "$(dirname "${image_status_file}")"
image_directory="$(cd "${image_directory}" && pwd -P)"
build_lock_file="${image_directory}/.build.lock"

write_image_status() {
    local status_value="$1"
    local temporary_status_file="${image_status_file}.tmp.$$"

    printf '%s\n' "${status_value}" > "${temporary_status_file}"
    mv "${temporary_status_file}" "${image_status_file}"
}

load_apptainer() {
    if command -v apptainer >/dev/null 2>&1; then
        return 0
    fi

    [[ -r /etc/profile.d/modules.sh ]] || {
        printf 'Environment Modules initialization is unavailable.\n' >&2
        return 1
    }
    # shellcheck disable=SC1091
    source /etc/profile.d/modules.sh 2>/dev/null || true
    type module >/dev/null 2>&1 || return 1
    module purge
    module load apptainer/1.4.1
    command -v apptainer >/dev/null 2>&1
}

file_checksum() {
    sha256sum < "$1" | awk '{ print $1; exit }'
}

file_matches_checksum() {
    local requested_file="$1"
    local expected_checksum="$2"
    local actual_checksum

    [[ -r "${requested_file}" ]] || return 1
    actual_checksum="$(file_checksum "${requested_file}")" || return 1
    [[ "${actual_checksum}" == "${expected_checksum}" ]]
}

within_build_deadline() {
    local remaining_seconds=$((build_deadline - SECONDS))

    ((remaining_seconds > 0)) || {
        printf 'The VNC image build deadline expired.\n' >&2
        return 3
    }
    timeout --kill-after=30s "${remaining_seconds}" "$@" 9>&-
}

shared_image_is_valid() {
    local labels

    file_matches_checksum "${shared_image_path}" "${expected_canonical_checksum}" ||
        return 1
    labels="$(within_build_deadline apptainer inspect --json "${shared_image_path}")" ||
        return 1
    grep -Fq "\"org.label-schema.vcs-ref\": \"${expected_vcs_reference}\"" \
        <<< "${labels}" || return 1
    grep -Fq "\"any.accetto.version-sticker\": \"${expected_version_sticker}\"" \
        <<< "${labels}" || return 1
    within_build_deadline apptainer exec --cleanenv "${shared_image_path}" /bin/sh -c \
        'for command_name in vncserver vncpasswd xfce4-session bwrap; do
            command -v "${command_name}" >/dev/null || exit 1
        done'
}

craft_image_is_valid() {
    local requested_image="$1"
    local labels

    labels="$(within_build_deadline apptainer inspect --json "${requested_image}")" ||
        return 1
    grep -Fq "\"org.remote-vnc.craft-recipe\": \"${recipe_digest}\"" \
        <<< "${labels}" || return 1
    if ! grep -Fq "\"org.remote-vnc.base-source\": \"sif:sha256:${expected_canonical_checksum}\"" \
        <<< "${labels}" &&
       ! grep -Fq "\"org.remote-vnc.base-source\": \"oci:${expected_source_digest}\"" \
        <<< "${labels}"; then
        return 1
    fi
    within_build_deadline apptainer test --cleanenv --contain "${requested_image}"
}

cached_image_is_valid() {
    local recorded_checksum
    local recorded_filename

    [[ -r "${user_image_path}" && -r "${user_checksum_file}" ]] || return 1
    read -r recorded_checksum recorded_filename < "${user_checksum_file}" || return 1
    [[ "${recorded_checksum}" =~ ^[0-9a-f]{64}$ ]] || return 1
    [[ "${recorded_filename}" == "$(basename "${user_image_path}")" ]] || return 1
    file_matches_checksum "${user_image_path}" "${recorded_checksum}" || return 1
    craft_image_is_valid "${user_image_path}"
}

write_image_status "CHECKING_IMAGE"
expected_canonical_checksum="$(
    awk 'length($1) == 64 && $1 ~ /^[0-9a-fA-F]+$/ { print tolower($1); exit }' \
        "${canonical_checksum_file}"
)"
[[ "${expected_canonical_checksum}" =~ ^[0-9a-f]{64}$ ]] || {
    printf 'Canonical image checksum file is invalid: %s\n' \
        "${canonical_checksum_file}" >&2
    exit 2
}
pinned_oci_from="$(awk '/^From: / { print; exit }' "${base_definition_file}")"
[[ "${pinned_oci_from}" == "From: accetto/ubuntu-vnc-xfce-g3@${expected_source_digest}" ]] &&
    grep -Fxq 'Bootstrap: docker' "${base_definition_file}" || {
    printf 'Apptainer base definition does not use the pinned OCI source digest.\n' >&2
    exit 4
}

# File names and transient build paths do not affect the identity of the recipe.
recipe_digest="$(
    {
        printf '%s\n' "${expected_canonical_checksum}"
        file_checksum "${BASH_SOURCE[0]}"
        file_checksum "${base_definition_file}"
        file_checksum "${craft_definition_file}"
        file_checksum "${craft_installer}"
        file_checksum "${claude_installer}"
        file_checksum "${codex_seed_installer}"
        file_checksum "${notion_installer}"
        file_checksum "${chatgpt_installer}"
        file_checksum "${chatgpt_archive_key}"
    } | sha256sum | awk '{ print $1; exit }'
)"
image_basename="$(basename "${image_path_template}" .sif)"
user_image_path="${image_directory}/${image_basename}-${recipe_digest:0:16}.sif"
user_checksum_file="${user_image_path}.sha256"

exec 9> "${build_lock_file}"
build_deadline=$((SECONDS + build_timeout_seconds))
if ! flock -w "${build_timeout_seconds}" 9; then
    printf 'Timed out waiting for the VNC image build lock: %s\n' \
        "${build_lock_file}" >&2
    exit 3
fi

load_apptainer >&2 || {
    printf 'Apptainer 1.4.1 could not be loaded.\n' >&2
    exit 4
}

if cached_image_is_valid >&2; then
    write_image_status "IMAGE_READY:user"
    printf '[remote-vnc] Using cached private Craft VNC image: %s\n' "${user_image_path}" >&2
    printf '%s\n' "${user_image_path}"
    exit 0
fi

build_root=""
incoming_directory=""
cleanup_build_files() {
    [[ -z "${build_root}" ]] || rm -rf -- "${build_root}" || true
    [[ -z "${incoming_directory}" ]] || rm -rf -- "${incoming_directory}" || true
}
trap cleanup_build_files EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
# Build extraction and Apptainer's download cache need node-local storage.
build_root="$(mktemp -d "${SLURM_TMPDIR:-/tmp}/remote-vnc-image.XXXXXXXX")"
build_root="$(cd "${build_root}" && pwd -P)"
incoming_directory="$(mktemp -d "${image_directory}/.incoming.XXXXXXXX")"
temporary_image="${incoming_directory}/image.sif"
temporary_checksum_file="${incoming_directory}/image.sha256"
mkdir -p "${build_root}/cache" "${build_root}/tmp"
export APPTAINER_CACHEDIR="${build_root}/cache"
export APPTAINER_TMPDIR="${build_root}/tmp"

if shared_image_is_valid >&2; then
    absolute_shared_image="$(cd "$(dirname "${shared_image_path}")" && pwd -P)/$(basename "${shared_image_path}")"
    ln -s -- "${absolute_shared_image}" "${build_root}/base.sif"
    bootstrap_header="Bootstrap: localimage"
    from_header="From: ${build_root}/base.sif"
    base_source="sif:sha256:${expected_canonical_checksum}"
    printf '[remote-vnc] Using verified shared VNC image as the Craft base: %s\n' \
        "${shared_image_path}" >&2
else
    bootstrap_header="Bootstrap: docker"
    from_header="${pinned_oci_from}"
    base_source="oci:${expected_source_digest}"
    printf '[remote-vnc] Shared VNC image did not pass validation or is unavailable: %s\n' \
        "${shared_image_path}" >&2
    printf '[remote-vnc] Using the pinned OCI base: %s\n' "${expected_source_digest}" >&2
fi

cp "${craft_installer}" "${claude_installer}" "${codex_seed_installer}" \
    "${notion_installer}" "${chatgpt_installer}" "${chatgpt_archive_key}" "${build_root}/"
{
    printf '%s\n%s\n' "${bootstrap_header}" "${from_header}"
    sed '1,2d' "${craft_definition_file}"
    printf '\n%%labels\n    org.remote-vnc.craft-recipe %s\n    org.remote-vnc.base-source %s\n' \
        "${recipe_digest}" "${base_source}"
} > "${build_root}/craft.def"

write_image_status "BUILDING_IMAGE"
printf '[remote-vnc] Building a private Craft VNC image in Slurm Job %s.\n' \
    "${SLURM_JOB_ID:-unknown}" >&2
# Apptainer resolves relative %files sources from the directory invoking build.
(
    cd "${build_root}"
    within_build_deadline apptainer build --fakeroot --notest "${temporary_image}" craft.def
) >&2
craft_image_is_valid "${temporary_image}" >&2 || {
    printf 'Built Craft VNC image failed its runtime checks.\n' >&2
    exit 5
}

built_checksum="$(file_checksum "${temporary_image}")"
printf '%s  %s\n' "${built_checksum}" "$(basename "${user_image_path}")" \
    > "${temporary_checksum_file}"
chmod 400 "${temporary_image}" "${temporary_checksum_file}"
mv -f -- "${temporary_image}" "${user_image_path}"
mv -f -- "${temporary_checksum_file}" "${user_checksum_file}"

write_image_status "IMAGE_READY:built"
printf '[remote-vnc] Private Craft VNC image is ready: %s\n' "${user_image_path}" >&2
printf '%s\n' "${user_image_path}"
