//! The module's `module.yaml`, parsed and validated by quality-sdk's
//! `module-manifest`: the manifest an installation's agent reads from the
//! package (decision 0019, point 2).

use module_manifest::Manifest;

fn manifest() -> Manifest {
    let path = concat!(env!("CARGO_MANIFEST_DIR"), "/../../module.yaml");
    let text = std::fs::read_to_string(path).unwrap();
    Manifest::parse(&text).unwrap()
}

#[test]
fn module_yaml_is_a_valid_manifest_named_observability() {
    let m = manifest();
    assert_eq!(m.name, "observability");
    assert_eq!(m.secrets.uid, 10001);
}

#[test]
fn grafana_is_routed_at_grafana_and_signs_people_in() {
    let m = manifest();
    let route = m.route.clone().unwrap();
    assert_eq!(
        (route.path.as_str(), route.service.as_str(), route.port),
        ("/grafana", "gate", 3000)
    );
    assert_eq!(m.auth, Some(module_manifest::Auth::Oidc));
    let menu = m.menu.clone().unwrap();
    assert_eq!(menu.requires.as_deref(), Some("observability:View"));
    assert_eq!(
        (menu.label.en.as_str(), menu.label.es.as_str()),
        ("Monitoring", "Monitorización")
    );
}

#[test]
fn it_provides_metrics_with_the_query_s_host_prefix_and_path() {
    let m = manifest();
    let caps = &m.provides.capabilities;
    assert_eq!(caps.len(), 1);
    assert_eq!((caps[0].name.as_str(), caps[0].version), ("metrics", 1));
    assert_eq!(caps[0].properties["host-prefix"], "mimir");
    assert_eq!(caps[0].properties["query-path"], "/prometheus");
}

#[test]
fn it_requires_the_lake_with_two_stores() {
    let m = manifest();
    assert_eq!(m.stores().collect::<Vec<_>>(), ["logs", "metrics"]);
    assert_eq!(
        module_manifest::store_bucket(&m.name, "logs"),
        "qd-store-observability-logs"
    );
}

#[test]
fn alloy_and_its_otlp_gate_run_on_every_machine_and_the_gate_has_two_internal_hosts() {
    let m = manifest();
    assert_eq!(m.every_machine().unwrap().services, ["alloy", "otlp-gate"]);
    let hosts: Vec<_> = m
        .internal_hosts
        .iter()
        .map(|h| (h.prefix.as_str(), h.service.as_str(), h.port))
        .collect();
    assert_eq!(hosts, [("mimir", "gate", 8443), ("loki", "gate", 8444)]);
}

#[test]
fn prepare_runs_once_and_the_six_services_stay_up() {
    let m = manifest();
    assert_eq!(
        m.health.services,
        ["grafana", "loki", "mimir", "alloy", "gate", "otlp-gate"]
    );
    assert_eq!(m.health.oneshot, ["prepare"]);
}

#[test]
fn only_grafana_s_database_is_critical() {
    let m = manifest();
    let critical: Vec<_> = m
        .data
        .volumes
        .iter()
        .filter(|v| v.critical)
        .map(|v| v.name.as_str())
        .collect();
    assert_eq!(critical, ["grafana-data"]);
}
