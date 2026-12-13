<!--
SPDX-FileCopyrightText: 2026 BaseLabs Holdings LLC

SPDX-License-Identifier: MIT
-->

# Repository instructions

`ash_onetime` is a standalone Ash extension for explicit keyed-effect semantics.

## Boundaries

- Every protected action declares `:idempotency` or `:one_time_nonce`; there is no default strategy.
- Scope is explicit. Missing scope data is an error, never a global fallback.
- PostgreSQL is authoritative. Optional caches cannot grant admission.
- Nonce admission fails closed when authoritative state is unavailable.
- Idempotency may proceed when admission state is unavailable, but must surface that condition through telemetry.
- Verification callbacks return trusted local facts; action input cannot supply pre-verified facts.
- Do not depend on or name the reference projects listed (as digests) in `scripts/reference_projects.exs`.
- macOS and Linux are supported; Windows developers use WSL2, cloning inside its filesystem.
  CI runs on Linux; gates use Elixir (`.exs`) and `.gitattributes` preserves LF checkouts.

The lock and `.tool-versions` pin development releases; published ranges preserve supported floors.


## Build and test

- **Where it runs.** Compile, tests, type checks and docs run in this repository's own GitHub Actions jobs on hosted runners. Each database job uses `.github/actions/postgres`. Platform lanes anonymously check `.github/postgres.ref` against infra's public current digest and start that immutable engine through `baselabs-test-postgres` as its PostgreSQL user. The compatibility matrix from `.github/postgres-compat.json` starts each declared upstream image by digest through its native entrypoint, with matching client tools; the platform major is excluded. `TEST_PG_USER`, `TEST_PG_PASSWORD` and `TEST_PG_DATABASE` explicitly create the throwaway fixture; TCP uses SCRAM, sockets use `/tmp`, and only loopback ports are published. The action also starts a dedicated logical server where required and removes both containers and their disposable storage under `if: always()`, logging failures. Agents never run these checks on a workstation or on shared build machines.
- Build: `mix compile --warnings-as-errors`.
- **Covering tests.** Every work-branch push runs `Work` on that head: the same gate job and the same Ash floor/latest, additional BEAM, release-gates, mutation and comparator job definitions as qualification, plus explicit quality and the suite on the platform engine and every declared PostgreSQL compatibility major (`DATABASE_URL` and `ASH_ONETIME_TEST_SERVER`; see `CONTRIBUTING.md`). It runs every proof, so it covers any changed path. The one qualification-only gate is `qualified`, the candidate's verdict: only a `kci/` ref may produce the check the default branch requires.
- **Gate job.** Every check whose result follows from the edit alone runs in one gate job on the standard hosted runner: the ref refusal (Work only), the toolchain and test-partition declarations, both committed locks (current, no unused entries, audited), the offline advisory scan, REUSE, and `.github/actions/edit-checks` (formatting, Credo, Sobelow). It compiles no project code and starts no database, and every other job needs it. `mix check` (`.check.exs`) runs the checks that need a build; it leaves the edit checks to the gate so none runs twice. Release gates execute all local Livebooks and optional consumers. Both committed locks (`mix.lock` and `locks/ash-floor/mix.lock`) must be current; the check resolves nothing. Resolve a lock with `mix deps.get` (with `ASH_ONETIME_ASH_VERSION` set to the floor for the floor cell) where `mix.exs` changes, and commit it with that change; resolving compiles nothing. Only the drift report resolves fresh from upstream. Never write lock entries by hand.
- **Gate declaration.** `.github/covering.toml` declares the qualification gate job in `ci.yml` (`GATE_CLASS: edit-computable`; Work runs the same steps after its ref refusal): its `gate` commands, in order, are the gate steps that run off a hosted runner; run them before every push that starts `Work`. Every other gate step is listed under `[[ci_only]]` with its reason, because it runs mix, elixir or erl, or reads runner state, and those run only on hosted runners. A change to a gate step changes this file in the same commit.
- **Type check.** `mix dialyzer` and `MIX_ENV=test mix dialyzer`, in the same CI run.
- **Release battery.** The additional release commands in `CONTRIBUTING.md` run in CI's release-gates job and
  its mutation-battery shard jobs. No job may measure over 45 minutes or carry a limit over 90; a
  longer job is split into jobs, never given a looser limit.
- **Caches.** Every job restores Mix caches through `.github/actions/mix-cache`; only the `Cache warmer`
  workflow on the default branch saves them.
- **Landing.** CI runs the full suite on a candidate branch before `main` moves. A work branch lands whole: merge `origin/main` into it, push it so `Work` runs on that head, then run the landing tool with `--sha <head>`, so that `main` moves to the branch's own commit. `--pick` copies commits and leaves the branch unmerged, so it is only for a commit that is not on a branch.

## CI/CD and releases

This repository owns its CI, its publish workflow, its tags and its GitHub releases; its own
session releases them. The infrastructure session operates the hosts and shared runners and
publishes nothing. The organization's CI requirements for every product are binding here. Re-read
them, from the infrastructure repository's default branch, whenever you touch a workflow, a
Dockerfile, a release script or a secret.

- **Your part ends at the published release.** Land only through the landing tool. Publish only
  a landed, qualified default-branch commit, after the release coordinator's go-ahead and an
  exposure check that clears that commit's tree. Never print, test or handle a publish or CI
  key; the workflow's environment holds it. Never push an image by hand.
- **A landing ends with its cleanup.** A landing is not done until everything the change created
  is gone. In the same step that confirms the default branch moved, remove:
  - its work branch, on GitHub and locally (`git branch -d` succeeds, because the landed commits
    are on the default branch);
  - its worktree;
  - any Actions cache scoped to that branch;
  - every scratch ref, container, clone and temporary file it made.

  A branch that a rebuild replaces is deleted when the replacement is pushed, not when the
  replacement lands. The landing report lists what was removed. A child agent's final report
  lists every branch, ref, worktree, file and artifact it created, so the landing can remove
  them.
- **Publication.** Dispatch `publish.yml` from the default branch with the full qualified
  `release_commit`. The shared Hex action builds and records both archives during
  qualification. The upload job uses workload identity in environment `publish`; the
  organization API-read credential is used only for the collision check. The read-back job
  verifies the served archives and exports `release-assets`. The Published Livebooks job
  runs after read-back with the same actor restriction and no environment or key. Qualification
  uses only local package consumers. After read-back, create the annotated tag `baselabs_ash_onetime-v<version>` (the docs `source_ref`) on the release commit and
  create the GitHub release from that run's `release-assets`, with notes from the packaged
  changelog.
- **You write your own workflow changes; the infrastructure session reviews them.** Before landing a change to
  `.github/`, a Dockerfile, a release script or anything that touches a secret, send the
  infrastructure session the branch and head and wait for its review. Take any CI/CD, runner,
  box or key problem to the infrastructure session, never around it.
- **The box.** This repository is public and never uses the build box or its runners. Never list
  process arguments (no `ps` with `args` or `-f`, no `/proc/*/cmdline`; use
  `ps -eo pid,etimes,pcpu,comm`). A secret never appears on a command line, in a log or in a
  message; report an exposed one to the infrastructure session by where it sits, never by its value. Nothing that
  compiles or tests runs on the owner's workstation.
- **Messages to the infrastructure session:** one message per result, complete enough to act on without a reply.
  No acknowledgements and no status notes.
- Every brief given to a child agent carries these rules.
