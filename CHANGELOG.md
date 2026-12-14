# Changelog

## 0.1.0-rc.3 - 2026-12-13

- `-h` works as `--help` and `-V` as `--version`.
- Per-command help: `dkfreeze COMMAND --help`, `COMMAND -h` and `dkfreeze help COMMAND` print that command's usage on standard output (exit 0, nothing written); an unknown command after `help` is a usage error (exit 2).
- `update auto` (and a bare `update` with auto) exits 1 when no package manager is found; the setting is still saved.
- `maintenance --upgrade`: the confirmation no longer has a stray ", running: ".
- `status` names the waiting job after "maintenance (one-shot), then the job".
- `--dry-run disable` says "would disable ..." instead of claiming it disabled dkfreeze.
- Known limitation, by design: no locking; run one dkfreeze command at a time.
