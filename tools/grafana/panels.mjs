// The panels of a dashboard (lib.mjs describes the definition): each type's
// look, its query (PromQL on Mimir, LogQL on Loki) and the per-language
// renames of its columns; their field config is in fields.mjs. Moved from
// the core's tools/grafana, without the app's charts and PostgreSQL
// (decision 0019, point 3).

import { labelKey, overrides, thresholds } from "./fields.mjs";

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
        options: {
          cellHeight: "sm",
          showHeader: true,
          // A pivoted table's rows by its first column; or by `sort`.
          ...(p.pivot ? { sortBy: [{ displayName: t(labelKey(p.pivot.row, p.columns[p.pivot.row])), desc: false }] } : {}),
          ...(p.sort ? { sortBy: [{ displayName: t(labelKey(p.sort[0], p.columns[p.sort[0]])), desc: p.sort[1] === "desc" }] } : {}),
        },
      };
    case "stat":
      return {
        fieldConfig: {
          defaults: {
            // Coloured by its thresholds (a share), or one colour, or the text's.
            color: p.thresholds ? { mode: "thresholds" } : { mode: "fixed", fixedColor: p.color ?? "text" },
            ...(p.thresholds ? { thresholds: thresholds(p.thresholds) } : {}),
            unit: p.unit ?? "short",
            ...(p.decimals !== undefined ? { decimals: p.decimals } : {}),
            ...(p.min !== undefined ? { min: p.min } : {}),
            ...(p.max !== undefined ? { max: p.max } : {}),
          },
          overrides: fieldOverrides,
        },
        options: {
          colorMode: p.thresholds || p.color ? "value" : "none",
          // `graph`: the value over the time range drawn under it (a card).
          graphMode: p.graph ? "area" : "none",
          justifyMode: "auto",
          orientation: "auto",
          reduceOptions: { calcs: ["lastNotNull"], fields: "", values: false },
          // Several series (a legend names them): each value with its name.
          textMode: typeof p.legend === "string" ? "value_and_name" : "value",
          ...(p.graph ? { text: { titleSize: 14, valueSize: 30 } } : {}),
        },
      };
    case "text":
      return { options: { content: t(`${p.title}.text`), mode: "markdown" } };
    case "alertlist":
      return { options: alertlist(p) };
    default:
      // `order: "asc"`: oldest first, a run's lines in the order they happened.
      return {
        options: {
          showTime: true,
          sortOrder: p.order === "asc" ? "Ascending" : "Descending",
          wrapLogMessage: true,
          ...(p.order === "asc" ? { showLabels: false, prettifyLogMessage: false, dedupStrategy: "none" } : {}),
        },
      };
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
  // A table reads a metric query once, over the time range (instant).
  return {
    datasource: datasources.loki,
    editorMode: "code",
    expr: p.logql,
    ...(p.legend ? { legendFormat: p.legend } : {}),
    queryType: p.type === "table" ? "instant" : "range",
    ...(p.type === "logs" ? { maxLines: 1000 } : {}),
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
  // `points`: more of them for a long range (a week in steps of minutes).
  if (p.type === "timeseries") out.maxDataPoints = p.points ?? 100;
  // Its own time range, the last `since` (`7d`), whatever the dashboard's;
  // its description says so (the header's note would cut a card's title).
  if (p.since) Object.assign(out, { timeFrom: p.since, hideTimeOverride: true });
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
 * column, which Grafana names `row\column`, is the column alias `row`.
 */
function transformations(p, t) {
  const columns = Object.entries(p.columns ?? {});
  if (!columns.length) return [];
  const steps = [];
  // A LogQL table: one series per label set, made one row each.
  if (p.logql) steps.push({ id: "labelsToFields", options: { mode: "columns" } }, { id: "merge", options: {} });
  // A column holding epoch milliseconds (`time: true`) shown as a time, in
  // the dashboard's time zone.
  const times = columns.filter(([, s]) => s?.time).map(([a]) => a);
  if (times.length) {
    steps.push({
      id: "convertFieldType",
      options: {
        conversions: times.flatMap((a) => [
          { targetField: a, destinationType: "number" },
          { targetField: a, destinationType: "time" },
        ]),
      },
    });
  }
  const name = (alias) => (p.pivot && alias === p.pivot.row ? `${alias}\\${p.pivot.column}` : alias);
  if (p.pivot) {
    steps.push({
      id: "groupingToMatrix",
      options: { columnField: p.pivot.column, rowField: p.pivot.row, valueField: "Value" },
    });
  }
  const renameByName = Object.fromEntries(columns.map(([a, s]) => [name(a), t(labelKey(a, s))]));
  // A pivoted or LogQL table's columns in the order given (labels come sorted).
  const indexByName = p.pivot || p.logql ? Object.fromEntries(columns.map(([a], i) => [name(a), i])) : {};
  const excludeByName =
    p.type === "table" && p.promql ? { Time: true } : p.type === "table" && p.logql ? { Time: true, Value: true } : {};
  steps.push({ id: "organize", options: { excludeByName, indexByName, renameByName } });
  return steps;
}
