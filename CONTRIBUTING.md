# Contributing

Thanks for considering a contribution to `catalog-web`.

The [SweetRPG contribution policy](https://github.com/sweetrpg/.github/blob/master/CONTRIBUTING.md)
applies to this repo. Read it first: it covers signing, commit messages, AI-assisted work, review,
and credit. **All commits must be signed**, with a signature GitHub shows as Verified; we can't
merge a PR without that. This file covers what is specific to `catalog-web`.

## Branching

This repo follows the sweetrpg platform's git-flow convention:

* `develop` is the integration branch. All feature and fix branches merge here.
* `master` reflects the latest released state. Nothing is committed here directly.
* Branch names: `feature/<description>` for new functionality, `fix/<description>` for bug
  fixes, `hotfix/<description>` for urgent fixes to a released version.

```bash
git checkout develop
git pull
git checkout -b feature/my-change
# ... work, commit ...
git push -u origin feature/my-change
# open a PR: feature/my-change -> develop
```

## Running checks locally

```bash
swift build
swift test
swift format lint --recursive --strict Sources Tests
```

Requires REDIS_HOST unset (falls back to in-memory sessions and no caching) for a quick local
run, or a local Redis for parity with the deployed environment. Backend API URLs default to
in-cluster DNS names (see `BackendConfig.swift`) - override `CATALOG_API_URL` etc. via `.env` to
point at a port-forwarded or public dev endpoint for local development.

## Releases

Versions are tagged from `develop` via the "Prepare Release" workflow (`workflow_dispatch`),
which opens a release PR with an updated `CHANGELOG.md` for review before tagging.
