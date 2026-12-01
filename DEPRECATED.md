# Deprecated

Kept only for compatibility. Each entry says since when and when it can go. The code marks it with a `DEPRECATED(<id>)` comment, and `./test.sh unit` checks that comments and entries match. See [CONTRIBUTING.md](CONTRIBUTING.md#deprecations).

| ID | What | Where | Deprecated in | Why it stays | Replacement | Remove when |
|---|---|---|---|---|---|---|
| `host-gitconfig` | The empty `/etc/orca-pods/host.gitconfig` in the server image and its `[include]` in the system git config | `Dockerfile`, `server/gitconfig` | v0.4.0 | Scripts before v0.4.0 still mount `~/.gitconfig` of the host there, and every start pulls the newest `:server` image whatever the script version | `op-server install` copies the git settings you pick into `~/.gitconfig` of the container | v0.5.0 at the earliest, once every server runs a script of v0.4.0 or newer |
