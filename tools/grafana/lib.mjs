// Builds Grafana dashboards from the single definition in definition/
// (dashboards.json, the PromQL in queries/<slug>/, the catalogues in
// locales/): pure functions, no I/O; dashboards.mjs reads the files and
// writes the result. Moved from the core's tools/grafana (decision 0019,
// point 9), without what read PostgreSQL (point 3).
//
// The definition (dashboards.json):
//   languages     the catalogues to build, one folder per language
//   datasources   name → { type, uid }, as provisioned (loki, mimir)
//   variables     name → { kind: "query", datasource, query, multi, all, hide }
//                 | { kind: "textbox" }. A query variable offers All
//                 unless `all: false`; on Mimir the query is PromQL's
//                 `label_values(...)` (variables.mjs)
//   dashboards    [{ slug, folder, tags, time, variables, panels }]; a
//                 variable is a library name or { name, multi, all, hide }
//                 overriding those for this dashboard
//   panel         { type, title, w, h, and one of promql: "<file>" (in
//                 queries/<slug>/, on Mimir), logql: "<expr>" (on Loki), or
//                 none for a text or alert list panel; type is timeseries
//                 (style "bars" stacked, the default, "lines" or "area"), table,
//                 stat (graph: its value over time under it; color, or
//                 thresholds [[value, colour]…], min, max), text, logs or
//                 alertlist (Grafana's alerts whose
//                 labels match `labels`, a matcher that may use the
//                 variables); unit and decimals; legend: a legend format
//                 (`{{service}}`); columns: { alias: width | null |
//                 { w, unit, decimals } } renamed per language; series:
//                 { name: { label, unit, color, min, max, right } } a chart's
//                 series by the name its legend gives (`1-used`: the
//                 query names them in the order they stack and list); values: true, the
//                 legend a table of each one's last and highest; style
//                 "area" stacks them; repeat: a variable, one panel per value;
//                 pivot: { row, column } a PromQL table's one row per value
//                 of the label `row`, one column per value of `column`;
//                 a LogQL table reads its metric query once (instant), a
//                 row per label set, its columns the labels; sort:
//                 [column, "asc" | "desc"] a table's order; a column's
//                 link: { title, url } a data link on each value; time:
//                 true, a column of epoch milliseconds shown as a time; order:
//                 "asc" a logs panel's oldest line first; since: its own
//                 time range, the last `7d`, whatever the dashboard's;
//                 points: a chart's most points (100 by default) }
//   row           { type: "row", title, open, panels, repeat }: after every
//                 other panel, holding its own; repeat: a variable, the row
//                 once for each of its values
// Every string a person reads is a key of locales/<language>.json:
// `folder` (or the dashboard's own folder key), `<slug>.title`, the panel
// titles, `<title>.text` for a text panel, `variables.<name>`,
// `columns.<alias>` and `description`.

import { labelKey, panel } from "./panels.mjs";
import { checkVariable, variable, variableName } from "./variables.mjs";

export { ALL } from "./variables.mjs";

/** Grafana 13.2.5's latest dashboard schema (its migrator's last step). */
export const SCHEMA_VERSION = 42;
const GRID = 24;
const PANEL_TYPES = new Set(["timeseries", "table", "stat", "text", "logs", "alertlist", "row"]);
/** The panel types that read no query. */
const NO_QUERY = new Set(["text", "alertlist"]);

/** Fails unless every catalogue has the same keys. */
export function checkCatalogues(catalogues) {
  const [first, ...rest] = Object.keys(catalogues);
  const keys = new Set(Object.keys(catalogues[first]));
  for (const lang of rest) {
    const other = new Set(Object.keys(catalogues[lang]));
    const missing = [...keys].filter((k) => !other.has(k));
    const extra = [...other].filter((k) => !keys.has(k));
    if (missing.length || extra.length) {
      throw new Error(
        `catalogues ${first} and ${lang} differ: only in ${first}: ${missing.join(", ") || "none"}; ` +
          `only in ${lang}: ${extra.join(", ") || "none"}`,
      );
    }
  }
}

