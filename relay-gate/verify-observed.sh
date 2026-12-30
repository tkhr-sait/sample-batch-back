#!/usr/bin/env bash
# 試作(ordered-runner.sh の ORDER_BY=observed)の確認。順番の定義を書かずに、本番の実績だけで back の順番を決める
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
failed=0
ok() { if eval "$2"; then echo "OK  $1"; else echo "NG  $1"; failed=1; fi; }
job() { "$INSTALL/facade/bin/relay-gate.sh" "$@" >/dev/null 2>&1; status=$?; run="$(latest "$1")"; }
latest() { ls "$WORK/var/facade" | grep -- "-$1-" | sort | tail -n 1; }
back() { echo "$WORK/var/facade/$1/green"; }
wait_back() { local i; for i in {1..200}; do [ ! -e "$(back "$1")/exitcode.txt" ] || return 0; sleep 0.2; done; return 1; }
# 1 つ目の back が終わってから、2 つ目の back が始まったか
in_order() { [ ! "$(back "$1")/exitcode.txt" -nt "$(back "$2")/started-at.txt" ]; }
waited() { grep -q "run_id=$2 " "$(back "$1")/predecessors.txt"; }
compare() {
  local i
  sleep 1
  for i in {1..20}; do "$INSTALL/rapid-crosscheck/bin/rapid-crosscheck-worker.sh" --once >/dev/null 2>&1; done
  "$INSTALL/rapid-crosscheck/bin/rapid-crosscheck-result.sh" --run-id "$1" --show-output 2>&1
}

runner="$INSTALL/facade/runners/standard-runner.sh"
if [ "$MODE" = podman ]; then
  runner=/opt/relay-gate/facade/runners/standard-runner.sh
  grep -q ordered-runner "$WORK/container-args" || echo "--volume=$HERE/ordered-runner.sh:$HERE/ordered-runner.sh:ro" >>"$WORK/container-args"
fi
sed -i "s|^GREEN_RUNNER=.*|GREEN_RUNNER=$HERE/ordered-runner.sh|" "$WORK/config/feature-flag.env"
printf 'STANDARD_RUNNER=%s\nWAIT_LIMIT_SEC=60\nORDER_BY=observed\n' "$runner" >"$WORK/config/job-order.env"
rm -f "$WORK/config/job-order.csv"

echo "## 本番で順に動いたジョブ(取込の back だけ遅い)"
job SALES010 "$DATE"; wait_back "$run"
echo 'A0098,S001,P001,3,150,0' >>"$WORK/data/in/$DATE/orders.csv"
job SALES010_SLOW "$DATE"; first="$run"
job SALES020 "$DATE"; second="$run"
job SALES030 "$DATE"; third="$run"
ok "本番が3つとも終わった時点で、back の取込は続いている" '[ "$status" = 0 ] && [ ! -e "$(back "$first")/exitcode.txt" ]'
wait_back "$third"
ok "定義なしで、back も 取込→集計→帳票 の順に動いた" 'in_order "$first" "$second" && in_order "$second" "$third"'
result="$(compare "$second")"
ok "集計の速報比較が一致" '[[ "$result" == *"match: $DATE/SALES020"* ]]'
result="$(compare "$third")"
ok "帳票の速報比較が一致" '[[ "$result" == *"match: $DATE/SALES030"* ]]'

echo "## 本番で同時に動いたジョブと、その両方の後のジョブ"
job PROBE_3S a & sleep 1
job PROBE_BACKFAIL b & wait
first="$(latest PROBE_3S)" second="$(latest PROBE_BACKFAIL)"
job PROBE_OK c; third="$run"
wait_back "$third"
ok "同時に動いた2つは、互いに待たない" '! waited "$second" "$first" && ! waited "$first" "$second"'
ok "後のジョブは、2つの back を両方待った" 'waited "$third" "$first" && waited "$third" "$second" && in_order "$first" "$third" && in_order "$second" "$third"'
ok "前の back の失敗(9)を記録に残し、後の back は動いた" 'grep -q "run_id=$second exit_code=9" "$(back "$third")/predecessors.txt" && [ "$(cat "$(back "$third")/exitcode.txt")" = 0 ]'

echo "## 無関係なジョブ"
job PROBE_BACKSLOW x; first="$run"
job PROBE_OK y; second="$run"
wait_back "$second"
ok "前後しただけの無関係なジョブも待つ(この方式の弱点)" 'waited "$second" "$first" && in_order "$first" "$second"'
echo "$MODE failed=$failed"
exit "$failed"
