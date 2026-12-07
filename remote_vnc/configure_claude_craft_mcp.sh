#!/usr/bin/env bash

set -Eeuo pipefail
umask 077

claude_executable="${HOME}/.local/bin/claude"
if [[ ! -x "${claude_executable}" ]] ||
   ! "${claude_executable}" --version >/dev/null 2>&1; then
    printf '[claude-craft-mcp] The container Claude Code executable is unavailable.\n' >&2
    exit 1
fi

for app_name in wordcraft vectorcraft deckcraft; do
    if [[ ! -x "${HOME}/.local/bin/${app_name}-cli" ]]; then
        printf '[claude-craft-mcp] %s CLI is unavailable.\n' "${app_name}" >&2
        exit 1
    fi
done

config_directory="${CLAUDE_CONFIG_DIR:-${HOME}}"
config_file="${config_directory}/.claude.json"
mkdir -p -- "${config_directory}"
exec 8> "${config_directory}/.remote-vnc-claude-mcp.lock"
if ! flock -w 10 8; then
    printf '[claude-craft-mcp] Could not acquire the Claude MCP configuration lock.\n' >&2
    exit 1
fi

if [[ -L "${config_file}" || ( -e "${config_file}" && ! -f "${config_file}" ) ]]; then
    printf '[claude-craft-mcp] The Claude configuration must be a regular user file.\n' >&2
    exit 1
fi

servers="$(jq -cn --arg bin "${HOME}/.local/bin" '
    def server($name; $args): {type: "stdio", command: ($bin + "/" + $name + "-cli"), args: $args};
    {
        wordcraft: server("wordcraft"; ["mcp"]),
        vectorcraft: server("vectorcraft"; ["mcp", "--headless"]),
        deckcraft: server("deckcraft"; ["mcp"])
    }
')"
verify_config() {
    jq -e -s --argjson servers "${servers}" '
        length == 1 and (.[0].mcpServers |
            [to_entries[] | select(.key as $key | $servers | has($key))] |
            from_entries == $servers)
    ' "${config_file}" >/dev/null 2>&1
}

link_host_credentials() {
    local host_file="$1"
    local credential_directory="${CLAUDE_CONFIG_DIR:-${HOME}/.claude}"
    local container_file="${credential_directory}/.credentials.json"
    local resolved_directory

    [[ -f "${host_file}" ]] || return 0
    [[ ! -e "${container_file}" && ! -L "${container_file}" ]] || return 0
    mkdir -p -m 700 -- "${credential_directory}" || return 1
    resolved_directory="$(cd -P -- "${credential_directory}" && pwd -P)" || return 1
    case "${resolved_directory}" in
        /bluehive-home|/bluehive-home/*|/host|/host/*)
            printf '[claude-craft-mcp] Claude credentials must link from a private container directory.\n' >&2
            return 1
            ;;
    esac
    chmod go-rwx "${resolved_directory}" || return 1
    if ! ln -s -- "${host_file}" "${container_file}" && [[ ! -L "${container_file}" && ! -f "${container_file}" ]]; then
        printf '[claude-craft-mcp] Could not link the existing BlueHive Claude Code login.\n' >&2
        return 1
    fi
    printf '[claude-craft-mcp] BlueHive Claude Code login is available to the container.\n'
}

host_credentials_file=/bluehive-home/.claude/.credentials.json
if [[ -f "${config_file}" ]] && verify_config; then
    link_host_credentials "${host_credentials_file}"
    printf '[claude-craft-mcp] WordCraft, VectorCraft and DeckCraft already configured for Claude Code.\n'
    exit 0
fi

# Claude's add-json command rejects an existing name. Replace just the three
# user-level entries together, preserving the old file if any write fails.
staging_file="$(mktemp "${config_directory}/.claude.json.XXXXXXXX")"
trap 'rm -f -- "${staging_file}"' EXIT
source_file="${config_file}"
if [[ ! -e "${source_file}" ]]; then source_file=/dev/null; fi
if ! jq -e -s --argjson servers "${servers}" '
    if length == 0 then {mcpServers: $servers}
    elif length != 1 or (.[0] | type) != "object" then error("invalid config")
    else .[0] |
        if (.mcpServers == null or (.mcpServers | type) == "object")
        then .mcpServers = ((.mcpServers // {}) + $servers)
        else error("invalid MCP config") end
    end
' "${source_file}" > "${staging_file}" 2>/dev/null; then
    printf '[claude-craft-mcp] Could not read the existing Claude configuration.\n' >&2
    exit 1
fi
mv -f -- "${staging_file}" "${config_file}"
if ! verify_config; then
    printf '[claude-craft-mcp] Could not verify the Claude Craft MCP entries.\n' >&2
    exit 1
fi
link_host_credentials "${host_credentials_file}"
printf '[claude-craft-mcp] WordCraft, VectorCraft and DeckCraft registered in Claude Code user config.\n'
