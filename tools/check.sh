#!/bin/bash
# The repository's checks, run by CI and before every commit (AGENTS.md):
# shell scripts with shellcheck, YAML and JSON parsed, every script the
# compose mounts as an entrypoint executable, and the size limits (a shell
# script at most 600 lines, a JavaScript file 800). Needs bash, yq, jq and
# the shell linter (CI has them; locally the linter is skipped with a note
# when absent).
set -u
cd "$(dirname "$0")/.." || exit 1
FAILED=0
fail() { printf '[FAIL] %s\n' "$*"; FAILED=1; }

# NUL-separated: the dashboards' folders have spaces and non-ASCII names.
mapfile -d '' -t SH < <(git ls-files -z '*.sh')
mapfile -d '' -t YML < <(git ls-files -z '*.yml' '*.yaml')
mapfile -d '' -t JSON < <(git ls-files -z '*.json')
mapfile -d '' -t JS < <(git ls-files -z '*.mjs')

if command -v shellcheck >/dev/null; then
  [ "${#SH[@]}" -eq 0 ] || shellcheck -x "${SH[@]}" || fail "shellcheck"
else
  echo "[NOTE] shellcheck not installed: skipped"
fi
for f in "${YML[@]}"; do
  yq -e '.' "$f" >/dev/null || fail "$f is not valid YAML"
done
for f in "${JSON[@]}"; do
  jq -e '.' "$f" >/dev/null || fail "$f is not valid JSON"
done
for f in "${SH[@]}"; do
  [ -x "$f" ] || fail "$f is not executable"
  n=$(wc -l <"$f"); [ "$n" -le 600 ] || fail "$f: $n lines (hard limit 600)"
done
for f in "${JS[@]}"; do
  n=$(wc -l <"$f"); [ "$n" -le 800 ] || fail "$f: $n lines (hard limit 800)"
done

[ "$FAILED" = 0 ] && echo "checks: OK" || exit 1
