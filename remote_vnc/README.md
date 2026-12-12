# Remote VNC and mutable environment bundle

`remote_vnc.sh` copies this directory to a SHA-256-named release under
`$REMOTE_SHARED_ROOT/remote-vnc/releases/`. Release files are read-only after
their checksums pass.

The Mac launcher holds `users/$USER/state/launch.lock` while checking,
replacing, and waiting for a job. A concurrent launch fails with a retry message.
Each allocation also holds `state/allocation.lock` until its services stop,
including jobs submitted directly with `sbatch`. This prevents two jobs from
changing the same desktop files, OpenCodex state, or app-server sockets.

`configure_desktop.sh` installs a pinned WhiteSur light theme in the user's
persistent home and applies a versioned XFCE profile without replacing panel
plugins or launchers. `bluehive-aurora.svg` is the bundled 2560x1440 background.
The profile keeps later user edits until its version changes, and supports a
manual `apply --force` refresh.

The VNC Slurm job caches a private desktop SIF under
`users/$USER/images/ubuntu-vnc-xfce-g3_24.04-craft-<recipe>.sif`. Its image
test checks the three Craft GUI/CLI pairs and desktop entries, Codex, Claude
Code, Notion Desktop, ChatGPT Desktop, and the VNC tools. The preferred input for a new build is:

```text
/scratch/snormanh_lab/shared/remote-vnc/images/ubuntu-vnc-xfce-g3_24.04.sif
```

If that base fails validation, `build_vnc_image.sh` uses the pinned amd64 OCI
image. The default launch prepares or reuses a named writable sandbox under
`users/$USER/environments/`. Existing generations receive new applications
through the same job-start update used by freshly built desktops.

`update_craft_apps.sh` selects the latest stable Linux x86_64 tarball from
each `storytold` project and checks the GitHub asset SHA-256, CLI version and
GUI libraries before switching the active release. The image installs system
launchers in `/usr/local/bin`. Each job exposes the selected GUI and CLI
through `~/.local/bin` and installs the XFCE menu entries in the user's data
directory. The update log is `~/.local/state/remote-vnc/craft-update.log`.
`update_claude_code.sh` checks Anthropic's `latest` channel and verifies the
Linux executable against the release manifest.

`install_notion_desktop.sh user` checks the signed `com.notion.app.desktop.notion`
package from Notion's official Linux repository. It reuses a matching home
cache or image copy and uses the official package's native executable in the
VNC container. The stable user launcher is `~/.local/bin/notion`; the installer
adds the Notion entry to the XFCE Applications menu. Each job checks Notion in
parallel with the other desktop applications. Its startup log is
`state/jobs/<job-id>/notion-update.log` under the private user service directory.
Both job modes use the profile at `environments/<name>/home/.config/Notion` in
the private user service directory. Immutable jobs bind it into their job home
and reuse the installation cache under `state/immutable-notion/`. The older
unscoped `state/immutable-notion/.config/Notion` stays available for recovery.
Launch Notion
from the desktop and complete sign-in through the browser. At desktop startup,
the profile registers the official Notion login callback and selects an installed
browser if HTTP or HTTPS inherits ChatGPT as its handler. Existing browser
preferences take precedence. To repeat the check in an existing XFCE session,
run `remote-vnc-desktop-profile repair-web-handlers` with the current profile script.

The image installs ChatGPT Desktop from OpenAI's signed Linux APT repository.
The ChatGPT shortcut is available on the XFCE desktop in both job modes.
Sign in with the ChatGPT account that owns your existing subscription.

Codex and Claude Code register `wordcraft-cli mcp`, `vectorcraft-cli mcp
--headless`, and `deckcraft-cli mcp` in the container user's configuration.
The container reuses an available BlueHive Claude login through the host home
mount when the container has no separate login. Existing mutable generations
also check for the two X11 keyboard libraries used by the Craft GUIs and
install missing libraries in place.

`prepare_environment.sh` creates versioned sandbox generations and calls
`provision_environment.sh` with fakeroot. The recipe installs the package list,
Fish, OpenCodex, Codex CLI, CUDA 12.5 development tools, Chrome, ChatGPT, uv,
pixi, bubblewrap, Noto CJK fonts, and MATLAB R2025b with the products in
`matlab-products.txt`. Provisioning verifies that the completed environment has
at least one Chinese-capable font and that MATLAB's splash library has no
unresolved dependencies. A validated `current` symlink activates the generation.
Existing environments remain mutable through `bh-env admin`.

When the host has GitHub CLI authentication, container Git reuses the host's
`gh` executable and `/bluehive-home/.config/gh` through a credential helper.
The generated global configuration includes the existing container and host
Git settings, then selects host authentication for GitHub and Gist. No second
login or token copy is needed.

