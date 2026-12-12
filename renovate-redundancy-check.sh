#!/usr/bin/env bash
# renovate-redundancy-check.sh
#
# Finds settings in repository Renovate configs that the org-inherited config
# already provides. Duplicates matter most for mergeable arrays
# (extends -> customManagers/packageRules), because Renovate concatenates
# them without de-duplication, so the same manager or rule runs twice.
#
# Checks per repo config:
#   1. extends entries that the org config also extends
#   2. customManagers entries identical to one in the org config
#   3. packageRules entries identical to one in the org config
#   4. other top-level keys whose value equals the org config's value
#
# Usage:
#   Local files:  renovate-redundancy-check.sh -c org-inherited-config.json renovate.json [more.json ...]
#   All repos:    renovate-redundancy-check.sh -c org-inherited-config.json -o <owner>
#
# Options:
#   -c FILE   org-inherited config (default: ./org-inherited-config.json)
#   -o OWNER  scan every non-archived, non-fork repo of OWNER (user or org) via `gh api`
#   -i REPO   ignore this repo name in -o mode (repeatable), e.g. -i renovate-config
#   -h        help
#
# Requires: bash, jq; plus gh (authenticated, e.g. GH_TOKEN) for -o mode.
# Exit codes: 0 = clean, 1 = redundancies found, 2 = usage/runtime error.
#
# Limits: compares the configs as written. It does not expand presets
# (e.g. it can't tell that "config:recommended" already contains some other
# preset). JSON5 configs (renovate.json5) and comments are skipped with a warning.

set -euo pipefail

org_file="./org-inherited-config.json"
owner=""
ignore=()

usage() { sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; }

while getopts ":c:o:i:h" opt; do
  case "$opt" in
    c) org_file="$OPTARG" ;;
    o) owner="$OPTARG" ;;
    i) ignore+=("$OPTARG") ;;
    h) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
done
shift $((OPTIND - 1))

command -v jq >/dev/null || { echo "error: jq is required" >&2; exit 2; }
[[ -f "$org_file" ]] || { echo "error: org config not found: $org_file" >&2; exit 2; }
org_json=$(jq -c . "$org_file") || { echo "error: org config is not valid JSON: $org_file" >&2; exit 2; }

# jq filter: input is the repo config, $org is the org config.
# Prints one finding per line; prints nothing when clean.
read -r -d '' JQ_CHECK <<'JQ' || true
def norm: if startswith("default:") then ":" + ltrimstr("default:") else . end;
def arr(k): (.[k] // []) | if type == "array" then . elif type == "string" then [.] else [] end;
($org | arr("extends") | map(norm)) as $orgExt
| ($org | arr("customManagers")) as $orgCM
| ($org | arr("packageRules")) as $orgPR
| (
    (arr("extends")[] | select((norm) as $e | $orgExt | index($e))
      | "extends: \"\(.)\" is already extended by the org config"),
    (arr("customManagers") | to_entries[] | select(.value as $v | $orgCM | index([$v]))
      | "customManagers[\(.key)]: identical custom manager already in the org config"),
    (arr("packageRules") | to_entries[] | select(.value as $v | $orgPR | index([$v]))
      | "packageRules[\(.key)]: identical package rule already in the org config"),
    (to_entries[]
      | select(.key | IN("$schema", "extends", "customManagers", "packageRules") | not)
      | select(.key as $k | $org | has($k))
      | select(.value == $org[.key])
      | "\(.key): same value as the org config (\(.value | tojson | .[0:80]))")
  )
JQ

found=0

# check_config <label> <json-text>
check_config() {
  local label="$1" text="$2" out
  if ! out=$(jq -r --argjson org "$org_json" "$JQ_CHECK" <<<"$text" 2>/dev/null); then
    echo "WARN  $label: not plain JSON (comments/JSON5?), skipped" >&2
    return
  fi
  if [[ -n "$out" ]]; then
    found=1
    echo "== $label"
    sed 's/^/   - /' <<<"$out"
  else
    echo "OK    $label"
  fi
}

if [[ -n "$owner" ]]; then
  command -v gh >/dev/null || { echo "error: gh is required for -o" >&2; exit 2; }
  # Renovate's default config file names, in its lookup order (JSON variants only).
  paths=(renovate.json .github/renovate.json .gitlab/renovate.json .renovaterc .renovaterc.json)
  json5_paths=(renovate.json5 .github/renovate.json5 .gitlab/renovate.json5 .renovaterc.json5)

  repos=$(gh api --paginate "users/$owner/repos?per_page=100&type=owner" \
            --jq '.[] | select(.archived | not) | select(.fork | not) | .name') \
    || { echo "error: could not list repos of $owner" >&2; exit 2; }

  while IFS= read -r repo; do
    [[ -z "$repo" ]] && continue
    for ig in "${ignore[@]+"${ignore[@]}"}"; do [[ "$repo" == "$ig" ]] && continue 2; done
    text=""; hit=""
    for p in "${paths[@]}"; do
      if text=$(gh api -H "Accept: application/vnd.github.raw+json" "repos/$owner/$repo/contents/$p" 2>/dev/null); then
        hit="$p"; break
      fi
    done
    if [[ -z "$hit" ]]; then
      for p in "${json5_paths[@]}"; do
        if gh api "repos/$owner/$repo/contents/$p" --silent 2>/dev/null; then
          echo "WARN  $owner/$repo/$p: JSON5 config, skipped" >&2; continue 2
        fi
      done
      continue  # no Renovate config in this repo
    fi
    check_config "$owner/$repo/$hit" "$text"
  done <<<"$repos"
else
  [[ $# -gt 0 ]] || { echo "error: give repo config files, or -o OWNER" >&2; usage >&2; exit 2; }
  for f in "$@"; do
    [[ -f "$f" ]] || { echo "WARN  $f: not found, skipped" >&2; continue; }
    check_config "$f" "$(cat "$f")"
  done
fi

exit "$found"
