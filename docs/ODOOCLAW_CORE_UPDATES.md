# Updating OdooClaw core in this Doodba project

This repository keeps two upstreams aligned:

| Area            | Source                                            | Update command                    |
| --------------- | ------------------------------------------------- | --------------------------------- |
| Doodba scaffold | `Tecnativa/doodba-copier-template`                | `copier update`                   |
| OdooClaw core   | `nicolasramos/odooclaw`, subdirectory `odooclaw/` | `scripts/update-odooclaw-core.sh` |

## Quick path

1. Start from a clean working tree.
2. Run:

   ```bash
   scripts/update-odooclaw-core.sh
   ```

3. Review the diff before pushing:

   ```bash
   git status --short
   git diff --stat origin/18.0...HEAD
   ```

## Why a vendored copy, not a submodule

`odooclaw/` is a vendored copy of the upstream `odooclaw/` directory, refreshed by the
script. The Doodba deployment stays self-contained: Docker, CI, or a teammate never
has to initialize submodules.

The script does not use `git subtree pull`. Subtree needs the split object recorded by
the previous update, and a fresh clone does not carry it, so the pull aborts with
`could not rev-parse split hash`. The script instead extracts the sanitized split over
the prefix and commits only when the content changes.

## Sanitized vendoring

The update script sanitizes the upstream split before vendoring it:

- `build/` artifacts are removed.
- Google OAuth client literals are replaced with deployment-provided environment
  variables.

Do not bypass this step. GitHub push protection rejects the raw upstream literals, and
build artifacts do not belong in this deployment repository.

## Important rule

Do not manually copy the OdooClaw core into this repository. Use the update script.
Manual copies hide where changes came from and make future updates harder to review.

Project-specific runtime files can still live in this repo. For example,
`odooclaw/config/config.json` is intentionally preserved here and is not part of the
upstream core subtree.

## Network mounts

Run the update from a checkout on a local disk. Upstream history carries macOS
AppleDouble files (`._*`); some network mounts refuse to create them and the
subtree split fails mid-way. The sanitizer drops them from the result, but the
history walk still has to check those commits out.

