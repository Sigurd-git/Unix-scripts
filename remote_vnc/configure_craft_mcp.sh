#!/usr/bin/env bash

set -Eeuo pipefail
umask 077

export CODEX_HOME="${CODEX_HOME:-${HOME}/.codex}"
codex_executable="${1:-}"
if [[ -z "${codex_executable}" ]]; then
    codex_executable="$(type -P codex || true)"
    if [[ -z "${codex_executable}" ]]; then
        printf '[craft-mcp] Skipping registration because Codex CLI is unavailable.\n'
        exit 0
    fi
fi
if [[ ! -x "${codex_executable}" ]] || ! command -v jq >/dev/null; then
    printf '[craft-mcp] Registration requires an executable Codex CLI and jq.\n' >&2
    exit 1
fi

mkdir -p "${CODEX_HOME}"
# Work outside the project that launched this job so its config cannot affect
# verification of entries in the user's Codex home.
cd /

entry_matches() {
    local name="$1"
    local executable="$2"
    shift 2

    "${codex_executable}" mcp get "${name}" --json 2>/dev/null |
        jq -e --arg command "${executable}" '
            .enabled == true and .transport.type == "stdio" and
            .transport.command == $command and .transport.args == $ARGS.positional and
            .transport.cwd == null
        ' --args -- "$@" >/dev/null 2>&1
}

wait_for_reply() {
    local identifier="$1"
    local reply

    while IFS= read -r reply <&4; do
        if jq -e --argjson id "${identifier}" '.id == $id' <<< "${reply}" >/dev/null 2>&1; then
            jq -e 'has("result")' <<< "${reply}" >/dev/null 2>&1
            return $?
        fi
    done
    return 1
}

write_config_edits() (
    local protocol_directory
    local app_server_pid=""
    local request

    protocol_directory="$(mktemp -d)" || exit 1
    cleanup_protocol() {
        if [[ -n "${app_server_pid}" ]]; then
            kill "${app_server_pid}" 2>/dev/null || true
            wait "${app_server_pid}" 2>/dev/null || true
        fi
        rm -f -- "${protocol_directory}/requests" "${protocol_directory}/replies"
        rmdir -- "${protocol_directory}"
    }
    trap cleanup_protocol EXIT
    trap 'exit 124' TERM
    mkfifo "${protocol_directory}/requests" "${protocol_directory}/replies" || exit 1
    "${codex_executable}" app-server --listen stdio:// \
        < "${protocol_directory}/requests" > "${protocol_directory}/replies" 2>/dev/null &
    app_server_pid=$!
    exec 3> "${protocol_directory}/requests" 4< "${protocol_directory}/replies" || exit 1

    # A batch scoped to the individual MCP entries leaves other TOML keys and
    # comments intact, including keys this version of Codex may not recognize.
    printf '%s\n' \
        '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"remote-vnc-craft-mcp","version":"1.0.0"}}}' >&3 || exit 1
    wait_for_reply 1 || exit 1
    request="$(jq -cn --argjson edits "${1}" '
        {jsonrpc: "2.0", id: 2, method: "config/batchWrite", params: {edits: $edits}}
    ')" || exit 1
    printf '%s\n' '{"jsonrpc":"2.0","method":"initialized"}' "${request}" >&3 || exit 1
    wait_for_reply 2 || exit 1
    exec 3>&- 4<&-
    wait "${app_server_pid}" || exit 1
    app_server_pid=""
)

prepare_registration() {
    local name="$1"
    local executable="${HOME}/.local/bin/${name}-cli"
    local edit
    shift

    if [[ ! -x "${executable}" ]]; then
        printf '[craft-mcp] %s CLI is unavailable.\n' "${name}" >&2
        return 1
    fi
    if entry_matches "${name}" "${executable}" "$@"; then
        printf '[craft-mcp] %s already configured.\n' "${name}"
        return 0
    fi
    edit="$(jq -cn --arg name "${name}" --arg command "${executable}" '
        {keyPath: ("mcp_servers." + $name), value: {command: $command, args: $ARGS.positional}, mergeStrategy: "replace"}
    ' --args -- "$@")" || return 1
    config_edits+=("${edit}")
}

registration_status=0
config_edits=()
prepare_registration wordcraft mcp || registration_status=1
prepare_registration vectorcraft mcp --headless || registration_status=1
prepare_registration deckcraft mcp || registration_status=1
if [[ ${#config_edits[@]} -gt 0 ]]; then
    edits="$(printf '%s\n' "${config_edits[@]}" | jq -cs '.')"
    if ! write_config_edits "${edits}"; then
        printf '[craft-mcp] Could not write the Codex configuration.\n' >&2
        exit 1
    fi
fi

verify_registration() {
    local name="$1"
    shift

    if entry_matches "${name}" "${HOME}/.local/bin/${name}-cli" "$@"; then
        printf '[craft-mcp] %s configured and verified.\n' "${name}"
        return 0
    fi
    printf '[craft-mcp] Could not verify %s.\n' "${name}" >&2
    return 1
}

if [[ ${#config_edits[@]} -gt 0 ]]; then
    verify_registration wordcraft mcp || registration_status=1
    verify_registration vectorcraft mcp --headless || registration_status=1
    verify_registration deckcraft mcp || registration_status=1
fi
exit "${registration_status}"
