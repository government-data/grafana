// The panels of a dashboard (lib.mjs describes the definition): each type's
// look, its query (PromQL on Mimir, LogQL on Loki) and the per-language
// renames of its columns; their field config is in fields.mjs. Moved from
// the core's tools/grafana, without the app's charts and PostgreSQL
// (decision 0019, point 3).

import { labelKey, overrides } from "./fields.mjs";

export { labelKey } from "./fields.mjs";

/** A chart's look by its style: lines, stacked areas (a resource's used and free) or stacked bars. */
const STYLES = {
  lines: { drawStyle: "line", fillOpacity: 0, lineWidth: 1, showPoints: "always", spanNulls: true },
  area: {
    drawStyle: "line",
    fillOpacity: 35,
    lineWidth: 1,
    showPoints: "never",
    spanNulls: true,
    stacking: { group: "A", mode: "normal" },
  },
  bars: { drawStyle: "bars", fillOpacity: 80, lineWidth: 1, stacking: { group: "A", mode: "normal" } },
};

function timeseries(p) {
  return {
    custom: STYLES[p.style ?? "bars"],
    // A value that can be negative (a clock's offset) has no floor.
    ...(p.signed ? {} : { min: 0 }),
    unit: p.unit ?? "short",
    ...(p.decimals !== undefined ? { decimals: p.decimals } : {}),
  };
}

/** Options and field config of each panel type. */
function look(p, t) {
  // `legend: false`: one series, named by the title; no legend. `values`:
  // a table, each series' last and highest value beside its name.
  const legend = p.values
    ? { calcs: ["lastNotNull", "max"], displayMode: "table", placement: "bottom", showLegend: true }
    : { calcs: [], displayMode: "list", placement: "bottom", showLegend: p.legend !== false };
  const fieldOverrides = overrides(p, t);
  switch (p.type) {
    case "timeseries":
      return {
        fieldConfig: { defaults: timeseries(p), overrides: fieldOverrides },
        options: { legend, tooltip: { mode: "multi", sort: "desc" } },
      };
    case "table":
      return {
        fieldConfig: { defaults: { custom: { filterable: true } }, overrides: fieldOverrides },
        options: { cellHeight: "sm", showHeader: true },
      };
    case "stat":
      return {
        fieldConfig: {
          defaults: {
            color: { mode: "fixed", fixedColor: "text" },
            unit: p.unit ?? "short",
            ...(p.decimals !== undefined ? { decimals: p.decimals } : {}),
          },
          overrides: fieldOverrides,
        },
        options: {
          colorMode: "none",
          graphMode: "none",
          justifyMode: "auto",
          orientation: "auto",
          reduceOptions: { calcs: ["lastNotNull"], fields: "", values: false },
          // Several series (a legend names them): each value with its name.
          textMode: typeof p.legend === "string" ? "value_and_name" : "value",
        },
      };
    case "text":
      return { options: { content: t(`${p.title}.text`), mode: "markdown" } };
    case "alertlist":
      return { options: alertlist(p) };
    default:
      return { options: { showTime: true, sortOrder: "Descending", wrapLogMessage: true } };
  }
}

/** Grafana's alerts whose labels match `p.labels`, active or not normal. */
function alertlist(p) {
  return {
    alertInstanceLabelFilter: p.labels,
    alertName: "",
    dashboardAlerts: false,
    groupBy: [],
    groupMode: "default",
    maxItems: 20,
    showInactiveAlerts: false,
    sortOrder: 1,
    stateFilter: { error: true, firing: true, noData: true, normal: false, pending: true },
    viewMode: "list",
  };
}

function target(p, query, datasources) {
  if (p.promql) {
    return {
      datasource: datasources.mimir,
      editorMode: "code",
      expr: query,
      ...(typeof p.legend === "string" ? { legendFormat: p.legend } : {}),
      ...(p.type === "table" ? { format: "table", instant: true, range: false } : { range: true }),
      refId: "A",
    };
  }
  return {
    datasource: datasources.loki,
    editorMode: "code",
    expr: p.logql,
    ...(p.legend ? { legendFormat: p.legend } : {}),
    queryType: "range",
    refId: "A",
  };
}

/** One panel, its texts in the catalogue's language. */
export function panel(p, id, gridPos, ctx) {
  const { t, queryOf, datasources, slug } = ctx;
  const { fieldConfig, options } = look(p, t);
  const out = { id, type: p.type, title: t(p.title), gridPos };
  if (p.type === "alertlist") {
    out.datasource = { type: "datasource", uid: "grafana" };
  } else if (p.type !== "text") {
    out.datasource = p.promql ? datasources.mimir : datasources.loki;
    out.targets = [target(p, p.promql && queryOf(`${slug}/${p.promql}`), datasources)];
  }
  if (p.type === "timeseries") out.maxDataPoints = 100;
  // One panel for each value of the variable, side by side.
  if (p.repeat) Object.assign(out, { repeat: p.repeat, repeatDirection: "h", maxPerRow: 4 });
  if (fieldConfig) out.fieldConfig = fieldConfig;
  out.options = options;
  const steps = transformations(p, t);
  if (steps.length) out.transformations = steps;
  if (p.description?.length) out.description = p.description.map((k) => t(k)).join(" ");
  return out;
}

/** A table's columns renamed, the series' time hidden. */
function transformations(p, t) {
  const columns = Object.entries(p.columns ?? {});
  if (!columns.length) return [];
  const renameByName = Object.fromEntries(columns.map(([a, s]) => [a, t(labelKey(a, s))]));
  const excludeByName = p.type === "table" && p.promql ? { Time: true } : {};
  return [{ id: "organize", options: { excludeByName, indexByName: {}, renameByName } }];
}
