#!/usr/bin/env bash

set -Eeuo pipefail
repository_directory="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fixture_directory="$(mktemp -d)"
trap 'rm -rf "${fixture_directory}"' EXIT

start_vnc="${repository_directory}/remote_vnc/start_vnc.sh"
start_opencodex="${repository_directory}/remote_vnc/start_opencodex.sh"
awk '/^prepare_desktop_apps\(\)/ {copy=1} copy {print} copy && /^}/ {exit}' \
    "${start_vnc}" > "${fixture_directory}/prepare_desktop_apps.sh"
source "${fixture_directory}/prepare_desktop_apps.sh"

craft_update_script="fixture-release/update_craft_apps.sh"
claude_update_script="fixture-release/update_claude_code.sh"
notion_update_script="fixture-release/install_notion_desktop.sh"
craft_mcp_script="fixture-release/configure_craft_mcp.sh"
claude_mcp_script="fixture-release/configure_claude_craft_mcp.sh"
craft_update_log_file="${fixture_directory}/craft-update.log"
claude_update_log_file="${fixture_directory}/claude-update.log"
notion_update_log_file="${fixture_directory}/notion-update.log"
desktop_update_timeout_seconds=480
craft_mcp_timeout_seconds=30
desktop_timeout_kill_grace_seconds=5
apptainer_executable=fixture-apptainer
container_options=(exec --cleanenv)
image_path=fixture-image
call_log="${fixture_directory}/calls"
write_status() { printf '%s\n' "$1" >> "${call_log}"; }
timeout() {
    printf '%s\n' "$*" >> "${call_log}"
    if [[ "${*}" == *update_craft_apps.sh* ]]; then
        for ((attempt=0; attempt<100; attempt++)); do
            [[ ! -e "${fixture_directory}/claude-launch" || ! -e "${fixture_directory}/notion-launch" ]] || break
            sleep 0.01
        done
        [[ -e "${fixture_directory}/claude-launch" && -e "${fixture_directory}/notion-launch" ]] || return 99
        printf 'Craft updater log\n'
        return "${craft_update_status}"
    elif [[ "${*}" == *update_claude_code.sh* ]]; then
        : > "${fixture_directory}/claude-launch"
        printf 'Claude updater log\n'
        return "${claude_update_status}"
    elif [[ "${*}" == *install_notion_desktop.sh* ]]; then
        : > "${fixture_directory}/notion-launch"
        printf 'Notion updater log\n'
        return "${notion_update_status}"
    fi
}

craft_update_status=0
claude_update_status=0
notion_update_status=0
for environment_mode in mutable immutable; do
    : > "${call_log}"
    rm -f "${fixture_directory}/claude-launch" "${fixture_directory}/notion-launch"
    prepare_desktop_apps > "${fixture_directory}/startup.log" 2>&1
    [[ "$(head -n 1 "${call_log}")" == 'UPDATING_DESKTOP_APPS' ]]
    [[ "$(grep -c -x -- '-k 5 480 fixture-apptainer exec --cleanenv fixture-image /bin/bash fixture-release/update_craft_apps.sh user' "${call_log}")" -eq 1 ]]
    [[ "$(grep -c -x -- '-k 5 480 fixture-apptainer exec --cleanenv fixture-image /bin/bash fixture-release/update_claude_code.sh user' "${call_log}")" -eq 1 ]]
    [[ "$(grep -c -x -- '-k 5 480 fixture-apptainer exec --cleanenv fixture-image /bin/bash fixture-release/install_notion_desktop.sh user' "${call_log}")" -eq 1 ]]
    grep -xq -- '-k 5 30 fixture-apptainer exec --cleanenv fixture-image /bin/bash fixture-release/configure_claude_craft_mcp.sh' "${call_log}"
    if [[ "${environment_mode}" == 'immutable' ]]; then
        grep -xq -- '-k 5 30 fixture-apptainer exec --cleanenv fixture-image /bin/bash fixture-release/configure_craft_mcp.sh' "${call_log}"
    else
        [[ "$(wc -l < "${call_log}")" -eq 6 ]]
    fi
