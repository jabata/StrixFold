#!/bin/bash
# test_serve_rdma_keys.sh: serve_lib.sh's RDMA_KEEP_WARM_US and RDMA_EARLY_DONE: validated in serve_load (so `check`
# dies before a rank stops), exported to both ranks under TRANSPORT=rdma only when set, and first_light.sh's env
# parity check refuses a pair whose ranks resolve different values.
# Host only, as test_serve_images.sh. Run: tools/dsv41-hip/test_serve_rdma_keys.sh (exit 0 when every case passes).
set -u
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/deploy/ds-kit" "$tmp/deploy/native-hip/bin" "$tmp/kit" "$tmp/cache"
echo '{"commit": "0ac8c68c5afc"}' >"$tmp/deploy/DEPLOY.json"
for f in rope-plain-cos rope-plain-sin rope-compressed-cos rope-compressed-sin; do
  truncate -s $((16384 * 128)) "$tmp/deploy/ds-kit/$f.f32"
done
echo stand-in >"$tmp/deploy/native-hip/bin/tensorfold-native"
echo '{}' >"$tmp/kit/manifest.json"
touch "$tmp/cache/rank0of2.bin"
pass=0 fail=0
all=(IMAGE_ROWS_CACHE_MIB=64 IMAGE_ROWS_BUDGET_MIB=1280 IMAGE_MEMO=65536 FILL_IMAGES=1 TOWER_SLICE_MS=200)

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
    if [ "$rank" = 1 ]; then serve_lanes_cmd; else serve_cmd; fi
    printf 'ENV %s\n' "${SERVE_ENV[@]}"
    printf 'CMD %s\n' "${SERVE_CMD[@]}"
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

rdma=(TRANSPORT=rdma TP_STRIPE= COLL_PROXY_STRIPE_KIB= RDMA_IFNAME=rail0)
for rank in 0 1; do
  check "unset: nothing (rank $rank)" 0 "ENV TF_COLL_KIND=rdma" "ENV TF_RDMA_(KEEP_WARM_US|EARLY_DONE)=.*" $rank "${rdma[@]}"
  check "set: both exported (rank $rank, keep-warm)" 0 "ENV TF_RDMA_KEEP_WARM_US=0" "" $rank "${rdma[@]}" RDMA_KEEP_WARM_US=0 RDMA_EARLY_DONE=0
  check "set: both exported (rank $rank, early done)" 0 "ENV TF_RDMA_EARLY_DONE=0" "" $rank "${rdma[@]}" RDMA_KEEP_WARM_US=0 RDMA_EARLY_DONE=0
done
check "tcp: nothing exported" 0 "" "ENV TF_RDMA_(KEEP_WARM_US|EARLY_DONE)=.*" 0 RDMA_KEEP_WARM_US=20 RDMA_EARLY_DONE=1
check "the cap is allowed" 0 "ENV TF_RDMA_KEEP_WARM_US=1000000" "" 0 "${rdma[@]}" RDMA_KEEP_WARM_US=1000000
for v in 1000001 9999999 12345678 -1 1e3 x " 5"; do
  check "RDMA_KEEP_WARM_US='$v' refused" 1 ".*RDMA_KEEP_WARM_US must be empty or a whole number.*" "" 0 "${rdma[@]}" "RDMA_KEEP_WARM_US='$v'"
done
check "a bad value refused under tcp too" 1 ".*RDMA_KEEP_WARM_US must be.*" "" 1 RDMA_KEEP_WARM_US=x
for v in 2 01 -1 true x 11; do
  check "RDMA_EARLY_DONE='$v' refused" 1 ".*RDMA_EARLY_DONE must be empty, 0 or 1.*" "" 1 "${rdma[@]}" "RDMA_EARLY_DONE='$v'"
done

# first_light.sh's parity check (its python, run on two resolved files): equal passes, a key on one rank only fails
py=$tmp/parity.py
sed -n "/^  python3 - \"\$RUN\/resolved-rank0.json\"/,/^PY$/p" "$here/first_light.sh" | sed '1d;$d' >"$py"
mk() { printf '{"deploy":{"commit":"c"},"kit_manifest_sha256":"k","config_sha256":"s","env":%s}\n' "$2" >"$tmp/$1.json"; }
base='"TF_COLL_KIND":"rdma","TF_RDMA_GID_INDEX":"3"'
parity() {
  local name=$1 want=$2 e0=$3 e1=$4 st
  mk r0 "{$base$e0}"; mk r1 "{$base$e1}"
  python3 "$py" "$tmp/r0.json" "$tmp/r1.json" >"$tmp/parity.out" 2>&1; st=$?
  if { [ "$want" = 0 ] && [ "$st" = 0 ]; } || { [ "$want" != 0 ] && [ "$st" != 0 ] && grep -q "$5" "$tmp/parity.out"; }; then
    pass=$((pass + 1)); echo "PASS parity: $name"
  else
    fail=$((fail + 1)); echo "FAIL parity: $name (status $st)"; sed 's/^/    /' "$tmp/parity.out"
  fi
}
parity "both unset" 0 "" ""
parity "both equal" 0 ',"TF_RDMA_KEEP_WARM_US":"0","TF_RDMA_EARLY_DONE":"0"' ',"TF_RDMA_KEEP_WARM_US":"0","TF_RDMA_EARLY_DONE":"0"'
parity "keep-warm on rank 0 only" 1 ',"TF_RDMA_KEEP_WARM_US":"0"' "" "differ in TF_RDMA_KEEP_WARM_US"
parity "early done differs" 1 ',"TF_RDMA_EARLY_DONE":"0"' ',"TF_RDMA_EARLY_DONE":"1"' "differ in TF_RDMA_EARLY_DONE"

echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