/** The keys and query files a definition refers to, failing on a malformed panel. */
export function references(def) {
  const keys = new Set(["description"]);
  const files = new Set();
  for (const name of Object.keys(def.variables)) keys.add(`variables.${name}`);
  for (const d of def.dashboards) {
    keys.add(d.folder ?? "folder");
    keys.add(`${d.slug}.title`);
    for (const v of d.variables ?? []) checkVariable(v, def.variables, d.slug);
    const names = new Set((d.variables ?? []).map(variableName));
    // Rows come after every other panel; each holds its own panels.
    const first = d.panels.findIndex((p) => p.type === "row");
    if (first >= 0 && d.panels.slice(first).some((p) => p.type !== "row")) {
      throw new Error(`${d.slug}: rows only after every other panel`);
    }
    for (const p of d.panels.flatMap((x) => [x, ...(x.panels ?? [])])) {
      const where = `${d.slug}: panel ${p.title}`;
      if (!PANEL_TYPES.has(p.type)) throw new Error(`${where}: unknown type ${p.type}`);
      for (const v of [p.repeat, p.follow].filter(Boolean)) {
        if (!names.has(v)) throw new Error(`${where}: no variable ${v}`);
      }
      if (p.type === "row") {
        keys.add(p.title);
        continue;
      }
      if (p.sql || p.sqlText) throw new Error(`${where}: no PostgreSQL here (decision 0019)`);
      const sources = [p.promql, p.logql].filter(Boolean).length;
      if (sources !== (NO_QUERY.has(p.type) ? 0 : 1)) {
        throw new Error(`${where}: needs exactly one of promql or logql (none for text)`);
      }
      if ((p.type === "alertlist") !== Boolean(p.labels)) {
        throw new Error(`${where}: an alert list, and only one, has labels`);
      }
      if (!(p.w > 0 && p.w <= GRID && p.h > 0)) throw new Error(`${where}: bad size`);
      if (p.style && !["bars", "lines", "area"].includes(p.style)) throw new Error(`${where}: unknown style ${p.style}`);
      if (p.values && p.type !== "timeseries") throw new Error(`${where}: values are a chart's`);
      if (p.series && !["timeseries", "stat"].includes(p.type)) throw new Error(`${where}: series are a chart's or a stat's`);
      if (p.pivot && !(p.type === "table" && p.promql && p.columns?.[p.pivot.row] !== undefined)) {
        throw new Error(`${where}: a pivot is a PromQL table's { row, column }, its row a column`);
      }
      keys.add(p.title);
      if (p.type === "text") keys.add(`${p.title}.text`);
      if (p.promql) files.add(`${d.slug}/${p.promql}`);
      for (const [alias, spec] of Object.entries(p.columns ?? {})) {
        keys.add(labelKey(alias, spec));
        for (const key of Object.values(spec?.values ?? {})) keys.add(key);
        if (spec?.link) keys.add(spec.link.title);
      }
      if (p.sort && !(p.type === "table" && p.columns?.[p.sort[0]] !== undefined && ["asc", "desc"].includes(p.sort[1]))) {
        throw new Error(`${where}: sort is a table's [column, "asc" | "desc"]`);
      }
      if (p.order && !(p.type === "logs" && p.order === "asc")) throw new Error(`${where}: order "asc" is a logs panel's`);
      if (p.points && !(p.type === "timeseries" && Number.isInteger(p.points) && p.points > 0)) {
        throw new Error(`${where}: points is a chart's whole number`);
      }
      if (p.since && !/^[1-9][0-9]*[mhdw]$/.test(p.since)) throw new Error(`${where}: since is a range like 7d`);
      for (const key of p.description ?? []) keys.add(key);
      for (const spec of Object.values(p.series ?? {})) keys.add(spec.label);
    }
  }
  return { keys, files };
}

/** Fails if a key the definition uses is missing from a catalogue. */
export function checkKeys(keys, catalogues) {
  for (const [lang, catalogue] of Object.entries(catalogues)) {
    const missing = [...keys].filter((k) => typeof catalogue[k] !== "string");
    if (missing.length) throw new Error(`catalogue ${lang} lacks: ${missing.join(", ")}`);
  }
}

/**
 * Grid positions from `top`: panels flow left to right and wrap at 24
 * columns; a row starts a line of its own, its panels below it.
 */
function layout(panels, top = 0) {
  let x = 0;
  let y = top;
  let row = 0;
  return panels.map((p) => {
    if (x + p.w > GRID || p.type === "row") {
      x = 0;
      y += row;
      row = 0;
    }
    const pos = { h: p.h, w: p.w, x, y };
    x += p.w;
    row = Math.max(row, p.h);
    return pos;
  });
}

/** The panels with their ids and positions, a row's own after it. */
function placed(panels, ctx) {
  let id = 0;
  const positions = layout(panels);
  // Rows stack below the other panels, each as tall as its own.
  const flat = positions.filter((_, i) => panels[i].type !== "row");
  let top = Math.max(0, ...flat.map((q) => q.y + q.h));
  return panels
    .map((p, i) => {
      if (p.type !== "row") return [panel(p, ++id, positions[i], ctx)];
      const own = layout(p.panels, top);
      const out = {
        id: ++id,
        type: "row",
        title: ctx.t(p.title),
        gridPos: { ...positions[i], y: top },
        // `repeat`: the row and its panels once for each value of the
        // variable (its title may name it, `${node}`).
        ...(p.repeat ? { repeat: p.repeat } : {}),
      };
      const inner = p.panels.map((q, j) => panel(q, ++id, { ...own[j], y: own[j].y + 1 }, ctx));
      top += 1 + Math.max(0, ...own.map((q) => q.y + q.h - top));
      // An open row's panels follow it; a collapsed one holds them.
      if (p.open) return [{ ...out, collapsed: false, panels: [] }, ...inner];
      return [{ ...out, collapsed: true, panels: inner }];
    })
    .flat();
}

/** One dashboard in one language. */
export function dashboard(d, lang, { def, t, queryOf }) {
  const uid = `qd-${d.slug}-${lang}`;
  if (uid.length > 40) throw new Error(`uid ${uid} is longer than 40 characters`);
  const ctx = { t, queryOf, datasources: def.datasources, slug: d.slug, lang };
  return {
    annotations: {
      list: [
        {
          builtIn: 1,
          datasource: { type: "grafana", uid: "-- Grafana --" },
          enable: true,
          hide: true,
          iconColor: "rgba(0, 211, 255, 1)",
          name: "Annotations & Alerts",
          type: "dashboard",
        },
      ],
    },
    description: t("description"),
    editable: false,
    fiscalYearStartMonth: 0,
    graphTooltip: 1,
    id: null,
    links: [],
    panels: placed(d.panels, ctx),
    refresh: "",
    schemaVersion: SCHEMA_VERSION,
    tags: d.tags ?? [],
    templating: {
      list: (d.variables ?? []).map((v) => variable(v, def.variables, t, def.datasources)),
    },
    time: { from: d.time ?? "now-7d", to: "now" },
    timepicker: d.timepicker === false ? { hidden: true } : {},
    // Empty: Grafana's default, the platform's time zone (the entrypoint's
    // GF_DATE_FORMATS_DEFAULT_TIMEZONE from the agent's QD_TIMEZONE).
    timezone: "",
    title: t(`${d.slug}.title`),
    uid,
    weekStart: "",
  };
}
