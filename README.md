# observability

The monitoring module of Government Data: Grafana with Loki (logs), Mimir
(metrics) and Alloy (their collector, on every machine). An installation
adds it with quality-sdk's agent (`qd module add observability`); it then
appears in the menu as _Monitoring_ for whoever holds `observability:View`.

## What it runs

| Service | Where | What |
| --- | --- | --- |
| `grafana` | master | Dashboards, log search and alerts under `/grafana`; signs people in with the installation's OIDC provider. |
| `loki` | master | The logs, kept in the lake's store `logs`. |
| `mimir` | master | The metrics, kept in the lake's store `metrics`. |
| `gate` | master | Traefik: every machine's pushes to `loki.<internal>` and `mimir.<internal>`; Mimir reads for role `app` only; the `/grafana` route in front of Grafana, which sends a first sign-in Grafana lost to a race through the sign-in again. Its healthcheck asks Loki's and Mimir's `/ready` through it; stuck (no answer, or its watcher gone) it is killed and Docker starts it again. |
| `alloy` | every machine | Host metrics, every compose container's logs, and the metrics of containers labelled `qd.metrics.port`. |
| `otlp-gate` | every machine | Traefik in front of Alloy's OTLP receiver (revoked certificates refused); the same healthcheck through it to the receiver. |
| `prepare` | master, once per start | Writes Loki's and Mimir's configuration with their stores' keys. |

Every image is a third-party one mirrored by digest into the module's ECR
repositories; this repository builds none. Its configuration is files of
the package, mounted read-only (`config/`).

## Layout

- `module.yaml`: what the module asks of the installation (route, sign-in,
  permissions, the `lake` stores, `metrics` it provides, Alloy on every
  machine, the gate's internal hosts).
- `compose.yml`: what the agent runs.
- `config/`: Grafana, Loki, Mimir, Alloy and the gate.
- `definition/`, `tools/grafana/`: the dashboards and alerts, defined once
  and generated into `config/grafana/`: the dashboards in Spanish only,
  the alerts in Spanish and English.
- `tools/manifest/`: `module.yaml` checked by quality-sdk's own parser.
- `tools/verify/`: scripts that check external behaviour on throwaway
  containers.

## Checks

```sh
bash tools/check.sh
cargo test --manifest-path tools/manifest/Cargo.toml --locked
```

## Who may do what

| Policy | Actions | In Grafana |
| --- | --- | --- |
| `observability:Viewers` | `observability:View` | Viewer: dashboards and alerts |
| `observability:Editors` | `+ observability:Edit` | Editor: also Explore (log search, ad hoc queries) |
| `observability:Administrators` | `+ observability:Administer` | Admin |

A person with none of them cannot sign in to Grafana.

## Licence

MIT.
