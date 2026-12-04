#!/bin/bash
# test_serve_draft_bypass_at.sh: serve_lib.sh's DRAFT_BYPASS_AT key (0 or 2..16; to rank 0 as TF_DS_DRAFT_BYPASS_AT,
# resolved to 0 unless drafts are on, the pair is two boxes and STREAMS is at least it; refused otherwise). Host only:
# serve.conf with its paths pointed at a scratch deploy, resolved by serve_load + serve_env in a subshell per case.
# Run: tools/dsv41-hip/test_serve_draft_bypass_at.sh (exit 0 when every case passes).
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

A='ENV TF_DS_DRAFT_AUTO_FROM.*'

M='.*DRAFT_BYPASS_AT must be 0 or 2..16.*'
check "the shipped conf's 6 reaches rank 0 (STREAMS=8)" 0 'ENV TF_DS_DRAFT_BYPASS_AT=6' '' 0 STREAMS=8 PARALLEL=8
check "8 with STREAMS=8 reaches rank 0" 0 'ENV TF_DS_DRAFT_BYPASS_AT=8' '' 0 STREAMS=8 PARALLEL=8 DRAFT_BYPASS_AT=8
check "10 with STREAMS=16 reaches rank 0" 0 'ENV TF_DS_DRAFT_BYPASS_AT=10' '' 0 STREAMS=16 PARALLEL=16 DRAFT_BYPASS_AT=10
check "16 with STREAMS=16 reaches rank 0" 0 'ENV TF_DS_DRAFT_BYPASS_AT=16' '' 0 STREAMS=16 PARALLEL=16 DRAFT_BYPASS_AT=16
check "10 above STREAMS=8 resolves to 0" 0 'ENV TF_DS_DRAFT_BYPASS_AT=0' '' 0 STREAMS=8 PARALLEL=8 DRAFT_BYPASS_AT=10
check "10 with DRAFTS=0 resolves to 0" 0 'ENV TF_DS_DRAFT_BYPASS_AT=0' '' 0 STREAMS=16 PARALLEL=16 DRAFTS=0 DRAFT_BYPASS_AT=10
check "10 does not reach rank 1" 0 '' 'ENV TF_DS_DRAFT_BYPASS_AT.*' 1 STREAMS=16 PARALLEL=16 DRAFT_BYPASS_AT=10
check "0: off" 0 'ENV TF_DS_DRAFT_BYPASS_AT=0' '' 0 STREAMS=16 PARALLEL=16 DRAFT_BYPASS_AT=0
check "1 refused" 1 "$M" 'ENV .*' 0 DRAFT_BYPASS_AT=1
check "17 refused" 1 "$M" 'ENV .*' 0 STREAMS=16 PARALLEL=16 DRAFT_BYPASS_AT=17
check "08 refused" 1 "$M" 'ENV .*' 0 DRAFT_BYPASS_AT=08
check "x refused" 1 "$M" 'ENV .*' 0 DRAFT_BYPASS_AT=x

echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
