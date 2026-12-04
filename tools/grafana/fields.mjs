// The field config of a panel (lib.mjs describes the definition): each
// column's unit, decimals, value texts, colour and thresholds by the name it
// is shown with. Moved from the core's tools/grafana, without the app's
// charts' computed fields and links (decision 0019, point 3).

/** A column spec: a width (or null), or { w, unit, decimals, … }. */
const columnSpec = (spec) => (spec !== null && typeof spec === "object" ? spec : { w: spec });

/** The catalogue key a column is named by. */
export const labelKey = (alias, spec) => columnSpec(spec).label ?? `columns.${alias}`;

/** A value mapping from [value, text] pairs, and "" (an empty value) to its text. */
function valueMapping(pairs, empty) {
  const out = [];
  const options = pairs.map(([v, text], index) => [v, { index, text }]);
  if (options.length) out.push({ type: "value", options: Object.fromEntries(options) });
  for (const match of empty ? ["empty", "null"] : []) {
    out.push({ type: "special", options: { match, result: { text: empty } } });
  }
  return out;
}

/** A value mapping from the keys of a column's values; "" is an empty value. */
export function mappings(values, t) {
  const { "": empty, ...rest } = values;
  const pairs = Object.entries(rest).map(([v, key]) => [v, t(key)]);
  return valueMapping(pairs, empty && t(empty));
}

/** Thresholds from [value, colour] steps, the first's value null (the base). */
export const thresholds = (steps) => ({
  mode: "absolute",
  steps: steps.map(([value, color]) => ({ color, value })),
});

/** A column's own field properties beyond its width. */
function properties(spec, t) {
  const { unit, decimals, min, max, bar, values, color } = spec;
  const out = [];
  if (unit) out.push({ id: "unit", value: unit });
  if (decimals !== undefined) out.push({ id: "decimals", value: decimals });
  if (min !== undefined) out.push({ id: "min", value: min });
  if (max !== undefined) out.push({ id: "max", value: max });
  if (bar) out.push({ id: "custom.cellOptions", value: { type: "gauge", mode: "basic" } });
  if (values) out.push({ id: "mappings", value: mappings(values, t) });
  if (color) out.push({ id: "color", value: { mode: "fixed", fixedColor: color } });
  if (spec.thresholds) {
    out.push({ id: "color", value: { mode: "thresholds" } });
    out.push({ id: "thresholds", value: thresholds(spec.thresholds) });
  }
  return out;
}

/** Field overrides by the renamed column: width, unit, decimals, values. */
export function overrides(p, t) {
  const out = [];
  for (const [alias, raw] of Object.entries(p.columns ?? {})) {
    const spec = columnSpec(raw);
    const props = properties(spec, t);
    if (spec.w && p.type === "table") props.unshift({ id: "custom.width", value: spec.w });
    if (props.length) {
      out.push({ matcher: { id: "byName", options: t(labelKey(alias, raw)) }, properties: props });
    }
  }
  return out;
}
