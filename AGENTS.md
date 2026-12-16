# LaserBeamTia — Maintainer & Agent Guide

## Hard Rules
- **Keep zero runtime dependencies.** `deps` in `mix.exs` must stay dev/test-only (`ex_doc`, `credo`, `dialyxir`) so any Elixir app can adopt `laser_beam_tia` without version conflicts.
- **No unnecessary GitHub Issues.** Only use issues for outside user reports or parked backlog items; ship direct work with a clean commit, `CHANGELOG.md` entry, and version tag.
- **Write docs like you're talking to a friend.** Keep `README.md` and descriptions plain, concise, and scannable (tuck deep VM internals under `<details>`), and run a cold-reader check before shipping major doc edits.

## Release Checklist (Hex.pm + GitHub)
1. Bump `@version` in `mix.exs` and move `## [Unreleased]` to `## [X.Y.Z] - YYYY-MM-DD` in `CHANGELOG.md`.
2. Verify locally:
   ```bash
   mix format --check-formatted \
     && MIX_ENV=test mix compile --warnings-as-errors \
     && MIX_ENV=prod mix compile --warnings-as-errors \
     && mix test \
     && mix credo --strict \
     && mix docs --warnings-as-errors
   ```
3. Commit, create annotated tag `vX.Y.Z`, and push both `main` and the tag:
   ```bash
   git tag -a vX.Y.Z -m "Release vX.Y.Z: <short summary>"
   git push origin main vX.Y.Z
   ```
4. `.github/workflows/publish.yml` runs automatically on every `v*` tag using Hex.pm Trusted Publishing (OIDC, `release` environment, no API key). Watch it finish (~25s).
5. **Always hand Matt the 1-click Hex.pm approval link** (Staged Publishing is intentionally ON for 2FA security):
   `https://hex.pm/dashboard/staged-releases/hexpm/laser_beam_tia/X.Y.Z`
