// Writes the module's Grafana dashboards from their single definition, one
// folder per language:
//   node tools/grafana/dashboards.mjs        (npm run gen:grafana)
// Reads definition/ (dashboards.json, the PromQL in queries/<slug>/, the
// catalogues in locales/; the format is described in lib.mjs) and rewrites
// every subdirectory of config/grafana/dashboards. The output is
// deterministic, so `npm run check:grafana` can compare it with git.
// Directories 755 and files 644: Grafana reads them as uid 10001.

import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { checkCatalogues, checkKeys, dashboard, references } from "./lib.mjs";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
const source = path.join(root, "definition");
const target = path.join(root, "config/grafana/dashboards");

const readJson = (file) => JSON.parse(fs.readFileSync(file, "utf8"));

function load() {
  const def = readJson(path.join(source, "dashboards.json"));
  const catalogues = Object.fromEntries(
    def.languages.map((lang) => [lang, readJson(path.join(source, "locales", `${lang}.json`))]),
  );
  checkCatalogues(catalogues);
  const { keys, files } = references(def);
  checkKeys(keys, catalogues);
  const queries = new Map();
  for (const file of files)
    queries.set(file, fs.readFileSync(path.join(source, "queries", file), "utf8").trim());
  const present = fs
    .readdirSync(path.join(source, "queries"), { recursive: true })
    .filter((f) => f.endsWith(".promql") || f.endsWith(".sql"))
    .map((f) => f.split(path.sep).join("/"));
  const unused = present.filter((f) => !files.has(f));
  if (unused.length) throw new Error(`query files no panel uses: ${unused.join(", ")}`);
  return { def, catalogues, queries };
}

/** The folder name must be a single path segment Grafana can show as is. */
function folderName(title) {
  if (!title || title.includes("/") || title.startsWith("."))
    throw new Error(`bad folder title: ${title}`);
  return title;
}

function main() {
  const { def, catalogues, queries } = load();
  const output = new Map();
  for (const lang of def.languages) {
    const t = (key) => catalogues[lang][key];
    for (const d of def.dashboards) {
      const folder = folderName(t(d.folder ?? "folder"));
      const json = dashboard(d, lang, { def, t, queryOf: (f) => queries.get(f) });
      output.set(path.join(folder, `${d.slug}.json`), `${JSON.stringify(json, null, 2)}\n`);
    }
  }
  fs.mkdirSync(target, { recursive: true });
  for (const entry of fs.readdirSync(target, { withFileTypes: true })) {
    if (entry.isDirectory()) fs.rmSync(path.join(target, entry.name), { recursive: true });
  }
  for (const [file, text] of [...output].sort(([a], [b]) => (a < b ? -1 : 1))) {
    const dir = path.join(target, path.dirname(file));
    fs.mkdirSync(dir, { recursive: true });
    fs.chmodSync(dir, 0o755);
    fs.writeFileSync(path.join(target, file), text);
    fs.chmodSync(path.join(target, file), 0o644);
    console.log(`wrote ${path.relative(root, path.join(target, file))}`);
  }
}

try {
  main();
} catch (e) {
  console.error(`grafana dashboards: ${e.message}`);
  process.exit(1);
}
