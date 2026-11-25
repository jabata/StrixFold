#!/bin/bash
# test_serve_fill_rounds.sh: serve_lib.sh's FILL_ROUNDS key (empty: nothing; a number of rounds goes to rank 0 as
# TF_FILL_ROUNDS; refused when not a number up to 99, or above 1 with FILL_SLICE_MS=0). Host only: serve.conf with its
# paths pointed at a scratch deploy, resolved by serve_load + serve_env in a subshell per case.
# Run: tools/dsv41-hip/test_serve_fill_rounds.sh (exit 0 when every case passes).
set -u
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/deploy/ds-kit"
echo '{"commit": "70cfb8c"}' >"$tmp/deploy/DEPLOY.json"
for f in rope-plain-cos rope-plain-sin rope-compressed-cos rope-compressed-sin; do
  truncate -s $((16384 * 128)) "$tmp/deploy/ds-kit/$f.f32"
done
pass=0 fail=0

# resolve KEY=VALUE... (appended to serve.conf) for RANK; prints SERVE_ENV and SERVE_CMD one word a line, or the die
resolve() {
  local rank=$1; shift
  { cat "$here/serve.conf"; printf "DEPLOY_DIR='%s'\n" "$tmp/deploy"; printf '%s\n' "$@"; } >"$tmp/serve.conf"
  (
    export TF_SERVE_CONF=$tmp/serve.conf
    # shellcheck source=serve_lib.sh
    source "$here/serve_lib.sh"
    serve_load "$rank"
    serve_env
    if [ "$rank" = 1 ]; then serve_lanes_cmd; fi
    printf 'ENV %s\n' "${SERVE_ENV[@]}"
    [ "$rank" = 1 ] && printf 'CMD %s\n' "${SERVE_CMD[@]}"
    exit 0
  ) 2>&1
}

# check NAME WANT_STATUS PATTERN_PRESENT PATTERN_ABSENT RANK KEY=VALUE...: the resolution's exit status, a line it must
# print (grep -x; empty: none) and a line it must not print (grep -x; empty: none)
check() {
  local name=$1 want=$2 has=$3 hasnt=$4 rank=$5; shift 5
  local out st ok=1
  out=$(resolve "$rank" "$@"); st=$?
  if [ "$want" = 0 ] && [ "$st" != 0 ]; then ok=0; fi
  if [ "$want" != 0 ] && [ "$st" = 0 ]; then ok=0; fi
  if [ -n "$has" ] && ! grep -qxE -- "$has" <<<"$out"; then ok=0; fi
  if [ -n "$hasnt" ] && grep -qxE -- "$hasnt" <<<"$out"; then ok=0; fi
  if [ "$ok" = 1 ]; then
    pass=$((pass + 1)); echo "PASS $name"
  else
    fail=$((fail + 1)); echo "FAIL $name (status $st)"; sed 's/^/    /' <<<"$out" | tail -n 20
  fi
}

check "off by default: no TF_FILL_ROUNDS (rank 0)" 0 'ENV TF_FILL_SLICE_MS=1000' 'ENV TF_FILL_ROUNDS.*' 0
check "a conf written before the key: off" 0 'ENV TF_FILL_SLICE_MS=1000' 'ENV TF_FILL_ROUNDS.*' 0 'unset FILL_ROUNDS'
check "FILL_ROUNDS=4 reaches rank 0" 0 'ENV TF_FILL_ROUNDS=4' '' 0 FILL_ROUNDS=4
check "FILL_ROUNDS=4 does not reach rank 1" 0 '' 'ENV TF_FILL_ROUNDS.*' 1 FILL_ROUNDS=4
check "FILL_ROUNDS=x refused" 1 '.*FILL_ROUNDS must be empty or a whole number of rounds up to 99' 'ENV .*' 0 FILL_ROUNDS=x
check "FILL_ROUNDS=100 refused" 1 '.*FILL_ROUNDS must be empty or a whole number of rounds up to 99' 'ENV .*' 0 FILL_ROUNDS=100
check "FILL_ROUNDS=4 with FILL_SLICE_MS=0 refused" 1 '.*FILL_ROUNDS needs FILL_SLICE_MS above 0.*' 'ENV .*' 0 FILL_ROUNDS=4 FILL_SLICE_MS=0
check "FILL_ROUNDS=1 with FILL_SLICE_MS=0 allowed" 0 'ENV TF_FILL_ROUNDS=1' '' 0 FILL_ROUNDS=1 FILL_SLICE_MS=0

echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
