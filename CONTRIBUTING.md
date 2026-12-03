# Contributing

Everything in the repository is in English: code, comments, script output, documentation and commit messages.

## Branches

Nothing is committed to `main` directly, the repository rejects such a push. Each feature or fix gets its own branch from `main`, named `<type>/<short-name>`, for example `feat/help`, and reaches `main` through a pull request once the `unit`, `distro` and `cla` checks pass on the current `main`.

The maintainer merges a pull request on GitHub as a squash. `main` gets one commit per pull request, signed by GitHub, and the title of the pull request becomes its summary, so the title follows the commit rules below.

## Commit messages

[Conventional Commits](https://www.conventionalcommits.org/):

```
<type>(<scope>): <summary>

Optional body: why the change is needed, not what it does.
```

- **type:** `feat`, `fix`, `docs`, `test`, `ci`, `refactor`, `chore`.
- **scope** (optional): `client`, `server`, `image`, `tests`, `ci`.
- **summary:** imperative mood, lowercase, no period, at most 72 characters.
- **body:** wrapped at 72 characters.
- A breaking change gets `!` after the type or scope and a `BREAKING CHANGE:` footer.

Examples:

```
fix(server): retry the restart right after start
feat(client): reject a missing Wayland socket early
docs: describe token setup for organizations
```

## Deprecations

Something kept only for compatibility, such as a file in the image that older scripts still use, gets a `DEPRECATED(<id>)` comment where it lives and an entry with the same id in [DEPRECATED.md](DEPRECATED.md): when it was deprecated, why, and when it can go. Removing it removes both. `./test.sh unit` checks that comments and entries match.

## License and CLA

The project is licensed under AGPL-3.0-or-later, see [LICENSE](LICENSE). Contributions are accepted only under the [Contributor License Agreement](CLA.md): tick its box in the pull request template. The `cla` check fails until the box is ticked. A new script starts with the SPDX header right below the shebang:

```sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Lukáš Ježek <https://github.com/jezeklu>
```

`./test.sh unit` checks that every script has it.

## Tests

Run `./test.sh` before opening a pull request. Changes to the firewall, network options or mounts also need `./test.sh vm`, server changes need `./test.sh server`. See the README for details.

Scripts are POSIX `sh` unless they need bash, and `shellcheck` runs as part of `./test.sh unit`.