`start_opencodex.sh` copies missing host OpenCodex/Codex settings, credentials,
personal skills, plugins, memories, and imported skill sources into the private
persistent container home on its first launch. It then creates a job-scoped
Apptainer service instance. `update_ai_tools.sh` checks both release channels
and installs updates in the persistent home before either AI service starts.
`opencodex_supervisor.sh` owns `ocx start` inside that instance; the Codex daemon
also runs independently. Host and container SSH wrappers route service commands
into that instance so they share its PID namespace. `environment_common.sh` keeps
OpenCodex configuration and app-server sockets private, but mounts the host
Codex session directories, indexes, attachments, artifacts, and writer locks
into every container and points `CODEX_SQLITE_HOME` to the host `.codex` state.
The host is therefore the canonical live session store. The VNC job is reported
ready only after the instance, both services, and the host-session mounts pass
their health and cgroup checks. The SSH container reads `SERVICE_TMP_DIRECTORY`
from the job's service state and binds the same node-local `/tmp` as the service
instance so `codex app-server proxy` can reach the daemon's Unix socket;
the client launcher verifies that socket from an SSH session.
After startup, the daemon monitor checks the PID file and Slurm cgroup without
opening repeated RPC connections. A busy daemon can time out an RPC status
query while its process is still running. After two missing checks it restarts
the Codex app server with bounded retry delays; replacement PIDs refresh the
service state. Neither AI service nor its supervisor exiting ends VNC/SSH.
The job starts `opencodex_supervisor.sh` as an independent service process. It
owns the OpenCodex lifecycle, writes `supervisor.log` and `supervisor.env`, and
restarts an unexpected exit with bounded exponential backoff. `ocx stop` pauses
the desired state, while `ocx restart` and `ocx update` coordinate with the
supervisor so maintenance does not race an automatic restart.

`start_opencodex.sh` runs that supervisor as the foreground process of its own
`apptainer exec` session and keeps the session for the job's lifetime, which is
also how the Codex app-server launcher works. The service instance runs with
`--fakeroot`, and the `faked` daemon behind `FAKEROOTKEY` lives only as long as
the session that started it. A process detached from its session keeps
`LD_PRELOAD=libfakeroot.so` bound to a dead daemon, so the next call that needs
it blocks in `semop()` forever: a `nohup`-style supervisor produced an empty
`opencodex.log` and never started the proxy. Anything long-lived inside the
instance therefore needs a session that outlives it.

The Codex app-server daemon detaches by design, so it runs without that
fakeroot preload instead. Its persistent home holds the control socket symlink
and PID records; the socket target lives in the job's node-local service `/tmp`.
Both the old `app-server.pid` and newer `daemon.pid` layouts are supported.
The PID records can name processes from a container that died with
its allocation. Startup and recovery check both the recorded PID and the live
socket owner. A verified job-owned server is adopted even when its PID record
is stale; records are cleared only when no process owns the socket. Otherwise
the daemon reports
"control socket is already in use" or "failed to read start time". The daemon
opens its SQLite state on shared storage before it binds the socket, which can
outlast one `daemon restart` readiness wait, so startup retries the restart for
up to 240 seconds before it reports failure. Codex may link its control socket
to the instance's private `/tmp`; readiness checks the socket and its owning
process inside that instance, while the host removes stale links before a new
allocation starts.
The service instance omits the recursive `/host` mount and binds its private
`/tmp` from a job-owned directory on the compute node. Codex daemon launches
also make the container root mount private in a child mount namespace before
starting the process, allowing its bubblewrap sandbox to bind the rootfs.
The VNC desktop and normal SSH container retain `/host`; the host-shell bridge
uses the container SSH client when it runs inside the service instance.
Projects under the separately bound `/scratch`, `/gpfs`, and home paths remain
available to the app server, while `/host/...` paths are absent there.

Initial OpenCodex startup allows up to 600 seconds for the first model and
Codex state synchronization. The outer VNC launchers include this window before
they report a startup failure; later unexpected exits use the supervisor's
bounded restart backoff.

`ocx stop`, `ocx start`, `ocx restart`, `ocx update`, `codex update`, and
`codex app-server daemon restart` work from `blhc3`. The update commands use
the same checks as startup; `ocx update` stops the supervisor-managed process,
updates the package, and starts it again before returning.
OpenCodex installs under `~/.local/share/remote-vnc/npm`; Codex keeps its
`~/.codex/packages/standalone/current` layout. Checks and installs have bounded
timeouts and a shared update lock. Failed updates abort initial startup and
record their error in `~/.local/state/remote-vnc/ai-tools-update.log`. Updates
run only for a new allocation or an explicit update command, not on reconnect.
For mutable environments, `remote_vnc_job_sshd.sh` starts the public SSH server
inside the read-only sandbox. `blhc3` therefore opens Fish directly in the
container, while SFTP, VNC forwarding, and OpenCodex forwarding use the same
Slurm-bound connection. SSH allows local forwarding to `127.0.0.1` on the
compute node and remote forwarding that explicitly listens on `127.0.0.1`
there. OpenCodex Home uses the latter for Remote Link. Loopback is shared
by processes on the node, so forwarded services still need authentication.
New allocations use these options. Reconnecting to an existing allocation
keeps its original SSH startup arguments.

