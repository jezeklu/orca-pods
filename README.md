# orca-pods

[![release](https://github.com/jezeklu/orca-pods/actions/workflows/release.yml/badge.svg)](https://github.com/jezeklu/orca-pods/actions/workflows/release.yml)
[![client image](https://img.shields.io/docker/image-size/jezeklu/orca-pods/client-latest?label=client%20image)](https://hub.docker.com/r/jezeklu/orca-pods/tags?name=client-latest)
[![server image](https://img.shields.io/docker/image-size/jezeklu/orca-pods/server-latest?label=server%20image)](https://hub.docker.com/r/jezeklu/orca-pods/tags?name=server-latest)
[![Podman](https://img.shields.io/badge/podman-rootless%2C%205.0%2B-892CA0?logo=podman&logoColor=white)](https://podman.io)
[![Tailscale](https://img.shields.io/badge/network-Tailscale-242424?logo=tailscale&logoColor=white)](https://tailscale.com)
[![Linux](https://img.shields.io/badge/platform-Linux-FCC624?logo=linux&logoColor=black)](#requirements)
[![release](https://img.shields.io/github/v/release/jezeklu/orca-pods?label=release)](https://github.com/jezeklu/orca-pods/releases/latest)
[![License: AGPL-3.0-or-later](https://img.shields.io/badge/license-AGPL--3.0--or--later-blue)](LICENSE)

Isolated Orca ADE pods: GUI client and headless server in hardened containers, connected over Tailscale.

> [!WARNING]
> orca-pods is in early development and not backward compatible yet. Folder layout, settings and commands can change between releases. Read the release notes before you update.

Two roles, one standalone script each:

- **`op-client`:** a separate Orca instance in a rootless container that talks to the server only over Tailscale. It shares no state with the host or with a native Orca installation.
- **`op-server`:** a headless Orca in a rootless container with your projects, coding agents and Tailscale. The host passes in only what you choose and never executes anything the container wrote. The image is built for Node.js projects, other languages come through mise, see [Node and other runtimes](#node-and-other-runtimes).

The server is the core and works on its own: an Orca on the same machine connects to it on `127.0.0.1:6769`. The client is only needed to reach a server over Tailscale. It keeps that Orca, its terminals and its Tailscale in a container too, so the tailnet connection leads nowhere else on the desktop.

> orca-pods is an independent project. It is not affiliated with or endorsed by the Orca authors and does not redistribute Orca: both roles download official releases and verify their checksums.

```text
Host
├── Orca desktop ── local client → 127.0.0.1:6769 ──┐
├── $PODS_SECRETS_DIR (read-only) ──────────────────┤
└── ~/.local/share/orca-pods/server                 │
      ├── home (projects, agent logins)             │
      └── state (tailscaled)                        │
                                                    ▼
Rootless network namespace + firewall ── orca-pods-server container
                                           ├── orca-ide serve :6768
                                           ├── tailscaled ── tailnet ── remote client, phone
                                           └── outbound TCP 443 and UDP only, no LAN, no host,
                                               only the internal targets you list in PODS_ALLOW
```

## Why

Coding agents run as your user and try hard to finish the task they were given. orca-pods puts them, together with the projects, into a container whose limits do not depend on the settings, hooks or `AGENTS.md` of each agent harness, which differ from agent to agent.

- **Files:** agents see the projects and the container home, nothing else of the machine that runs them, such as documents, photos or `~/.ssh`. The container user is not your host user either, see [What the containers get from the host](#what-the-containers-get-from-the-host).
- **Secrets:** tokens and variables live in one read-only folder outside the repositories, easy to back up and never in git.
- **No way out for a task:** no Docker or Podman socket of the host, no KVM for VMs, no host credentials. An agent looking for a way to deploy has nothing to escalate with.
- **Containers for tests:** with `PODS_CONTAINERS=1`, Podman, Docker Compose and testcontainers work as in normal development, rootless inside the rootless server, so they lead no further than the server itself.
- **Network:** a firewall outside the container's reach blocks the LAN, the VPN and the host, so agents cannot reach production or internal services you did not list.

### Compared with

A short overview from the documentation of each project, as of December 2026:

| | orca-pods | [isx (incus-spawn)](https://github.com/Sanne/incus-spawn) | [Docker Sandboxes](https://docs.docker.com/ai/sandboxes/) | [Claude Code sandbox](https://code.claude.com/docs/en/sandboxing) | [Dev containers](https://containers.dev) |
|---|---|---|---|---|---|
| Boundary | Rootless Podman container | Incus system container, or a KVM VM | microVM | bubblewrap or Seatbelt around shell commands, off by default. File tools, hooks and MCP servers run outside | Docker container defined by `devcontainer.json` in the repository |
| Network | Host always blocked. LAN and VPN blocked except the `name:port` pairs you list, any address included. Outbound TCP 443 and UDP | Full internet by default, optionally proxy only or no network | Per-domain policy in a proxy on the host | Domain allowlist in a proxy on the host, empty at start | Open by default. The [reference container of Claude Code](https://code.claude.com/docs/en/devcontainer) adds a firewall inside the container |
| Credentials | Read-only folder, agents can read them [ℹ️](#credentials-gap) | Stay on the host, a proxy adds them to outgoing requests | Stay in the host keychain, a proxy adds them to outgoing requests | Readable unless listed, `~/.ssh` included. Listed ones can be masked by the proxy | What you mount or pass in |
| Containers inside | Rootless Podman, opt-in | Yes, full system | Own Docker daemon per sandbox | None, `docker` has to run outside the sandbox | Docker in Docker needs `privileged`, the alternative is the Docker socket of the host |
| Projects | Live in the container, leave through git | Leave through git remotes, the host fetches commits | Mounted read-write by default, or cloned | On the host, written directly | Folder of the host mounted read-write |
| Made for | Orca, local and remote over Tailscale | CLI agents | CLI agents | Claude Code | Any agent, in an editor with dev container support |

The main trade-off: isx and Docker Sandboxes keep credentials out of reach of the agent, orca-pods does not yet. In return orca-pods blocks the host for everything in the container, and the LAN and the VPN except the targets you list, and needs nothing but rootless Podman from the distribution. The Claude Code sandbox is the kind of harness setting orca-pods does not want to depend on: it covers one agent, and only what you configure. Dev containers can come close to orca-pods, but their limits live in each repository, where anyone with write access, an agent included, can change them for the next rebuild.

<a id="credentials-gap"></a>ℹ️ Credentials are a known gap. Agents can read every token in the secrets folder and send it out, see [Server security boundary](#server-security-boundary). A proxy like the one of isx or Docker Sandboxes may come later.

Cloud sandboxes such as [E2B](https://e2b.dev) or [Daytona](https://www.daytona.io) run code that an application sends them through an SDK, not a workspace you work in.

## Contents

- [Why](#why), [compared with](#compared-with)
- [Quick start](#quick-start)
- [Requirements](#requirements)
- [What the containers get from the host](#what-the-containers-get-from-the-host)
- [Client](#client): [first run](#first-run), [daily use](#daily-use), [security boundary](#client-security-boundary)
- [Tailscale policy](#tailscale-policy)
- [Server](#server): [configuration](#configuration), [install](#what-install-touches), [projects](#projects), [coding agents](#coding-agents), [skills](#skills), [Git and GitHub](#git-and-github), [internal services](#internal-services), [containers inside](#containers-inside-the-server), [updates](#updates), [security boundary](#server-security-boundary)
- [Development](#development), [Tests](#tests), [CI/CD](#cicd)
- [Contributing and security](#contributing-and-security), [License](#license)

## Quick start

Apply the [Tailscale policy](#tailscale-policy) first, then pick a role. `packages` prints the install command for your distribution, `doctor` checks the host.

Server, on the machine that keeps your projects. Settings must be in place **before** `op-server install`: the defaults work without a settings file, anything else such as your own secrets folder or optional tools goes into `~/.config/orca-pods/server.env` first, see [Configuration](#configuration).

```bash
curl -fsSL -o ~/.local/bin/op-server https://github.com/jezeklu/orca-pods/releases/latest/download/op-server
chmod +x ~/.local/bin/op-server
op-server packages      # install what it prints, then
op-server doctor
# optional, before install: settings, see Configuration
#   mkdir -p ~/.config/orca-pods
#   curl -fsSL -o ~/.config/orca-pods/server.env https://raw.githubusercontent.com/jezeklu/orca-pods/main/server.env.example
#   then edit PODS_SECRETS_DIR, PODS_TOOLS, …
op-server install       # image, Orca, start at boot
op-server login         # Tailscale
op-server pair          # pairing codes for the client
```

Client, on a desktop with Wayland:

```bash
curl -fsSL -o ~/.local/bin/op-client https://github.com/jezeklu/orca-pods/releases/latest/download/op-client
chmod +x ~/.local/bin/op-client
op-client packages     # install what it prints, then
op-client install      # settings, the vault and Orca, asks for a new vault password
op-client              # start Orca
```

To keep the vault elsewhere than `~/.local/share/orca-pods/client-vault`, set `PODS_VAULT_BASE` in `~/.config/orca-pods/client.env` before `install`, see [First run](#first-run).

## Requirements

Supported hosts are Arch, Fedora, Debian 13 and Ubuntu 26.04 with rootless Podman 5.0 or newer. The client also needs Wayland. Ubuntu 24.04 ships Podman 4.9 and is not supported.

Both roles run `podman`, `pasta`, `nft`, `setfacl`, `ip`, `curl` and `ssh-keygen` on the host, the client also `gocryptfs`, the server also `git` and systemd. `op-client packages` and `op-server packages` print the install command for your distribution, `doctor` checks that everything is in place. Nothing is installed outside the package manager and nothing needs root at runtime.

## What the containers get from the host

This is the whole interface between the host and each container. Nothing else from the host is visible inside: not your home directory, `~/.ssh`, the GPG agent, the Docker or Podman socket, or any credentials. The isolation tests check this.

**Server**

| In the container | From the host | Mode |
|---|---|---|
| `/home/dev` | `~/.local/share/orca-pods/<instance>/home`: projects, agent logins, Orca, skills, runtimes | Read-write, belongs to the container only |
| `/state` | `~/.local/share/orca-pods/<instance>/state`: Tailscale state | Read-write, belongs to the container only |
| `/secrets` | `$PODS_SECRETS_DIR`: tokens for GitHub and other git hosts, variables and certificate authorities for internal services | Read-only, `noexec,nosuid,nodev` |
| `/etc/machine-id`, `/var/lib/dbus/machine-id` | `~/.local/share/orca-pods/<instance>/machine-id`, a random id the script creates | Read-only |
| `/dev/net/tun` | The TUN device, for Tailscale | Device |
| Port 6768 | Published only on `127.0.0.1:6769` of the host | Network |
| Ports of `PODS_PUBLISH` | Each published on the same port of `127.0.0.1` of the host | Network |
| Internal targets | Only with `PODS_ALLOW`: the listed `name:port` pairs, each name looked up on the host at start and after network changes and added to `/etc/hosts` | Network, a deliberate hole into the LAN or the VPN |

**Client**

| In the container | From the host | Mode |
|---|---|---|
| `/home/dev` | `$PODS_VAULT_BASE/vault-open/home`: the unlocked gocryptfs vault | Read-write |
| `/state` | `$PODS_VAULT_BASE/vault-open/state`: Tailscale state in the vault | Read-write |
| `/etc/machine-id`, `/var/lib/dbus/machine-id` | `$PODS_VAULT_BASE/vault-open/machine-id`, a random id the script creates in the vault | Read-only |
| `/opt/orca` | The current Orca release in `~/.local/share/orca-pods/client/orca`, which only a short update container writes | Read-only |
| `/wayland/wayland-0` | The Wayland socket of your session, with an ACL for the container user only | Read-write, a deliberate hole: the clipboard is shared |
| `/pulse/native` | Only with `PODS_AUDIO=1`: the pipewire-pulse socket of your session, with an ACL for the container user only | Read-write, a deliberate hole: microphone and speakers |
| `/dev/net/tun` | The TUN device, for Tailscale | Device |
| Environment | Only `XDG_RUNTIME_DIR=/tmp` and `WAYLAND_DISPLAY`, with `PODS_AUDIO=1` also `PULSE_SERVER` | |

**Both**

- The root file system is read-only, `/tmp` and `/run` are tmpfs.
- No capabilities except `NET_ADMIN` for Tailscale, and `no-new-privileges`. A server with `PODS_CONTAINERS=1` differs, see [Containers inside the server](#containers-inside-the-server).
- User IDs are mapped into your subordinate range, so `dev` in the container is not your host user.
- The firewall in the rootless network namespace allows only outbound TCP 443 and UDP, never the LAN, the VPN or the host. Neither container starts without it. The only exception are the internal targets of a server with `PODS_ALLOW`, see [Internal services](#internal-services).

From your own home directory only these reach a container: the secrets folder on the server, the Wayland socket and, with `PODS_AUDIO=1`, the audio socket on the client. Everything else in the tables is data that belongs to the container. The git settings that `op-server install` copies become the container's own, see [Git and GitHub](#git-and-github).

## Client

### First run

Download `op-client` from the [latest release](https://github.com/jezeklu/orca-pods/releases/latest) into `~/.local/bin`, or build it from a checkout: `./build.sh` writes the standalone files `dist/op-client` and `dist/op-server`. Client settings live in `~/.config/orca-pods/client.env`, see `client.env.example`.

Audio is off by default, so Orca reports no microphone (`NotFoundError`). To use the microphone and speakers, set `PODS_AUDIO=1` in `client.env` and restart the client. It needs pipewire-pulse, which Fedora, Debian and Ubuntu desktops run by default, on Arch install `pipewire-pulse`. See [Client security boundary](#client-security-boundary) for what it exposes.

`op-client install` checks the requirements and creates `~/.config/orca-pods/client.env` with `PODS_VAULT_BASE="~/.local/share/orca-pods/client-vault"` unless the file exists. A missing vault is created in `$PODS_VAULT_BASE/vault`, with `vault-open` next to it as the mount point. It asks for the new password twice, once to create the vault and once to set it up. Store the password and the master key it prints safely, without them the data is lost. An existing vault is kept. Last, it installs the latest Orca.

`op-client uninstall` removes the images and Orca and keeps the settings and the vault, it prints where they are.

### Daily use

```bash
op-client            # pulls a new image, unlocks the vault, starts Orca, restores everything on exit
op-client login      # from a second terminal, first run only: Tailscale login
op-client logout     # from a second terminal: Tailscale logout, for example to switch accounts
op-client status     # Orca versions of the client and of the paired servers, the image of the client
op-client shell      # a shell in the vault while the client is closed
op-client cleanup    # only after a crash or kill -9
```

Keep the terminal open. Every start pulls the newest image and removes the old one, offline starts use the last image. Images, state and Orca live in `~/.local/share/orca-pods/client`, no container survives the exit.

The client has its own Orca, independent of any Orca installed on the host, so it can stay on the version the server runs. The first start installs the latest release. Later versions come only on request, with the client closed:

```bash
op-client orca-update            # the latest release
op-client orca-update 1.4.255    # a given version, also the way back
```

`op-client status` shows which version the client runs and which is the latest. While the client runs, it also asks every paired server for its Orca version over Tailscale and prints the command that matches the client to it. It also names the image, see [Updates](#updates). The pairings live in the vault, so a closed client cannot reach the servers: start it, or run `op-server status` on the server.

A short container behind the same firewall downloads the release, checks its SHA-512 and extracts it, the host never runs the AppImage. The current and the previous version stay on disk. Orca's own update prompt cannot apply inside the container, use `orca-update` instead.

The image is pulled at every start, so it always carries the latest security updates. The script itself changes only on request: the start and `op-client status` tell when a newer release exists, and `op-client self-update` installs it once its signature matches `~/.config/orca-pods/allowed_signers`, see [Release signing](#release-signing). `op-client version` prints the installed one.

The vault is mounted only inside Podman's user namespace, so ordinary host processes see `vault-open/` empty. To look into it, close the client and run `op-client shell`, or `op-client shell -- ls -la` for one command. It asks for the vault password every time and starts a short container with the vault at `/home/dev`, without a network, capabilities or a writable system. The vault is locked again when the shell ends. While the client runs, the shell refuses to start.

Back up `vault/` through `podman unshare`, its files belong to mapped UIDs:

```bash
podman unshare tar -C "$PODS_VAULT_BASE" -czf /path/to/backup.tgz vault
```

Restore with `podman unshare tar -C "$PODS_VAULT_BASE" -xzpf /path/to/backup.tgz` and recreate `vault-open`. Without `gocryptfs.conf` and the password or master key the data is lost. A lost password is recovered with `gocryptfs -masterkey`.

### Client security boundary

Protected:

- LAN, VPN and host services from anything in the container. The firewall lives in a network namespace the container cannot reach, and the client does not start without it.
- Host files: the container sees only the vault, a read-only Orca, the Wayland socket and, with `PODS_AUDIO=1`, the audio socket. No container process runs as the host user.
- The locked vault and its backups from reading without the password.
- Other tailnet devices: the client reaches only port 6768 on the server and refuses incoming connections.

Not protected:

- **Processes running as the host user.** While the client runs, the vault is unlocked. Its files belong to a mapped UID, so an ordinary read from your account fails, but a script that uses `podman exec` or `podman unshare` reaches the vault and the pairing token without a password. The container stops accidental reads, not a targeted attack from your own account; only a separate host account would. A closed client leaves only the encrypted vault. Revoke the token if in doubt.
- Root on the host and kernel vulnerabilities: a container is not a VM.
- Wayland: the clipboard is shared and the socket is a deliberate hole. `label=disable` turns SELinux off for the container.
- Audio with `PODS_AUDIO=1`: anything in the container, agents and the built-in browser included, can record the microphone and play sound while the client runs. The PulseAudio protocol can also load modules into the sound server of your session, which runs as your host user outside the firewall. Turn it on only when you need it.
- The Chromium sandbox is off (`--no-sandbox`), the container is the boundary for the built-in browser.
- Credentials in the profile are stored unencrypted and protected only by the vault, which stays unlocked while the client runs.
- Internet: TCP 443 and UDP are allowed, so data can leave. The firewall cannot tell public addresses routed through a VPN apart.
- Own addresses of the host, a public one included, are blocked as they were at start. An address the host gets later, for example a new one from DHCP, is reachable on 443 and UDP until the next start.

After `kill -9` of the script the client keeps running and the vault stays unlocked, run `op-client cleanup`.

The machine id in the vault lets Orca clear its own lock after a crash, also after an image change. A lock left by an older version of `op-client` makes Orca report that it holds the data root from another machine. Remove it once, with the client closed: `op-client shell -- rm /home/dev/.config/orca/orcad.lock`

## Tailscale policy

Paste `acl.hujson` into the Tailscale admin console before the first login. It replaces the default allow-all policy, no other rule with `*` may remain. Its tests reject a policy that breaks the isolation.

`login` keeps the account of the first login, the login survives restarts. To switch accounts, run `logout`, then `login` again: `op-client logout` with the client running, `op-server logout` with the server running, `-i NAME` for another instance. A new tailnet needs the policy from `acl.hujson` first. The old device may stay listed in the admin console of the old tailnet, remove it there. While the server is logged out, remote clients and phones cannot reach it, a local Orca on `127.0.0.1` keeps working, projects and pairings stay. When `login` reports that the device already exists, run `logout` first.

## Server

The host needs rootless Podman, `nft`, `acl`, `pasta`, `iproute2`, `curl`, `ssh-keygen`, `git` and systemd, `op-server packages` prints the command.

```bash
curl -fsSL -o ~/.local/bin/op-server https://github.com/jezeklu/orca-pods/releases/latest/download/op-server
chmod +x ~/.local/bin/op-server
op-server install      # image, Orca, start at boot, no root
op-server login        # Tailscale with tag:orca-server
op-server logout       # Tailscale logout, for example to switch accounts
op-server pair         # pairing codes for 127.0.0.1 and for the tailnet
op-server shell        # a shell as dev in the running server, or: op-server shell -- <command>
op-server put ~/x      # copy a file or folder of the host into /home/dev/projects
```

A local Orca on the same host pairs with the `127.0.0.1` code. Orca warns that the link points back to this device; turn on its option for an SSH tunnel, because the port is forwarded into the container in the same way. Remote clients and phones use the tailnet code.

`op-server status` lists the paired devices with their id, when they were last seen and how they connected: via the host port (the local Orca) or via Tailscale. Orca names every device `CLI <date>` and keeps no address or host name, so give each a name after pairing:

```sh
op-server rename-device 1a2b laptop  # id or its first characters, from status
op-server unpair 1a2b               # revoke it, its pairing code stops working
```

Both restart Orca for a moment, open terminals in the container keep running.

`op-server help` or `op-server` without arguments describes all commands, `op-client help` those of the client. `op-server uninstall` removes the service and the image of the instance. It keeps the settings, the data and the secrets folder for a new install, and prints the commands that delete them, leaving out a secrets folder another instance uses. When the distribution does not allow start at boot without `sudo`, `install` prints the `loginctl enable-linger` command.

### Configuration

Settings live in `~/.config/orca-pods/server.env`. To change any default, create the file **before** `install`:

```bash
mkdir -p ~/.config/orca-pods
curl -fsSL -o ~/.config/orca-pods/server.env https://raw.githubusercontent.com/jezeklu/orca-pods/main/server.env.example
```

Without the file, `install` creates it with `PODS_SECRETS_DIR` only. Later changes apply at the next start: `op-server restart`. For a change of `PODS_ALLOW` alone `op-server refresh` is enough and nothing restarts.

| Variable | Default | Meaning |
|---|---|---|
| `PODS_SECRETS_DIR` | `~/.local/share/orca-pods/secrets.d/<instance>` | The only host folder you choose for the container, mounted read-only at `/secrets`. It holds the [GitHub tokens](#git-and-github) and what [internal services](#internal-services) need. It must be an absolute path on a local file system with ACL support, not your home directory or above it, not inside `.ssh`, without `:` or `,`, and must not overlap the data of an instance or the secrets of another instance. `install` creates it and grants the container user read access. |
| `PODS_TOOLS` | empty | Optional tools installed into the container home at start, space-separated. Off by default. Supported: `agy` (Antigravity CLI) and `openspec` (OpenSpec CLI), see [Coding agents](#coding-agents). |
| `PODS_RUNTIMES` | empty | Runtimes next to the image Node, installed by mise at start, for example `node@24 python@3.13`. See [Node and other runtimes](#node-and-other-runtimes). |
| `PODS_PORT` | `6769` | Port on `127.0.0.1` for a local Orca. |
| `PODS_PUBLISH` | empty | More ports of the container on the same port of `127.0.0.1`, space-separated, for example `3000 5173`. See [Projects](#projects). |
| `PODS_MEMORY` | `10g` | Memory limit of the container. |
| `PODS_ALLOW` | empty | Internal services the container may reach in the LAN or the VPN, space-separated `name:port` or `address:port`, for example `git.internal.example:443`. Each entry opens the firewall for exactly that pair. See [Internal services](#internal-services). |
| `PODS_CONTAINERS` | empty | `1` runs rootless Podman and a Docker API inside the server. Needs more subordinate IDs on the host, see [Containers inside the server](#containers-inside-the-server). |
| `PODS_IMAGE` | `docker.io/jezeklu/orca-pods:server-latest` | Image to run, for forks. |
| `PODS_PULL` | `1` | `0` starts with the local image without pulling a new one. |
| `PODS_STORE` | `~/.local/share/orca-pods` | Where instance data lives, one subfolder per instance. |

**The secrets folder.** The server reads only these folders in `PODS_SECRETS_DIR`, under fixed names. `install`, and so `create`, creates them empty and says what goes in, and `status` counts what each holds:

| Folder | What goes in | Takes effect | See |
|---|---|---|---|
| `github/` | `<owner>.token`, a GitHub token per user or organization, `default.token` for `gh` | Right away | [Git and GitHub](#git-and-github) |
| `git/` | `<host>.token`, a token per other git host such as GitLab, optional `<host>.user` | Right away, the HTTPS rewrite of SSH remotes in the next shell | [Other git hosts](#git-and-github) |
| `env/` | `<NAME>`, a value that becomes the variable `NAME` in every shell and in Orca | In the next shell | [Internal services](#internal-services) |
| `ca/` | `*.pem` or `*.crt`, certificate authorities of internal services | At the next start | [Internal services](#internal-services) |

Each file holds the bare value, a token on one line or a PEM certificate. Anything else in the folder is ignored by the server but readable in the container.

Besides `PODS_SECRETS_DIR`, the container gets nothing from the host. `install` copies the git settings you pick, see [Git and GitHub](#git-and-github). Skills are not shared with the host, see [Skills](#skills) and [What the containers get from the host](#what-the-containers-get-from-the-host).

**Several instances.** Each instance has its own store, image, network namespace, firewall, secrets folder and systemd unit, for example one for personal and one for work projects. `create` writes the settings `~/.config/orca-pods/<instance>.env` with the first free port from 6769 up and its own secrets folder, then installs it. `-i <instance>` before a command picks the instance:

```bash
op-server create work       # settings, secrets folder, then install
op-server instances         # name, port, state, paired devices, data and secrets folder
op-server -i work status
op-server -i work pair
```

`doctor` checks every installed instance and fails when two of them use one port or an instance lost its settings.

`op-server rename-instance server work` renames an instance: it uninstalls it, moves its data and settings, and the secrets folder when it is the default one, then installs it again. Projects, Orca, pairings and the Tailscale login stay, the image is pulled again because Podman keeps absolute paths in its image store. Tailscale keeps the old name until `op-server -i work login`. Without `-i` the old name then fails, use the new one.

Without `-i` the instance is `server` with `server.env`, as long as it is installed or no instance is. Otherwise a command fails and names the installed instances, settings or data that `uninstall` left behind are no target. `status` without `-i` shows every installed instance. `PODS_CONFIG` still picks a settings file anywhere, together with `-i` it must name the same file. The names `client` and `secrets` are taken.

Each instance gets its own secrets folder, `~/.local/share/orca-pods/secrets.d/<instance>`, so it sees only its own tokens. Two instances may share one folder on purpose, `doctor` then warns. A folder inside the secrets of another instance or around them is refused, the container would see everything below its folder.

### What `install` touches

| Step | Where | Root |
|---|---|---|
| Check the tools, Podman version, subuid | Nothing written | No |
| Settings | `~/.config/orca-pods/server.env` | No |
| Instance data and image | `~/.local/share/orca-pods/<instance>/` | No |
| Secrets | `$PODS_SECRETS_DIR` with an ACL for the container user | No |
| Orca | Latest release, downloaded once into `~/.cache/orca-pods/orca` and extracted into `/home/dev/.local/share/orca-server` | No |
| Start at boot | `~/.config/systemd/user/orca-pods-<instance>.service`, linger | No |
| Pull the images at boot, one for all instances | `~/.config/systemd/user/pull-orca-pods.service` | No |
| Follow network changes, only with `PODS_ALLOW` | `~/.config/systemd/user/refresh-orca-pods-<instance>.service` | No |
| Git settings | The sections of your git config you confirm, into `/home/dev/.gitconfig` in the container | No |

Nothing goes into `/usr` or `/etc`.

### Projects

Projects live only in the container, in `/home/dev/projects`. The desktop app clones only to the local machine, but the Orca CLI on the host clones straight onto the server. First find the id of the paired server:

```bash
orca environment list
# f194d602-…  orca-pods-server on myhost  ws://127.0.0.1:6769
```

Then clone with that id as `runtime:<id>`. The clone runs in the container with its git and token, and the project shows up under the server in Orca:

```bash
orca project setup-clone --project github:<owner>/<repo> \
  --host runtime:<environment id> \
  --url https://github.com/<owner>/<repo>.git \
  --destination /home/dev/projects
```

`orca host list` shows every target Orca can clone to, including the server. Use HTTPS URLs, SSH remotes are rewritten to HTTPS in the container anyway. Install dependencies from a terminal of that project in Orca, which runs in the container.

**Copy files from the host.** `op-server put` copies a file or folder of the host into the running server. tar unpacks it in the container as `dev`, so `dev` owns the copy and the host never writes into the home of the container. The target folder is relative to `/home/dev`, `projects` by default, and is created when missing. A name that is already there is refused, nothing is replaced or deleted. `--exclude` takes a tar pattern and can repeat:

```sh
op-server put --exclude node_modules --exclude .next ~/work/my-app  # /home/dev/projects/my-app
op-server -i work put ./.env.local projects/my-app                   # a file into an existing project
```

**Dev servers in the browser of the host.** `PODS_PUBLISH="3000 5173"` publishes these ports of the container on the same ports of `127.0.0.1` of the host, never on another address. The server in the container must listen on `0.0.0.0`, not on `127.0.0.1`, for example `next dev -H 0.0.0.0` or `vite --host 0.0.0.0`. Any process of any user on the host can open these ports, as with every port on `127.0.0.1`.

### Coding agents

Each agent logs in separately inside the container:

| Agent | Configuration in the container |
|---|---|
| Claude Code | `/home/dev/.claude`, `/home/dev/.claude.json` |
| Codex | `/home/dev/.codex` |
| OpenCode | `/home/dev/.config/opencode`, `/home/dev/.local/share/opencode` |
| Antigravity CLI (`agy`) | `/home/dev/.gemini` |

Claude Code, Codex and OpenCode come with the image. `agy` is not on npm and updates itself, so it is optional: set `PODS_TOOLS="agy"` and it is installed at the next start into `/home/dev/.local/bin/agy`, inside the container only. The installer comes from Google and checks a SHA-512 from the same server, which guards against broken downloads, not against a compromised source.

`PODS_TOOLS="openspec"` installs the [OpenSpec](https://github.com/Fission-AI/OpenSpec) CLI from npm into `/home/dev/.local`, `op-server update` updates it. Its skills and commands belong to the project: `openspec init` writes them into the repository, so they arrive with the clone.

### Skills

Skills live in the container home, `/home/dev/.agents/skills` and the folders of each agent, and nothing comes from the host. The server installs the Orca skills `orca-cli` and `orchestration` from its own Orca, so they match its version, and updates them after each `orca-update`. A skill you remove stays removed, a copy you changed is never replaced. Add more with `orca skills install --skill <name>` in a container terminal, `orca skills list` shows what this Orca ships.

### Git and GitHub

Git and `gh` in the container pick a token by the repository owner from `$PODS_SECRETS_DIR/github/<owner>.token`, owner in lowercase. `gh` takes the owner from `--repo`, the argument of `gh repo` or a `repos/<owner>/<repo>` path of `gh api`, then from `origin`. `gh` falls back to `default.token` when the owner is unknown, has no token or is on another host, git never does. Commits are unsigned and SSH remotes are rewritten to HTTPS.

**Git settings.** Your git config is not mounted into the server. `op-server install` asks section by section which settings of your global git config (`~/.gitconfig` and `~/.config/git/config`, includes are not followed) to copy into `/home/dev/.gitconfig` in the container:

```text
[alias]
  co = checkout
  st = status -sb
Copy this section? [y]es, [n]o, [q]uit and write:
```

`y` copies the section, `n` skips it, `q` stops and writes only the sections confirmed so far. A copied key replaces its values in the container, nothing else there changes. When `user.name` or `user.email` is still missing afterwards, `install` asks for them.

Never offered, because they would override the token helper, the HTTPS rewrite or the unsigned commits of the server, or carry paths, programs or tokens of the host: `credential`, `include`, `includeIf`, `url`, `http`, `gpg`, `sendemail`, `commit.gpgsign`, `tag.gpgsign`, `user.signingkey`, `core.sshCommand` and `core.hooksPath`. `install` lists the ones it skipped.

Once the server has a name and an email, `install` shows them and asks `Reconfigure git in the server? [y/N]`, the default keeps everything. Run `op-server install` again to copy more. The questions need a terminal: without one `install` asks nothing and only warns when the name or email is missing. `status` and `doctor` warn as long as git in the server cannot commit. Inside the container `git config --global` changes the same file, the copy is the container's own from then on.

Create one fine-grained token per owner at **Settings → Developer settings → Personal access tokens → Fine-grained tokens**:

| Field | Value |
|---|---|
| Resource owner | The user or organization |
| Expiration | 90 days |
| Repository access | Only select repositories |
| Contents, Pull requests, Issues | Read and write |
| Actions, Commit statuses | Read-only |
| Workflows | **No access** |

Without `Workflows` nothing in the container can change `.github/workflows`, so an agent cannot run new code in CI with the repository secrets. `Contents: write` still allows pushing tags: if a tag triggers a release, treat releases as untrusted until you have checked them.

Save the value without the shell history:

```bash
. ~/.config/orca-pods/server.env
mkdir -p "$PODS_SECRETS_DIR/github"
nano "$PODS_SECRETS_DIR/github/<owner>.token"
```

A renewed token goes into the same file, no restart needed.

**Access to the secrets folder.** `install` creates the folder with mode `700`, so only you can enter it on the host. Each start grants the container user read access with ACLs, and the default ACL passes it on to files and folders you add later, so a new file works without a restart. Do not run `chmod` in the folder and do not create files there with mode `600`, such as `install -m 600` or `cp` of such a file: either takes the read access of the server away. `op-server restart` grants it again, and `doctor` names every file a running server cannot read. `ls -l` shows the ACL mask where the group would be, so `640` or `750` there is expected, the group itself has no access.

**Other git hosts.** A GitLab or another git server gets one token per host in `$PODS_SECRETS_DIR/git/<host>.token`, the host in lowercase as in the URL, with `:<port>` when the URL has one, for example `git/git.internal.example.token`. Git sends it with the user name `oauth2`, which GitLab expects for access tokens. Another name goes into `git/<host>.user`. SSH remotes of each such host are rewritten to HTTPS too, submodules included, through `GIT_CONFIG_COUNT` and `GIT_CONFIG_KEY_n` in the environment of every shell, so leave these variables to the server. Hosts with a port keep their remote URL. An SSH remote of a host without a token fails after 10 seconds and names the token file, the firewall drops port 22 unless `PODS_ALLOW` lists it. A new host takes effect in the next shell, `github.com` in `git/` is ignored. `glab`, the GitLab CLI, gets the token of the host of `origin`, or of `GITLAB_HOST` when set. For a GitLab project access token, the scopes `read_repository` and `write_repository` cover git, `read_api` adds `glab` read access. Leave out `api`, which reaches CI/CD variables and settings.

### Node and other runtimes

The server image is made for Node.js projects. It ships the current Node release in `/opt/node` with npm and pnpm, the system libraries for every Playwright browser (Chromium, Firefox and WebKit, as the Playwright of the image build needs them), and build tools for native modules (`gcc`, `make`, `python3`). Other languages are not in the image, mise installs them into the home directory. The locale is `C.UTF-8`, the only one in the image, so set no other `LANG` or `LC_*` value.

[mise](https://mise.jdx.dev) picks the versions on every `cd`: `.nvmrc`, `.node-version`, `.tool-versions` or `mise.toml`, also from a parent folder. A folder without them gets the image Node. Shells without the mise hook, such as the commands of coding agents, get the same versions through the mise shims on the `PATH`. The image Node is linked into mise, so a project asking for its major downloads nothing.

Other versions and languages live in `/home/dev/.local/share/mise` and survive a new image. `PODS_RUNTIMES="node@24 python@3.13"` installs them at the next start and `op-server update` moves them to their newest release. A project that asks for something missing gets it on the first command, or run `mise install` in its folder. mise never stops a shell at a question: project configuration under `/home/dev` is trusted, because projects in the container run their own code anyway. Languages that compile from source, such as Ruby, may need build libraries from the `Dockerfile`.

`npm install -g --prefix ~/.local <package>` and `uv tool install <package>` put tools into `/home/dev/.local/bin`. The system is read-only and there is no `sudo`, so a package from the distribution goes into the `Dockerfile` and comes with the next image. Forks set their own image with `PODS_IMAGE`.

### Internal services

The firewall keeps the LAN, the VPN and the host out of reach. For projects that need a service there, such as a company git server or package registry, list each one in `PODS_ALLOW`:

```bash
PODS_ALLOW="git.internal.example:443 registry.internal.example:8443 10.0.0.5:5432"
```

At every start and `refresh` `op-server` looks up each name on the host, with the resolver of the host and so the DNS of a VPN, and takes the first IPv4 address. The firewall then lets through TCP to exactly that address and port, before every rule that blocks the LAN, and the container gets the name in its `/etc/hosts`. Nothing else is resolved inside: the container still asks only public DNS servers, so the names of your internal network stay unknown to it, and no DNS query can leave through the VPN. Nested containers with `PODS_CONTAINERS=1` go through the same firewall and get the same names.

- Each entry is a hole into the LAN or the VPN. Anything in the container, agents included, can talk to that port and send data there. List only what the projects need.
- A name that does not resolve at start stays blocked and the server starts anyway, so a VPN that is not up at boot does not stop the server. Once the VPN connects, the target opens by itself, and it closes when the VPN goes and its name no longer resolves, see below. `address:port` needs no lookup and stays open all the time. `status` lists the targets and their addresses, `doctor` warns when they differ from a fresh lookup.
- An address of the host itself, a loopback, link-local or multicast address and the container network are refused: the server does not start with them, and a running one keeps such a target closed with a warning.
- Names follow the DNS of the network the host is in, also a foreign one. Whoever answers there decides which address a listed name opens, on that port only and never one of the refused addresses. Where that matters, list `address:port`.
- IPv6 stays blocked as a whole. Other protocols than TCP are not opened.

**Network changes.** `op-server refresh` looks up the names again and updates the firewall and `/etc/hosts` of the running server. The container, its terminals and sessions keep running, only connections to a target that closed or moved end. Without a change it touches nothing, and when the new rules do not load, the old ones stay. A name with several addresses keeps the one it has as long as DNS still lists it.

An installed instance with `PODS_ALLOW` has the user service `refresh-orca-pods-<instance>.service`, which runs `refresh` when an interface, an IPv4 address or a route of the host changes. DNS is often set a little later, so it tries 6 times over 30 seconds and then waits for the next change. It starts and stops with the server. See what it did with `journalctl --user -u refresh-orca-pods-server`.

- After a change of `PODS_ALLOW` in the settings run `op-server refresh`. It opens the new entries, closes the removed ones and adds or removes the service. Without it the change applies at the next network change or start. Other settings need `op-server restart`.
- After `op-server self-update` from a script without `refresh`, run `op-server refresh` once, it adds the service to a running server. Later updates restart the service by themselves.
- Run `op-server refresh` by hand when the network of the host does not change: a service got a new address in DNS, or the VPN works without an interface, address or route of its own, as some IPsec setups do.
- A process that looked a name up earlier may keep the old address until it asks again.
- With `PODS_CONTAINERS=1` the firewall change applies to nested containers at once, but each got its copy of `/etc/hosts` when it started. A nested container sees new or changed names after `podman restart <name>`, a new one has them right away.

**Tokens as variables.** Each file `$PODS_SECRETS_DIR/env/<NAME>` becomes the variable `NAME` in every shell of the container and in Orca, read when the shell starts, so a new or renewed value needs no restart. Tools that read a token from the environment then find it without the token lying in a project, for example a private npm registry in `~/.npmrc` of the container:

```ini
@example-org:registry=https://git.internal.example/api/v4/groups/42/-/packages/npm/
//git.internal.example/api/v4/groups/42/-/packages/npm/:_authToken=${EXAMPLE_NPM_TOKEN}
```

Names are uppercase letters, digits and `_`. Names the server sets itself or that change how programs start are skipped, such as `PATH`, `LD_*`, `NODE_OPTIONS`, `GIT_*`, `SSL_*`, `XDG_*` and `PODS_*`.

**Own certificate authorities.** Internal services often have certificates of a company CA. Put it into `$PODS_SECRETS_DIR/ca/` as a PEM file, `*.pem` or `*.crt`. At start the server bundles these with the CAs of the system in `~/.local/state/orca-pods/ca-bundle.crt` and points `SSL_CERT_FILE`, `GIT_SSL_CAINFO`, `CURL_CA_BUNDLE`, `REQUESTS_CA_BUNDLE` and `NODE_EXTRA_CA_CERTS` at it, which covers git, curl, Node, npm, pnpm, Python and Go tools. A changed CA needs `op-server restart`, a file that is no certificate stops the start. Chromium and Playwright keep their own certificate store, and images built inside the server do not get the CA.

### Containers inside the server

With `PODS_CONTAINERS=1`, `dev` can run rootless Podman inside the server: `podman` and `docker` commands, `docker compose` (Docker Compose v2 from the image, run against Podman), image builds, and a Docker API for testcontainers and devcontainers on `/run/user/30100/podman/podman.sock` (`DOCKER_HOST` points to it). The API listens on that unix socket only. It is the Podman of `dev` and gives nothing beyond what `dev` can do with `podman` directly. Without the setting, `podman` and `docker` only print a hint. Podman runs healthchecks from systemd timers and the server has no systemd, so a helper of the server runs the healthchecks of nested containers by their interval, and `depends_on` with `condition: service_healthy` in Docker Compose works.

**Host setup.** Nested containers need 65 536 IDs of their own, so the server needs 165 536 subordinate IDs instead of 65 536:

| IDs in the server | Used by |
|---|---|
| 0 | container root, subordinate ID 1 on the host |
| 30100 | `dev` |
| 100000 to 165535 | the nested containers of `dev` |

`PODS_CONTAINERS=1 op-server doctor` checks this and prints the one command that adds a free range, for example `sudo usermod --add-subuids 165536-296607 --add-subgids 165536-296607 <user>`. Read it and run it yourself, `op-server` never uses `sudo`. Then the running user namespace has to grow:

1. Stop every rootless container of the user: all servers, the client and any other. A container that runs during the next step can no longer be stopped normally.
2. Run `podman system migrate`.
3. Set `PODS_CONTAINERS=1` in the settings and run `op-server restart`. `start` refuses to run while the range or the running map is too small, and `doctor` says why.

If a container was left running, `podman stop` fails with "operation not permitted". The way out without `sudo`: `nsenter -t <PID of its conmon> -U --preserve-credentials kill -9 <PID of the container>`, then `podman rm`.

On hosts where `nsswitch.conf` reads subordinate IDs or accounts from SSSD or LDAP, `doctor` cannot see every used ID and prints no command. Pick a range by hand that no user, group or other subordinate range uses, a multiple of 65 536 in size, below 524 288 unless `SUB_UID_MIN` starts above.

**What changes in the container.** Each point weakens the default isolation a little, the firewall and the user namespace stay as they are:

- No `no-new-privileges`, because `newuidmap` and `newgidmap` need their file capabilities. So the image has no setuid or setgid file, and `start` checks this before every new image. It runs `find` and `getcap` from the image itself, which guards against a mistake such as an own `PODS_IMAGE` with `sudo`, not against a hostile image. `start` also refuses a home that holds a setuid or setgid file of container root, and mounts `/state` with `nosuid,nodev`.
- Container root holds `SETUID` and `SETGID`. Treat it as reachable by an agent. It is still only a subordinate ID on the host, cannot change the firewall, and reads the Tailscale state in `/state`, so it can copy the node key. After a suspected compromise, remove the node in the Tailscale admin console and run `op-server login` again. Tagged nodes do not expire on their own.
- `/proc` is not masked, so nested containers can mount their own. The kernel still refuses writes outside the namespaces of the container, the isolation tests check this file by file. Readable now: `/proc/interrupts` of the host, whose interrupt counts are also in `/proc/stat`, and hardware details in `/proc/acpi`, `/proc/irq` and `/proc/scsi`. `start` repeats the write check at every start, because the kernel can change with any update. If container root can write a file outside the list, the server does not start. The exception is `kernel.cad_pid` on Ubuntu 26.04 kernels 7.0: container root can point Ctrl-Alt-Del of the host to its own process, so the keys on the console no longer reboot the host. Nothing else changes, the server starts with a warning that `status` and `doctor` repeat, because under systemd a start prints only to the journal.
- A seccomp profile of its own: the upstream default of Podman, pinned in `server/seccomp-default.json`, plus `sethostname`, `setdomainname` and `chroot`. The kernel still allows them only inside a nested namespace. The profile is part of the signed `op-server`.
- The firewall also allows plain HTTP on TCP 80, for `apt` in image builds, after every rule that blocks the LAN, the VPN and the host.
- The image runs with the larger map, so Podman keeps a second copy of its layers for it. The first start after turning the setting on and the first start of every new image take about a minute longer and need about the size of the image on disk again (measured in a VM: 55 s and 3.8 GB for the first start, 67 s for a new image). Pruning an old image at `update` removes its copy too.
- `--pids-limit` is 16384. The memory and process limits of the server hold for all nested containers together. Their own `--memory` and `--pids-limit` are accepted and have no effect.

**Limits.** No container inside a nested container, no KVM, no FUSE. Images build with Buildah, not BuildKit: a Dockerfile frontend named by `# syntax=` is not run, and an `ARG` of a stage is not passed on to stages built from it, so declare it in each stage that uses it. `/tmp` and the root file system stay as they are, nested images live in `/home/dev/.local/share/containers`. The home has no quota, so nested images can fill the disk of the host. On Debian and Ubuntu the AppArmor profile `pasta` of the host logs a refused signal when a nested network goes away, which is harmless.

**Turning it off.** Files of nested containers belong to IDs of the added range. Once the range is gone, only `sudo` can delete them. So in this order:

1. With the setting still on: `op-server shell -- podman system reset`.
2. Remove `PODS_CONTAINERS=1` and run `op-server restart`.
3. Only then remove the range: `sudo usermod --del-subuids 165536-296607 --del-subgids 165536-296607 <user>`, with the range `doctor` printed, and `podman system migrate` with every container stopped.

If the server no longer starts for step 1, delete the store from the host while the server is stopped. The check refuses a link in the path, which the container could have planted:

```sh
podman unshare sh -c 'cd "$1" && for d in .local .local/share; do [ -d "$d" ] && [ ! -L "$d" ] || exit 1; done && rm -rf .local/share/containers' sh ~/.local/share/orca-pods/server/home
```

### Updates

```sh
op-server update        # pulls the image, updates PODS_RUNTIMES and PODS_TOOLS, says what is left
op-server restart       # only after a new image: a short outage, the start installs the rest
op-server orca-update   # only when a newer Orca is available, terminals keep running
```

With several instances, these three commands without `-i` run for every installed instance after a question, `--yes` right after the command skips it. `restart` and `orca-update` skip an instance that is not running, `update` pulls its image for the next start. A failed instance does not stop the others, the summary names it and the exit code is not zero. With `-i` they act on that instance only. With a single instance nothing asks.

```sh
op-server update --yes      # every instance, for example from a timer
op-server -i work restart   # one instance
```

The first start of a new image takes about a minute longer, on the client too. Rootless Podman cannot shift user IDs on a mount, so it copies the layers of the image once for the ID map of the container, and the image takes about its size on disk again. On a terminal, this and other long steps count their seconds, so a wait does not look like a hang.

Each instance keeps its own copy of the image. A start removes the images it no longer uses, `uninstall` removes its image. When another installed instance already holds the image the registry names, for example after the weekly rebuild, `start` and `update` first copy it from that instance on the host, so the pull that follows downloads only the manifest and still checks the image against the registry. With several instances only the first one downloads a new image. Instances with `PODS_PULL=0` or another `PODS_IMAGE` copy nothing they would not pull.

At boot the instances would start together and each pull a new image. So the units of the instances wait for the user service `pull-orca-pods.service`, which runs `op-server pull-all` once per boot: it pulls the images of the instances that start at boot one after the other, so the first one downloads and the others copy. A failed pull, for example offline, does not keep the servers from starting, they start with the last image. See what it did with `journalctl --user -u pull-orca-pods`. `self-update` writes the units of all instances again, running servers keep running and use the new unit from their next start.

`install` and `op-server orca-update` download an Orca release once for all instances into `~/.cache/orca-pods/orca` and check its SHA-512 there. The host never runs the AppImage. It hands the file to the container on stdin, with the version it chose itself, and the container checks the SHA-512 again against the release description it reads from GitHub before it extracts it. The container cannot write to the cache or even see it. The two versions installed last stay in the cache. An image older than the script, a failed download or `orca-update` in a container terminal take the old way: the container downloads the release itself.

`update` changes nothing that would interrupt work. It ends with the running and the latest Orca version and the steps left, in this order. `status` shows the Orca versions too. The image and Orca are separate: an image never brings an Orca version, Orca lives in the container home and changes only through `orca-update`.

| What | When | How |
|---|---|---|
| Image | At boot, when newer | `op-server update` pulls it ahead, `op-server restart` switches to it |
| `PODS_RUNTIMES`, `PODS_TOOLS` | Whenever you want | `op-server update` on a running server with the current image, after a new image the restart installs them |
| Orca | Whenever you want | `op-server orca-update`, or `orca-update` in a container terminal |
| Orca rollback | After a bad version | `op-server orca-update <version>`, the previous version stays on disk |
| Internal targets | After a network change, by itself | `op-server refresh` after a change of `PODS_ALLOW`, see [Internal services](#internal-services) |
| Host script | When a release is published | `op-server self-update`, changes nothing without a valid signature |

`op-server status` starts with whether the server runs, then a heading that says in one line whether anything is newer: Orca, the image, such as the weekly rebuild with security updates, or the script. Below it one line each with the command that updates it, then the paired devices and where the instance keeps its settings, data and secrets. The checks only read from GitHub and the registry. The line of the image shows the release it was built from and the day of the build in UTC, for example `0.5.0, built 2026-12-30`. The weekly rebuild keeps the version and changes only the date. It describes the image the server runs: after `update` it says that a newer one is pulled and waits for a restart. Images published before the version was recorded, and local builds, show only the date. Offline, the heading names what it could not check instead of claiming everything is up to date. When the image could not be checked, its line says why, for example that the rate limit of the registry is reached. Docker Hub counts anonymous requests per public IP address, so other machines and pulls behind the same address use up the same limit.

**From a script before v0.5.0.** The old script runs the first `self-update`, so it does not write the new units. Run `op-server units` once afterwards.

**Secrets from a script before v0.4.0.** Older scripts wrote `~/.local/share/orca-pods/secrets` into the settings of every instance they installed, so all instances share its tokens. Nothing moves by itself: `op-server doctor` warns and prints the commands that move the folder to `secrets.d/<instance>`. With several instances in it, give each its own folder with only the tokens it needs. See [DEPRECATED.md](DEPRECATED.md).

**From a script before v0.4.0.** Older scripts mount `~/.gitconfig` read-only into the server. After `op-server self-update`, run `op-server install` once in a terminal to copy the git settings you want, see [Git and GitHub](#git-and-github). The mount ends at the next restart, until then `status` warns when git in the server has no name or email. New images keep the empty mount point for a while, so an older script still works with them, see [DEPRECATED.md](DEPRECATED.md).

### Data lifetime

| What | Path in the container | Survives a new image | Removed by |
|---|---|---|---|
| Node from the image | Image | No | Image update |
| Runtimes from mise | `/home/dev/.local/share/mise` | Yes | `mise uninstall` |
| pnpm store | `/home/dev/.local/share/pnpm` | Yes | `pnpm store prune` |
| Projects, `node_modules` | `/home/dev/projects` | Yes | You |
| Agent logins | `/home/dev` | Yes | You |
| Orca | `/home/dev/.local/share/orca-server` | Yes | `orca-update`, keeps one older version |
| `/tmp` | tmpfs | No | Container restart |

`stop`, `cleanup` and `update` never delete the home directory.

### Release signing

`self-update` of both roles replaces the script only with a release signed by a key from `~/.config/orca-pods/allowed_signers`. For the releases of this repository it is:

```sh
mkdir -p ~/.config/orca-pods
echo 'orca-pods ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDXHD6ZeJbRTkk/Fz7VdrTl0q2ClEHgGQc8dhssmRAKv' >~/.config/orca-pods/allowed_signers
```

Its fingerprint is `SHA256:WKyUvoglDCAUU5y5ihiclriRkC22NoJ7nD4UOBT85oI`. Releases signed with your own key need your own line instead. The container never sees this file, so code written in the container cannot reach the host unsigned.

The same line is in `allowed_signers` in the repository. `sign-release.sh` checks every signature against it before it uploads anything, so a release signed with another key is never published. A fork that releases with its own key puts its own line into `allowed_signers` and commits it before it tags the release.

The private key stays on the maintainer's machine. CI builds a release but cannot publish it, see [CI/CD](#cicd).

### Server security boundary

- The container cannot reach the host or the LAN, only outbound TCP 443 and UDP, with `PODS_CONTAINERS=1` also TCP 80. It does not start without the firewall. `PODS_ALLOW` opens the listed internal targets and nothing else. Their addresses follow the DNS of the host while the server runs, see [Internal services](#internal-services).
- Nested containers are no boundary against an agent: `dev` can start them privileged. The boundary is the server container, see [Containers inside the server](#containers-inside-the-server).
- The port for a local Orca listens only on `127.0.0.1` and requires a pairing code. The ports of `PODS_PUBLISH` also listen only there, but ask for nothing: what runs behind them decides.
- Projects in the container see each other. An agent can change anything in `/home/dev`, including Orca, but nothing outside the container.
- An agent can read the secrets in `/secrets` and send them out over HTTPS, the variables from `/secrets/env` too. Put there only what agents need, with the narrowest scopes the services offer.
- Instances are kept apart by what is mounted, not by file permissions: the container user maps to the same host UID in every instance, so the read ACL on a secrets folder holds for all of them. Only its own folder is mounted into an instance.
- An agent can read and change the git settings copied at install. Copy only what you would show it.
- The disk is not encrypted, the server has to boot without a password.
- Data in `~/.local/share/orca-pods` belongs to a mapped UID and ordinary backups cannot read it. Anything outside git and `PODS_SECRETS_DIR` is not backed up.
- Never run on the host what was created in the container, not even after `git pull`, without reviewing it first.

## Development

`dev.sh` reuses `op-client.sh` with an image built locally in `.local/` and paths from `client.env` (see `client.env.example`, ignored by git).

```bash
./dev.sh build
./dev.sh test [URL]   # isolation tests after firewall or network changes; URL is an internal target, never stored
./dev.sh
```

## Tests

Everything runs locally. GitHub Actions runs the unit and distribution tests and the CLA check on pull requests, and every test in `.github/workflows/tests.yml` every evening, before each release draft and on demand: per distribution a VM for the client, the server role and the server with containers inside, about an hour.

```sh
./test.sh              # unit tests, four distributions in containers, isolation tests on this machine
./test.sh unit         # unit tests only
./test.sh vm [distro]  # isolation tests in a VM: fedora (default), debian, ubuntu, archlinux
./test.sh server       # server role: image, isolation tests, a real Orca in the container
PODS_CONTAINERS=1 ./test.sh server  # the same with containers inside, needs the larger range
PODS_CONTAINERS=1 ./test.sh vm-server [distro]  # the same in a VM, which adds the range doctor prints
./test.sh vm-server [distro]  # the same in a VM, including the systemd unit
./test.sh clean        # remove test images, VMs and Orca releases, leave other images alone
```

Downloaded images stay for the next run. The Orca releases of the server tests stay in `~/.cache/orca-pods-test`, shared by every checkout and apart from the cache of a regular server: a run downloads only a release it does not have yet, the two it used last stay. `vm-server` downloads and checks them once on this machine and sends them into each VM. The server role needs about 11 GB, `vm-server` up to 14 GB per running VM. VMs are deleted after the test, their base images stay in `.local/`.

Files of the test containers in `.local/` belong to mapped users, so a plain `rm -rf` fails on them. Remove the folder with `podman unshare rm -rf .local`. In a worktree of [Orca](https://orca.dev), the archive script in `orca.yaml` does that before Orca deletes the worktree. Set **Command source & orca.yaml** in Settings → Repository to **orca.yaml only**, otherwise Orca ignores the file.

`./test.sh vm` needs only QEMU from the distribution packages and `/dev/kvm`, for example `sudo pacman -S qemu-base` on Arch.

The VM has 2 CPUs, 4 GB of memory and a 20 GB disk. `PODS_VM_CPUS`, `PODS_VM_MEMORY` and `PODS_VM_DISK` change that, for example `PODS_VM_MEMORY=8G PODS_VM_DISK=40G ./test.sh vm-server`. The disk is sparse and only grows with use. `PODS_VM_DIR` puts the VMs and their images in another absolute path. With `PODS_VM_KEEP=1` the VM keeps running after the test and the script prints the `ssh` command to log in. The VM is deleted when it shuts down or on Ctrl-C.

## CI/CD

One version covers both roles and both images. `.github/workflows/release.yml` does the rest:

| When | What happens |
|---|---|
| A tag `vX.Y.Z` is pushed | Every test of `tests.yml`, about an hour. Only when they pass, `op-client` and `op-server` are built into a draft release. Both images are built and smoke-tested. Nothing is published. |
| The maintainer runs `./sign-release.sh path/to/release-key` on the checked-out tag | The key must have the fingerprint under [Release signing](#release-signing). The local build must match the files of the draft byte for byte. Both scripts are signed and each signature is checked as `self-update` checks it. Only then are the signatures uploaded and the release published. |
| The release is published | Both images are built from its tag and pushed. |
| Every Sunday, ready by Monday morning in most weeks | Both images are rebuilt from the latest published release and pushed, which picks up Debian security updates. No new release, nothing to sign. |

The images go to Docker Hub as `client-latest`, `client-X.Y.Z` and `client-YYYYMMDD`, and the same with `server`. Every push moves `client-latest` and `client-X.Y.Z` to the new build, `client-YYYYMMDD` keeps the build of that day.

Images are not signed, they only ever run inside the container. A tag alone publishes nothing, but anyone who can publish a release in the repository can publish images, so restrict who can create `v*` tags and releases. Set these repository secrets:

| Name | Value |
|---|---|
| `DOCKERHUB_USERNAME` | Docker Hub user |
| `DOCKERHUB_TOKEN` | Access token with Read & Write |

Forks publish elsewhere by changing `IMAGE` in the workflow and setting `PODS_IMAGE` on the host.

## Contributing and security

See [CONTRIBUTING.md](CONTRIBUTING.md) for the commit format and tests, and [SECURITY.md](SECURITY.md) for reporting vulnerabilities.

## License

Copyright 2026 Lukáš Ježek. orca-pods is licensed under the [GNU Affero General Public License v3.0 or later](LICENSE) (AGPL-3.0-or-later). Running it unchanged for your own use, at home or inside a company, comes with no obligations. Whoever modifies it and offers it to others as a service over a network must offer those users the source code of the modified version. Releases published before the switch to the AGPL remain under the MIT license.

For a commercial license without the terms of the AGPL, [open an issue](https://github.com/jezeklu/orca-pods/issues) or contact the maintainer through the [GitHub profile](https://github.com/jezeklu). Contributions are accepted under the [Contributor License Agreement](CLA.md).