done
for failed_updater in craft claude notion; do
    : > "${call_log}"
    rm -f "${fixture_directory}/claude-launch" "${fixture_directory}/notion-launch"
    craft_update_status=0
    claude_update_status=0
    notion_update_status=0
    case "${failed_updater}" in
        craft) craft_update_status=124 ;;
        claude) claude_update_status=7 ;;
        notion) notion_update_status=5 ;;
    esac
    if prepare_desktop_apps > "${fixture_directory}/startup.log" 2>&1; then
        printf 'FAIL: startup ignored %s update failure\n' "${failed_updater}" >&2
        exit 1
    fi
    grep -iEq "${failed_updater}.*update failed.*${failed_updater}-update.log" "${fixture_directory}/startup.log"
    grep -qx 'Craft updater log' "${craft_update_log_file}"
    grep -qx 'Claude updater log' "${claude_update_log_file}"
    grep -qx 'Notion updater log' "${notion_update_log_file}"
    [[ "$(wc -l < "${call_log}")" -eq 4 ]]
done
awk '
    /^prepare_desktop_apps$/ {updates++}
    /container_desktop_profile_launcher.* prepare/ {desktop = NR; before_desktop = updates}
    END {exit !(desktop && updates == 1 && before_desktop == 1)}
' "${start_vnc}"
awk '
    /config\.toml auth\.json/ {migration=NR}
    /^write_service_state "UPDATING_AI_TOOLS"/ {update=NR}
    /^write_service_state "CONFIGURING_CRAFT_MCP"/ {registration=NR}
    /^write_service_state "STARTING_OPENCODEX_SUPERVISOR"/ {supervisor=NR}
    END {exit !(migration && migration < update && update < registration && registration < supervisor)}
' "${start_opencodex}"
printf 'PASS: both job modes update Craft, Claude and Notion in parallel, gate readiness on success, and configure MCP\n'

awk '/^bind_immutable_notion_home\(\)/ {copy=1} copy {print} copy && /^}/ {exit}' \
    "${start_vnc}" > "${fixture_directory}/bind_immutable_notion_home.sh"
source "${fixture_directory}/bind_immutable_notion_home.sh"
source "${repository_directory}/remote_vnc/environment_common.sh"
user_service_directory="${fixture_directory}/service"
state_directory="${user_service_directory}/state"
container_home=/home/fixture-user
default_profile="${user_service_directory}/environments/default/home/.config/Notion"
legacy_profile="${state_directory}/immutable-notion/.config/Notion"
cache_path="${state_directory}/immutable-notion/.local/share/remote-vnc/notion"
mkdir -p "${default_profile}" "${legacy_profile}"
touch "${default_profile}/signed-in-fixture"

for environment_name in default separate; do
    session_home="${fixture_directory}/job-${environment_name}/home"
    container_options=(exec --cleanenv)
    bind_immutable_notion_home
    profile_path="${user_service_directory}/environments/${environment_name}/home/.config/Notion"
    [[ -d "${profile_path}" && -d "${session_home}/.config/Notion" ]]
    [[ -d "${cache_path}" && -d "${session_home}/.local/share/remote-vnc/notion" ]]
    printf '%s\n' "${container_options[@]}" | grep -Fxq "${profile_path}:${container_home}/.config/Notion"
    printf '%s\n' "${container_options[@]}" | grep -Fxq "${cache_path}:${container_home}/.local/share/remote-vnc/notion"
    [[ -f "${default_profile}/signed-in-fixture" ]]
    if [[ "${environment_name}" == separate ]]; then
        [[ ! -e "${profile_path}/signed-in-fixture" ]]
    fi
    # Even when the old shared profile contains data, its account cannot be
    # assigned to another named environment.
    touch "${legacy_profile}/legacy-profile-fixture"
done
[[ -f "${legacy_profile}/legacy-profile-fixture" ]]
[[ ! -e "${user_service_directory}/environments/separate/home/.config/Notion/legacy-profile-fixture" ]]
printf 'PASS: same-name jobs reuse the Notion profile without sharing profiles across environments\n'

mcp_script="${repository_directory}/remote_vnc/configure_craft_mcp.sh"
PATH="${fixture_directory}" CODEX_HOME="${fixture_directory}/no-client" \
    /bin/bash "${mcp_script}" > "${fixture_directory}/no-client.log"
grep -q 'Codex CLI is unavailable' "${fixture_directory}/no-client.log"
[[ ! -e "${fixture_directory}/no-client" ]]

# Exercise the real CLI against a private home when it is installed locally.
if ! codex_executable="$(type -P codex)" || ! command -v jq >/dev/null; then
    printf 'SKIP: real MCP registration fixture needs Codex CLI and jq\n'
    exit 0
fi

