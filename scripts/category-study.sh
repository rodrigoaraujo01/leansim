#!/bin/bash
# For each profile category: enable it alone on the lean device, reboot, settle,
# measure, and run smoke (which includes the quiet check). A category whose
# services spin when switched back on without their neighbours shows up here.
#   scripts/category-study.sh <device> [profile] [out.tsv]
set -uo pipefail
dev=$1; profile=${2:-profiles/ios-27.2.json}; out=${3:-measurements/categories-ios-27.2.tsv}
sim=.build/debug/leansim
printf 'category\tfootprint_mb\tprocesses\tsmoke\tdetail\n' >"$out"
boot() { xcrun simctl boot "$dev" 2>/dev/null; xcrun simctl bootstatus "$dev" >/dev/null 2>&1 & local w=$!; sleep 60; kill $w 2>/dev/null; }
for cat in $(python3 -c "import json;print(' '.join(sorted(json.load(open('$profile'))['categories'])))"); do
  boot
  $sim profile apply "$dev" --profile "$profile" --tier aggressive --enable "$cat" >/dev/null || { printf '%s\t\t\tapply-failed\n' "$cat" >>"$out"; continue; }
  xcrun simctl shutdown "$dev" 2>/dev/null; xcrun simctl boot "$dev"; sleep 120
  read -r mb procs < <($sim memory "$dev" --json | python3 -c "import json,sys;d=json.load(sys.stdin);print(d['totalBytes']>>20,d['processCount'])")
  smoke=$($sim smoke "$dev" 2>&1)
  fail=$(grep '^FAIL' <<<"$smoke" | head -1 | tr '\t' ' ')
  printf '%s\t%s\t%s\t%s\t%s\n' "$cat" "$mb" "$procs" "$([ -z "$fail" ] && echo pass || echo fail)" "$fail" | tee -a "$out"
done
boot
$sim profile apply "$dev" --profile "$profile" --tier aggressive >/dev/null
xcrun simctl shutdown "$dev"
