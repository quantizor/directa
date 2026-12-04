# Changesets

Version and changelog for GitHub releases. This repo is a Swift product: the root `package.json` is private and exists only so Changesets can bump `vX.Y.Z` tags and write `CHANGELOG.md`. Nothing is published to npm.

## Workflow

With a user-facing change, run `npm run changeset` (or `npx changeset`) and pick patch / minor / major. The body is changelog text for someone using directa: what changed for them, no internals, and a term of art gets a short plain-English gloss on first use. Keep it lean: one short paragraph per change a user would notice, leading with the measured improvement (the average percent change and the conditions it was measured under, never absolute timings) wherever one exists. Cut mechanism, internal-only fixes, and any claim not measured or observed; a figure comes from a measurement recorded against the merge base, never an estimate.

`npm run version` also syncs `Sources/DirectaKit/Model/Models.swift` (`DirectaVersion.version`) from `package.json` so `directa --version` and the app bundle stay aligned.

Changelog lines still link the PR/commit via `@changesets/changelog-github`. The local `changelog.cjs` wrapper drops "Thanks @quantizor" (maintainer self-thanks) and keeps thanks for other contributors.
