# Deprecated

Kept only for compatibility. Each entry says since when and when it can go. The code marks it with a `DEPRECATED(<id>)` comment, and `./test.sh unit` checks that comments and entries match. See [CONTRIBUTING.md](CONTRIBUTING.md#deprecations).

| ID | What | Where | Deprecated in | Why it stays | Replacement | Remove when |
|---|---|---|---|---|---|---|
| `host-gitconfig` | The empty `/etc/orca-pods/host.gitconfig` in the server image and its `[include]` in the system git config | `Dockerfile`, `server/gitconfig` | v0.4.0 | Scripts before v0.4.0 still mount `~/.gitconfig` of the host there, and every start pulls the newest `:server` image whatever the script version | `op-server install` copies the git settings you pick into `~/.gitconfig` of the container | v0.5.0 at the earliest, once every server runs a script of v0.4.0 or newer |
| `shared-secrets` | The `doctor` warning with the steps to move `~/.local/share/orca-pods/secrets` to a folder of the instance | `op-server.sh` | v0.4.0 | Before v0.4.0 `install` wrote that folder into the settings of every instance, so a second instance got the tokens of the first one | `install` and `create` write `~/.local/share/orca-pods/secrets.d/<instance>` | v0.5.0 at the earliest, once servers have had a release to move their secrets |
| `rename-device` | `op-server rename` as another name of `rename-device` | `op-server.sh` | v0.4.0 | Scripts and habits that name a device with `rename` | `op-server rename-device ID NAME` | v0.5.0 at the earliest |
| `orca-stdin` | The branch of `orca_install` where the server downloads Orca itself because `orca-update --features` does not answer `stdin` | `op-server.sh` | v0.5.0 | An image before v0.5.0, kept by `PODS_PULL=0`, a pinned `PODS_IMAGE` or a server not restarted since, has no `orca-update --stdin` | `orca-update <version> --stdin` with the release from the cache of the host | v0.6.0 at the earliest, once every server runs an image of v0.5.0 or newer |
