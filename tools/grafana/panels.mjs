// The panels of a dashboard (lib.mjs describes the definition): each type's
// look, its query (PromQL on Mimir, LogQL on Loki) and the per-language
// renames of its columns; their field config is in fields.mjs. Moved from
// the core's tools/grafana, without the app's charts and PostgreSQL
// (decision 0019, point 3).

import { labelKey, mappings, overrides, thresholds } from "./fields.mjs";

export { labelKey } from "./fields.mjs";

function timeseries(p) {
  const lines = p.style === "lines";
  return {
    custom: lines
      ? { drawStyle: "line", fillOpacity: 0, lineWidth: 1, showPoints: "always", spanNulls: true }
      : {
          drawStyle: "bars",
          fillOpacity: 80,
          lineWidth: 1,
          stacking: { group: "A", mode: "normal" },
        },
    // A value that can be negative (a clock's offset) has no floor.
    ...(p.signed ? {} : { min: 0 }),
    unit: p.unit ?? "short",
  };
}

/** Options and field config of each panel type. */
function look(p, t) {
  // `legend: false`: one series, named by the title; no legend.
  const legend = { calcs: [], displayMode: "list", placement: "bottom", showLegend: p.legend !== false };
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
        options: {
          cellHeight: "sm",
          showHeader: true,
          // A pivoted table's rows by its first column.
          ...(p.pivot ? { sortBy: [{ displayName: t(labelKey(p.pivot.row, p.columns[p.pivot.row])), desc: false }] } : {}),
        },
      };
    case "stat":
      return {
        fieldConfig: {
          defaults: {
            color: { mode: "fixed", fixedColor: "text" },
            unit: p.unit ?? "short",
            ...(p.decimals !== undefined ? { decimals: p.decimals } : {}),
            // A state's texts (`values`) and colours (`thresholds`).
            ...(p.values ? { mappings: mappings(p.values, t) } : {}),
            ...(p.thresholds ? { color: { mode: "thresholds" }, thresholds: thresholds(p.thresholds) } : {}),
          },
          overrides: fieldOverrides,
        },
        options: {
          // Coloured by thresholds, its own or a column's (a usage).
          colorMode: p.thresholds || Object.values(p.columns ?? {}).some((c) => c?.thresholds) ? "value" : "none",
          graphMode: "none",
          justifyMode: "auto",
          // A pivoted stat: one line per value, its name left (a resource's card).
          orientation: p.pivot ? "horizontal" : "auto",
          reduceOptions: { calcs: ["lastNotNull"], fields: "", values: false },
          // Several series (a legend names them): each value with its name.
          textMode: typeof p.legend === "string" || p.pivot ? "value_and_name" : "value",
          // One size for every stat's names and values, whatever its count.
          text: { titleSize: 14, valueSize: 24 },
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
      ...(p.type === "table" || p.pivot ? { format: "table", instant: true, range: false } : { range: true }),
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

/**
 * A table's columns renamed and in their order, the series' time hidden. A
 * pivoted table ({ row, column }) first makes one row per value of the
 * label `row` and one column per value of the label `column`; its first
 * column, which Grafana names `row\column`, is the column alias `row` (a
 * stat's values are the other columns of its one row).
 */
function transformations(p, t) {
  const columns = Object.entries(p.columns ?? {});
  if (!columns.length) return [];
  const steps = [];
  const name = (alias) => (p.pivot && alias === p.pivot.row ? `${alias}\\${p.pivot.column}` : alias);
  if (p.pivot) {
    steps.push({
      id: "groupingToMatrix",
      options: { columnField: p.pivot.column, rowField: p.pivot.row, valueField: "Value" },
    });
  }
  const renameByName = Object.fromEntries(columns.map(([a, s]) => [name(a), t(labelKey(a, s))]));
  const indexByName = p.pivot ? Object.fromEntries(columns.map(([a], i) => [name(a), i])) : {};
  const excludeByName = p.type === "table" && p.promql ? { Time: true } : {};
  // A pivoted stat shows its values alone, not the row's name.
  if (p.pivot && p.type !== "table") excludeByName[name(p.pivot.row)] = true;
  steps.push({ id: "organize", options: { excludeByName, indexByName, renameByName } });
  return steps;
}