`bluehive-host-shell` returns to the allocation host,
keeping the current absolute directory when accessible there. Otherwise it
tries the host path corresponding to the container home, `/bluehive-home`, or
`/host`, then falls back to the host home. This applies to interactive shells
and one-shot commands.

`environment_common.sh` binds the host's `~/.ssh` into normal, service, and
admin containers so SSH uses the same keys, config, and known hosts. The private
loopback bridge stores its key and known hosts under the persistent container
home's `.local/state/remote-vnc/host-shell/$SLURM_JOB_ID/`, keeping its records
separate from the host's SSH state. Container runtime variables and the SSH
entry script set Git's `url.git@github.com:.pushInsteadOf=https://github.com/`
rule so HTTPS GitHub remotes push with SSH without changing their stored URLs,
fetch transport, or the user's Git configuration files.
The SSH server uses a fixed `44000-44999` port derived from the remote username
and stored in the local managed profile; it fails clearly if that port is
occupied on the assigned node instead of silently selecting a different port.
Its external host key is generated once under
`users/$USER/state/remote-ssh/`, protected by a file lock, and reused by later
jobs. The launcher validates the private/public pair before submission, and the
job validates it again before starting `sshd`. The separate host-shell key
remains job-specific because it protects only the container-to-host loopback.
The container commands `bh-env`, `bh-admin`, and `sbatch` proxy short host-side
operations through that private backchannel. The Mac-side launcher verifies the
container identity, interactive PTY, host backchannel, fakeroot admin command,
SFTP, VNC, and `http://127.0.0.1:10102` before reporting success. A private
job-specific `/etc/group` view omits the unmapped `tty` group, allowing the
non-root OpenSSH monitor to assign container PTYs to the user's mapped primary
group.

`remote_vnc_job_sshd.sh` also installs wrappers for Slurm executables, `slab`,
and `sq`. `host_command.sh` loads the host's `~/commands.sh` and executes each
command with its arguments and mapped working directory. Other public custom
commands and personal executables are placed after native container commands
in PATH. `bh-host --refresh` discovers newly added names; `bh-host COMMAND`
provides explicit access. Directory mappings cover the persistent home,
`/bluehive-home`, `/host`, and shared `/gpfs` and `/scratch` mounts. Read-only
scheduler queries also work from container-only directories; file operations
require a shared working directory. Fish's `act` helper activates the local
virtual environment. The same bridge environment is available to container
SSH, fresh `bh-env` shells, VNC terminals, and the AI service instance.

The VNC launcher defaults to an initial `2560x1440`, accepts a validated
geometry from the Mac launcher, and records it in both job and connection
state. The macOS TigerVNC launcher requests the current full-screen viewport
through remote resize and disables JPEG so text remains lossless instead of
scaling a larger, lossy framebuffer. The server remaps incoming `Alt_L` to
`Super_L` because TigerVNC sends the Mac left Command key as `Alt_L`; the right
Command key already arrives as `Super_L`. It explicitly checks the clipboard,
desktop-resize, key-remap, and blacklist parameters after startup. RFB remains
loopback-only with `VncAuth`, so macOS Screen Sharing reaches it through the
managed SSH tunnel.

`configure_desktop.sh` owns the persistent XFCE profile and registers Super-key
application shortcuts. `macos_shortcut.sh` uses the focused window class to
translate those actions: XFCE Terminal receives its Control+Shift variants,
while regular GUI applications receive Control variants. This preserves shell
Control+C, Control+Z, and Control+S semantics. `xdotool` is part of newly built
mutable environments; an existing mutable generation needs it installed once
before the profile reports `MACOS_SHORTCUTS=READY`.

`bh-env.sh` provides interactive shells, command execution, Slurm submission,
checkpoints, restore, and clean rebuilds. `bh-env sbatch` copies the original
`#SBATCH` directives and starts the whole Bash script inside the sandbox. VNC
environment terminals and interactive `bh-env` shells default to Fish; host
terminal and batch execution remain Bash-based. VNC terminal and MATLAB
launchers enter the current generation through the allocation's private SSH
service, allowing a running desktop to use software installed after its initial
Apptainer mount was created. From the direct container SSH shell, `bh-env shell`
or `bh-env exec -- COMMAND` also starts a fresh mount. Restart the VNC job when
all long-running container namespaces should reload a changed rootfs.

Passwords, SSH keys, logs, environments, checkpoints, and job state remain
under the same private user directory with mode `0700`. The persistent external
SSH private host key uses mode `0600`.

The canonical shared image SHA-256 is recorded in
`ubuntu-vnc-xfce-g3_24.04.sha256`. The definition pins the Linux amd64 OCI
manifest rather than using a mutable Docker tag.