export HOME="${fixture_directory}/home"
export CODEX_HOME="${HOME}/isolated-codex"
mkdir -p "${HOME}/.local/bin" "${CODEX_HOME}"
for app_name in wordcraft vectorcraft deckcraft; do
    ln -s "$(type -P true)" "${HOME}/.local/bin/${app_name}-cli"
done
cat > "${CODEX_HOME}/config.toml" <<'CONFIG'
model = "fixture-model"
# Unrelated comment and MCP server must survive migration.
[mcp_servers.unrelated]
command = "/opt/fixture/unrelated"
env = { SECRET = "private-fixture-value" }
fixture_key_unknown_to_codex = true

[mcp_servers.wordcraft]
command = "/Applications/WordCraft.app/Contents/MacOS/wordcraft-cli"
args = ["mcp"]

[mcp_servers.vectorcraft]
command = "/old/linux/vectorcraft-cli"
args = ["mcp"]
cwd = "/old/linux"
CONFIG

cd "${fixture_directory}"
/bin/bash "${mcp_script}" "${codex_executable}" > "${fixture_directory}/mcp.log" 2>&1
for app_name in wordcraft vectorcraft deckcraft; do
    grep -qx "\[craft-mcp\] ${app_name} configured and verified\." "${fixture_directory}/mcp.log"
    expected_args='["mcp"]'
    [[ "${app_name}" != 'vectorcraft' ]] || expected_args='["mcp", "--headless"]'
    "${codex_executable}" mcp get "${app_name}" --json |
        jq -e --arg command "${HOME}/.local/bin/${app_name}-cli" --argjson args "${expected_args}" \
            '.enabled and .transport.command == $command and .transport.args == $args and .transport.cwd == null' >/dev/null
done
grep -q '^model = "fixture-model"' "${CODEX_HOME}/config.toml"
grep -q '^# Unrelated comment and MCP server must survive migration\.$' "${CODEX_HOME}/config.toml"
grep -q '^fixture_key_unknown_to_codex = true$' "${CODEX_HOME}/config.toml"
"${codex_executable}" mcp get unrelated --json |
    jq -e '.transport.command == "/opt/fixture/unrelated" and .transport.env.SECRET == "private-fixture-value"' >/dev/null
if grep -q 'private-fixture-value' "${fixture_directory}/mcp.log"; then
    printf 'FAIL: MCP registration output contained a configuration secret\n' >&2
    exit 1
fi
cp "${CODEX_HOME}/config.toml" "${fixture_directory}/after-first-run.toml"
/bin/bash "${mcp_script}" "${codex_executable}" > "${fixture_directory}/mcp.log" 2>&1
[[ "$(grep -c 'already configured' "${fixture_directory}/mcp.log")" -eq 3 ]]
cmp "${CODEX_HOME}/config.toml" "${fixture_directory}/after-first-run.toml"
printf 'PASS: Codex repairs stale macOS/Linux paths, preserves unrelated settings, and skips identical entries\n'

export CODEX_HOME="${fixture_directory}/first-job-codex"
/bin/bash "${mcp_script}" "${codex_executable}" > "${fixture_directory}/mcp.log" 2>&1
[[ "$(grep -c 'configured and verified' "${fixture_directory}/mcp.log")" -eq 3 ]]
[[ -s "${CODEX_HOME}/config.toml" ]]
printf 'PASS: MCP registration handles a new Codex home and a container without a Codex client\n'

if ! claude_executable="$(type -P claude)"; then
    printf 'SKIP: real Claude Code MCP fixture needs a local Claude CLI\n'
    exit 0
fi
if ! command -v flock >/dev/null; then
    mkdir -p "${fixture_directory}/mock-bin"
    ln -s "$(type -P true)" "${fixture_directory}/mock-bin/flock"
    export PATH="${fixture_directory}/mock-bin:${PATH}"
fi

# The production helper also probes the BlueHive mount. Redirect its sole host
# credentials path before invoking it, so even the real CLI sees fixture data.
claude_mcp_script="${fixture_directory}/configure_claude_craft_mcp.sh"
sed 's|^host_credentials_file=/bluehive-home/\.claude/\.credentials\.json$|host_credentials_file="${TEST_CLAUDE_HOST_CREDENTIALS_FILE:?}"|' \
    "${repository_directory}/remote_vnc/configure_claude_craft_mcp.sh" > "${claude_mcp_script}"
