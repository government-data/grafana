# AGENTS.md

Instructions for coding agents working in this repository
(`government-data/grafana`, public). Adapted from `superset`'s `AGENTS.md`
on 2026-11-30: the same way of working, for this repo.

## What this is

The `observability` module of Government Data, installed by quality-sdk:
Grafana, Loki, Mimir, Alloy and a Traefik gate, all third-party images
mirrored by digest; this repository ships their configuration, the
dashboards and the alerts.

The design lives in quality-sdk's decisions (0019, the observability
module; 0002 modules; 0009 what a module gets at `module add`; 0013
machine roles). **Decisions are internal: never committed, pushed or
published here.** Code comments may name a decision by number, never copy
its content.

## Before you change anything

1. **Find the decision and its step.** Read its **Decision** and
   **Implementation**: they name the files and the check that says a step
   is done.
2. **Follow the decision; do not redesign it in code.** If the code needs
   something the decision does not say, or contradicts it, stop and say so.
3. **Verify external behaviour first.** Before building on what Grafana,
   Loki, Mimir, Alloy or Traefik do, write or run a script in
   `tools/verify/` and record the result in the decision.

## Architecture patterns

- **No image of its own.** Configuration is files of the package, bind
  mounted read-only.
- **One uid**: every service runs as 10001, which owns the secrets and the
  module's copy of the machine certificate.
- **Inside the module, plain HTTP** on its own network; every hop that
  leaves it is TLS through a gate with a certificate of the installation's
  CA.
- **Alloy names no module**: it scrapes containers by their
  `qd.metrics.*` labels.
- **Dashboards and alerts are generated** from `definition/`; the files in
  `config/grafana/` are never edited by hand.

## Data rules

- **No personal data** in logs, fixtures, examples or documentation.
- **Secrets** never go in the repository, a log, a commit or an image.
- **Never real cloud accounts in development or tests.** `terraform
  apply`, mirroring and publishing are a person's.

## Language

**English only** in code, identifiers, file names, comments,
documentation, commit messages, pull requests and issues. The only Spanish
is text people read in the product in Spanish: the menu label, the
permissions' descriptions, and the dashboards' and alerts' Spanish
catalogue (`definition/locales/es.json`).

## Size limits

- **Shell script** 300, hard 600 lines; **JavaScript file** 400, hard 800.
- **A change**: at most about 400 diff lines without generated files.

## Checks before a commit

```sh
bash tools/check.sh
cargo test --manifest-path tools/manifest/Cargo.toml --locked
```

## Do not

- Do not add a service decision 0019 does not name.
- Do not give Grafana a PostgreSQL datasource.
- Do not weaken a test, a lint or a check to make it pass.

## Builds on this machine

One build or verification at a time on the whole machine; check
`pgrep -x rustc` and `pgrep -x cc1plus` first. Verification scripts name
everything `qs-verify-…` and remove it in a trap. If the load goes above 8,
stop your own work and tell the user.
