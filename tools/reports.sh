#!/bin/bash
# Reads Mieru problem reports from mh-reports.ruzman.my.id.
#   tools/reports.sh list [status] [kind]   newest first (status: new, seen, fixing, fixed, wontfix, duplicate)
#   tools/reports.sh show ID                 one report in full (crash report, harness log, events)
#   tools/reports.sh set ID STATUS [TEXT]    triage, e.g. set ID fixed "Fixed in 1.3.1"
# The token is read from ~/.config/mieru-reports/token and sent as a header, never printed.
set -euo pipefail
BASE=${MIERU_REPORTS_BASE:-https://mh-reports.ruzman.my.id/api}
TOKEN_FILE=${MIERU_REPORTS_TOKEN_FILE:-$HOME/.config/mieru-reports/token}
[ -s "$TOKEN_FILE" ] || { echo "No token at $TOKEN_FILE" >&2; exit 1; }
hdr() { printf 'X-Reports-Token: %s' "$(cat "$TOKEN_FILE")"; }
case "${1:-list}" in
  list)
    q="limit=200"; [ -n "${2:-}" ] && q="$q&status=$2"; [ -n "${3:-}" ] && q="$q&kind=$3"
    curl -fsS -H "$(hdr)" "$BASE/reports.php?$q" | python3 -c '
import json, sys
d = json.load(sys.stdin)
print("%d of %d reports" % (d["shown"], d["total"]))
for r in d["reports"]:
    same = "  x%d" % r["sameSignature"] if r["sameSignature"] > 1 else ""
    print("%s  %-9s %-12s %-7s %-22s %s%s" % (r["id"], r["status"], r["kind"], r["version"], r["os"][:22], r["title"][:90], same))'
    ;;
  show) curl -fsS -H "$(hdr)" "$BASE/reports.php?id=$2" ;;
  set)
    body=$(python3 -c 'import json,sys; print(json.dumps({"status": sys.argv[1], "resolution": sys.argv[2] if len(sys.argv) > 2 else ""}))' "$3" "${4:-}")
    curl -fsS -X POST -H "$(hdr)" -H 'Content-Type: application/json' --data "$body" "$BASE/reports.php?id=$2" ;;
  *) sed -n 2,6p "$0"; exit 1 ;;
esac