grep -Fqx 'host_credentials_file="${TEST_CLAUDE_HOST_CREDENTIALS_FILE:?}"' "${claude_mcp_script}"
export TEST_CLAUDE_HOST_CREDENTIALS_FILE="${fixture_directory}/host-credentials.json"
ln -s "${claude_executable}" "${HOME}/.local/bin/claude"
export CLAUDE_CONFIG_DIR="${fixture_directory}/custom-claude"
mkdir -p "${CLAUDE_CONFIG_DIR}" "${fixture_directory}/project"
claude_config="${CLAUDE_CONFIG_DIR}/.claude.json"
cat > "${claude_config}" <<'CONFIG'
{
  "theme": "dark",
  "mcpServers": {
    "unrelated": {"type": "http", "url": "https://example.invalid/mcp", "headers": {"Authorization": "private-fixture-value"}},
    "vectorcraft": {"type": "stdio", "command": "/Applications/VectorCraft.app/Contents/MacOS/vectorcraft-cli", "args": ["mcp"]}
  },
  "projects": {"/existing": {"hasTrustDialogAccepted": true}}
}
CONFIG
cd "${fixture_directory}/project"
printf '{}\n' > .mcp.json
/bin/bash "${claude_mcp_script}" > "${fixture_directory}/claude-mcp.log"
[[ ! -e "${HOME}/.claude.json" && "$(cat .mcp.json)" == '{}' ]]
[[ ! -e "${CLAUDE_CONFIG_DIR}/.credentials.json" && ! -L "${CLAUDE_CONFIG_DIR}/.credentials.json" ]]
jq -e --arg bin "${HOME}/.local/bin" '
    .theme == "dark" and .projects["/existing"].hasTrustDialogAccepted and
    .mcpServers.unrelated.headers.Authorization == "private-fixture-value" and
    .mcpServers.wordcraft.command == ($bin + "/wordcraft-cli") and
    .mcpServers.vectorcraft.command == ($bin + "/vectorcraft-cli") and
    .mcpServers.vectorcraft.args == ["mcp", "--headless"] and
    .mcpServers.deckcraft.command == ($bin + "/deckcraft-cli")
' "${claude_config}" >/dev/null
"${HOME}/.local/bin/claude" mcp get deckcraft > "${fixture_directory}/claude-readback.log"
grep -q 'Scope: User config' "${fixture_directory}/claude-readback.log"
grep -Fq "Command: ${HOME}/.local/bin/deckcraft-cli" "${fixture_directory}/claude-readback.log"
cp "${claude_config}" "${fixture_directory}/first-claude-config.json"
/bin/bash "${claude_mcp_script}" > "${fixture_directory}/claude-mcp.log"
grep -q 'already configured' "${fixture_directory}/claude-mcp.log"
cmp "${claude_config}" "${fixture_directory}/first-claude-config.json"
printf 'PASS: Claude reads the user-scope Craft servers from its custom directory and preserves unrelated settings\n'

# Check links and file type without inspecting credential contents.
printf '{}\n' > "${TEST_CLAUDE_HOST_CREDENTIALS_FILE}"
/bin/bash "${claude_mcp_script}" > "${fixture_directory}/claude-mcp.log"
[[ "$(readlink "${CLAUDE_CONFIG_DIR}/.credentials.json")" == "${TEST_CLAUDE_HOST_CREDENTIALS_FILE}" ]]
/bin/bash "${claude_mcp_script}" > "${fixture_directory}/claude-mcp.log"
[[ "$(readlink "${CLAUDE_CONFIG_DIR}/.credentials.json")" == "${TEST_CLAUDE_HOST_CREDENTIALS_FILE}" ]]
rm "${CLAUDE_CONFIG_DIR}/.credentials.json"
: > "${CLAUDE_CONFIG_DIR}/.credentials.json"
/bin/bash "${claude_mcp_script}" > "${fixture_directory}/claude-mcp.log"
[[ -f "${CLAUDE_CONFIG_DIR}/.credentials.json" && ! -L "${CLAUDE_CONFIG_DIR}/.credentials.json" ]]
unset CLAUDE_CONFIG_DIR
/bin/bash "${claude_mcp_script}" > "${fixture_directory}/claude-mcp.log"
[[ "$(readlink "${HOME}/.claude/.credentials.json")" == "${TEST_CLAUDE_HOST_CREDENTIALS_FILE}" ]]
printf 'PASS: credentials link is idempotent, supports both directory modes, and preserves an existing login\n'
