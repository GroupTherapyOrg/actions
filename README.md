# GroupTherapyOrg/actions

Fast, self-healing, non-brittle GitHub Actions for **Therapy.jl**, **Snapshot.jl**, **WasmTarget.jl**, **WasmMakie.jl**, and user apps.

Zero Python. Every third-party action is SHA-pinned. Every cache key is self-validating.

## Why this exists

Standard Julia web/notebook workflows waste 10 to 30 minutes per run by:

1. Re-cloning the full General registry on every matrix worker.
2. Re-downloading 200 to 400 MB Playwright browsers on every run.
3. Recompiling every `@island` and Pluto notebook even when only prose or CSS changed.
4. Relying on hand-maintained YAML file-glob cache keys that either bust too often or silently serve stale output.

`GroupTherapyOrg/actions` eliminates all four without making workflows fragile:

- **Two-tier depot cache** with automatic self-healing registry fallback: uses the fast PkgServer by default, and automatically updates General over git only if resolution fails.
- **Cached Playwright binaries** keyed by OS, architecture, and Playwright version (~2s on hit).
- **Content-addressed compilation caches** computed inside Julia from the real dependency graph, compiler version, and source tree (never brittle manual glob lists).
- **Conservative change detection** that skips redundant work on docs-only PRs and always falls back to a full run on any config, workflow, or unclassified file change (or `[ci full]` in the commit/PR title).

## Quickstart

### 1. Build and deploy a Therapy.jl site

```yaml
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: GroupTherapyOrg/actions/setup@v1
        with:
          project: docs
      - uses: GroupTherapyOrg/actions/build-site@v1
        with:
          project: docs
          app: docs/app.jl
          output-dir: docs/dist
      - uses: GroupTherapyOrg/actions/deploy-pages@v1
        with:
          path: docs/dist
```

### 2. Export Pluto notebooks with Snapshot.jl (cached automatically)

```yaml
jobs:
  export:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: GroupTherapyOrg/actions/setup@v1
        with:
          project: .
      - uses: GroupTherapyOrg/actions/export-notebooks@v1
        with:
          project: .
          notebooks: notebooks/
          output-dir: docs/notebooks-static
          optimize: size
```

### 3. Fast package CI with conservative change detection + cached Playwright

```yaml
jobs:
  scope:
    runs-on: ubuntu-latest
    outputs:
      run-tests: ${{ steps.s.outputs.run-tests }}
      run-e2e: ${{ steps.s.outputs.run-e2e }}
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0
      - id: s
        uses: GroupTherapyOrg/actions/changed-scope@v1

  test:
    needs: scope
    if: needs.scope.outputs.run-tests == 'true'
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: GroupTherapyOrg/actions/setup@v1
        with:
          project: .
          playwright: chromium
      - run: julia --project=. -e 'using Pkg; Pkg.test()'
```

## Actions reference

| Action | Purpose |
| --- | --- |
| `GroupTherapyOrg/actions/setup@v1` | Julia + warm two-tier depot cache + self-healing registry + optional cached Node/Playwright |
| `GroupTherapyOrg/actions/changed-scope@v1` | Conservative git-diff classifier (safe fallback to full run on any uncertainty) |
| `GroupTherapyOrg/actions/export-notebooks@v1` | Content-addressed Snapshot.jl exporter + `index.json` + optional coverage gate + step summary |
| `GroupTherapyOrg/actions/build-site@v1` | Incremental Therapy.jl build with `.therapy-cache/` + optional Tailwind/DaisyUI + bundle summary |
| `GroupTherapyOrg/actions/deploy-pages@v1` | SHA-pinned GitHub Pages archive & upload |

## Escape hatches

- Force a full CI run on any PR: include `[ci full]` in the commit message or PR title, or pass `force: 'true'` to `changed-scope`.
- Bypass notebook or island caches: pass `use-cache: 'false'` (or set `SNAPSHOT_CACHE=0` / `THERAPY_CACHE=0`).
- Force a fresh General registry pull: pass `fresh-registry: 'true'` to `setup`.
