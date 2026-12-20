#!/bin/zsh
# Stock vs lean, measured properly: each device primed, then booted twice and
# measured at 90/180/300 s, with the simulator's CPU use alongside, to see when
# a device goes quiet. Then a fresh clone of the lean device, to see whether
# cloning brings first-boot work back. One device booted at a time.
# usage: scripts/settle-study.sh <base device> <profile> <out.tsv>
set -eu
B=${0:a:h}/../.build/release/leansim
base=$1 profile=$2 out=$3
print "device\trun\tseconds\tmib\tprocesses\tsim_cpu_pct" > $out

simcpu() { ps -axo pcpu=,command= | grep -F "$1" | awk '{s+=$1} END {printf "%.0f", s}'; }
root_of() { ps -axo pid=,command= | awk -v u=$1 '/launchd_sim/ && index($0,u) {print $1}'; }

sample() { # name run udid
  local start=$SECONDS
  for t in 90 180 300; do
    sleep $(( t - (SECONDS - start) ))
    local json=$($B memory $3 --json)
    local mib=$(print -r -- $json | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["totalBytes"]//2**20)')
    local n=$(print -r -- $json | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["processCount"])')
    print "$1\t$2\t$t\t$mib\t$n\t$(simcpu SimulatorRuntime)" | tee -a $out
  done
}

mkdev() { # name tier-or-stock
  local id=$($B clone $base leansim-test-study-$1 --json | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["udid"])')
  $B boot $id >/dev/null
  if [[ $2 != stock ]]; then $B profile apply $id --profile $profile --tier $2 >/dev/null; fi
  sleep 300; $B shutdown $id >/dev/null      # prime: let first-boot work finish once
  print $id
}

for kind in stock aggressive; do
  id=$(mkdev $kind $kind)
  for run in 1 2; do
    $B boot $id >/dev/null; sample $kind $run $id; $B shutdown $id >/dev/null
  done
  if [[ $kind == aggressive ]]; then
    c=$($B clone $id leansim-test-study-clone --json | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["udid"])')
    $B boot $c >/dev/null; sample lean-clone 1 $c; $B shutdown $c >/dev/null; $B delete $c >/dev/null
  fi
  $B delete $id >/dev/null
done
