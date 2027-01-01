# OpenCode session handoff — k8s-homelab-kvm

Everything needed to continue the k8s-homelab OpenCode conversation on
another machine lives here.

| File | Purpose |
|---|---|
| `session.json.gz` | `opencode session export` of `ses_f10dad7c6ffeFkmorheGZzdpTd`, compressed (gitignored: contains transcript/secrets) |
| `session.id` | the saved session ID |
| `config/opencode.json` | model, agent permissions, MCP servers, references |
| `config/cli.json` | TUI theme, keybinds, mouse/animation settings |
| `config/AGENTS.md` | mentor instructions used in the session |
| `restore.sh` | one-time importer; installs config and starts `opencode -c` from the repo root |
| `refresh.sh` | re-export the session with the latest messages before moving/backing up the tree |

> **Private:** `session.json.gz` is ignored by git on purpose — it contains the
> full transcript (command output, snippets, values). Treat the directory as
> private (`chmod 700 .opencode`, files `600`). `config/` is a snapshot of the
> host's global OpenCode config; edit this copy only if you intend to change the
> portable setup.

## On the new machine

Install the same OpenCode major version (v2.x), then:

```sh
cd ~/Sync/Repos/k8s-homelab-kvm
./.opencode/restore.sh
```

That imports the session into the **repo root** (`--directory` is the repo
root, not `.opencode`), copies `config/` into `~/.config/opencode/` (existing
files are backed up to `~/.config/opencode/backup-<timestamp>/`) and opens
`opencode -c` from the repo root.

If the provider is not logged in yet:

```sh
opencode auth login
```

After the first restore, simply:

```sh
cd ~/Sync/Repos/k8s-homelab-kvm
opencode -c
```

continues the same session. `restore.sh` is idempotent: it skips the import when
the session is already in the database.

## Options

```sh
./.opencode/restore.sh --no-config   # keep this machine's ~/.config/opencode
./.opencode/restore.sh --no-launch   # import/config only
```

## Before you copy the tree

`session.json.gz` is a snapshot. If this conversation continued after the last
export, refresh it:

```sh
cd ~/Sync/Repos/k8s-homelab-kvm
./.opencode/refresh.sh
```

`refresh.sh` writes to a temp file in the same directory, validates it with
`gzip -t`, then atomically renames it over `session.json.gz`.

## Notes

- The session is attached to the **repo root** (`~/Sync/Repos/k8s-homelab-kvm`),
  not `.opencode`, so always start it from the repo root.
- The global OpenCode DB (`~/.local/share/opencode/opencode.db`) is not copied;
  the export/import path recreates only this session.
- The repo's project `opencode.json` and `AGENTS.md` stay at the repo root; the
  global config from `config/` is installed separately to `~/.config/opencode/`.
