#!/usr/bin/env bash
# relay-gate の「検証側の順番」の確認。setup.sh で作った host か podman の環境で動かす
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
failed=0
ok() { if eval "$2"; then echo "OK  $1"; else echo "NG  $1"; failed=1; fi; }
latest() { ls "$WORK/var/facade" | grep -- "-$1-" | sort | tail -n 1; }
job() { local s=$SECONDS; "$INSTALL/facade/bin/relay-gate.sh" "$@" >/dev/null 2>&1; status=$?; elapsed=$((SECONDS - s)); run="$(latest "$1")"; }
side=green
back() { echo "$WORK/var/facade/$1/$side"; }
file() { cat "$(back "$1")/$2" 2>/dev/null; }
wait_file() { local i; for i in {1..300}; do [ ! -e "$(back "$1")/$2" ] || return 0; sleep 0.2; done; return 1; }
in_order() { [ ! "$(back "$1")/exitcode.txt" -nt "$(back "$2")/started-at.txt" ]; }
waited() { grep -qx "run_id=$2" "$(back "$1")/waiting.txt" 2>/dev/null; }
compare() {
  local i
  sleep 1
  for i in {1..20}; do "$INSTALL/rapid-crosscheck/bin/rapid-crosscheck-worker.sh" --once >/dev/null 2>&1; done
  "$INSTALL/rapid-crosscheck/bin/rapid-crosscheck-result.sh" --run-id "$1" --show-output 2>&1
}
rerun() { "$INSTALL/ops/bin/background-rerun.sh" --source-run-id "$1" --role green 2>/dev/null | sed -n 's/^run_id=//p'; }
config="$WORK/config/job-runtime.env"
use_back v1.1.0
use_flags foreground background background
rm -f "$WORK/config/job-order.csv"

echo "## 本番で順に動いた 3 つのジョブ(取込の back だけ遅い)"
job SALES010 "$DATE"; wait_file "$run" exitcode.txt
echo 'A0098,S001,P001,3,150,0' >>"$WORK/data/in/$DATE/orders.csv"
job SALES010_SLOW "$DATE"; first="$run"
job SALES020 "$DATE"; second="$run"
ok "本番の集計は待たない(${elapsed}秒)" '[ "$status" = 0 ] && [ "$elapsed" -lt 5 ]'
job SALES030 "$DATE"; third="$run"
ok "この時点で back の取込は続いている" '[ ! -e "$(back "$first")/exitcode.txt" ]'
patrol="$("$INSTALL/ops/bin/hang-detector.sh" 2>&1)"
ok "見回りは、待っている back を知らせない" '[[ "$patrol" != *"$second"* && "$patrol" != *"$third"* ]]'
"$INSTALL/final-crosscheck/bin/final-crosscheck-runner.sh" >"$WORK/final.out" 2>&1 & final=$!
wait_file "$third" exitcode.txt
ok "back も 取込→集計→帳票 の順に動いた" 'in_order "$first" "$second" && in_order "$second" "$third"'
result="$(compare "$second")"; ok "集計の速報比較が一致" '[[ "$result" == *"match: $DATE/SALES020"* ]]'
result="$(compare "$third")"; ok "帳票の速報比較が一致" '[[ "$result" == *"match: $DATE/SALES030"* ]]'
"$INSTALL/final-crosscheck/bin/final-crosscheck-worker.sh" --once >/dev/null 2>&1
wait "$final"; status=$?
ok "確報は back が終わってから依頼し、一致した" '[ "$status" = 0 ] && ! grep -q "^warn:" "$WORK/final.out"'

echo "## 本番で同時に動いたジョブと、その両方の後のジョブ"
job PROBE_3S a & sleep 1
job PROBE_BACKFAIL b & wait
first="$(latest PROBE_3S)" second="$(latest PROBE_BACKFAIL)"
job PROBE_OK c; third="$run"; wait_file "$third" exitcode.txt
ok "同時に動いた 2 つは待たない" '! waited "$second" "$first" && ! waited "$first" "$second"'
ok "定義が無ければ、前が失敗(9)しても動き、記録に残る" '[ "$(file "$third" exitcode.txt)" = 0 ] && [ "$(file "$third" predecessors.txt)" = "run_id=$second result=failed" ]'
result="$(compare "$third")"; ok "速報の結果に、失敗した前の実行が出る" '[[ "$result" == *"predecessors_failed=$second"* ]]'

echo "## 前の back が失敗する(依存の定義あり)"
printf 'job_id,after_job_id\nSALES020,SALES010\nSALES030,SALES020\n' >"$WORK/config/job-order.csv"
ok "定義の検証" '"$INSTALL/facade/bin/validate-config.sh" --job-order "$WORK/config/job-order.csv" | grep -qx status=valid'
mv "$WORK/data/back" "$WORK/data/back.off" && : >"$WORK/data/back"
job SALES010 "$DATE"; first="$run"
job SALES020 "$DATE"; second="$run"
ok "本番の集計は成功" '[ "$status" = 0 ]'
wait_file "$second" skipped.txt
ok "back の集計は動かさない" '[ "$(file "$second" skipped.txt)" = reason=predecessor-failed ] && [ ! -e "$(back "$second")/exitcode.txt" ]'
patrol="$("$INSTALL/ops/bin/hang-detector.sh" 2>&1)"
ok "見回りが検証の未開始を知らせる" '[[ "$patrol" == *"kind=verification-not-started run_id=$second"* ]]'
rm "$WORK/data/back" && mv "$WORK/data/back.off" "$WORK/data/back"
again="$(rerun "$first")"; wait_file "$again" exitcode.txt
again="$(rerun "$second")"; wait_file "$again" exitcode.txt
result="$(compare "$again")"
ok "前から順にやり直すと、集計の速報比較が一致" '[ "$(file "$again" exitcode.txt)" = 0 ] && [[ "$result" == *"match: $DATE/SALES020"* ]]'
ok "一覧から外れる" '! "$INSTALL/ops/bin/list-anomalies.sh" 2>/dev/null | grep -q "$second"'
rm "$WORK/config/job-order.csv"

echo "## 待っている back を中止する(管理 DB は停止中)"
pg_stop
job SALES010_SLOW "$DATE"; first="$run"
job PROBE_OK d; second="$run"
wait_file "$second" waiting.txt
"$INSTALL/ops/bin/abort-green.sh" --run-id "$second" --yes >/dev/null 2>&1
job PROBE_OK e; third="$run"; wait_file "$third" exitcode.txt
ok "中止した back は、前が終わっても動かない" '[ -e "$(back "$second")/aborted.txt" ] && [ ! -e "$(back "$second")/started-at.txt" ]'
ok "管理 DB が止まっていても順に動く" 'waited "$third" "$first" && in_order "$first" "$third"'
pg_start

echo "## 待つ上限"
echo BACKGROUND_WAIT_LIMIT_SEC=1 >>"$config"
job SALES010_SLOW "$DATE"; first="$run"
job PROBE_OK f; second="$run"; wait_file "$second" exitcode.txt
ok "上限を過ぎたら動き、記録に残る" 'grep -qx "run_id=$first result=timeout" "$(back "$second")/predecessors.txt"'
sed -i /BACKGROUND_WAIT_LIMIT_SEC/d "$config"
wait_file "$first" exitcode.txt

echo "## 切り替え後(back が本番、fore が検証)"
use_flags background foreground background
sed -i '/^PROBE_BACKSLOW,/s/"\[.*\]"/"[""--sleep"",""6""]"/' "$WORK/config/blue-job-map.csv"
sed -i '/^PROBE_BACKSLOW,/s/"\[.*\]"/"[]"/' "$WORK/config/green-job-map.csv"
side=blue
job PROBE_BACKSLOW g; first="$run"
job PROBE_OK h; second="$run"; wait_file "$second" exitcode.txt
ok "検証側になった fore も順に動く" '[ "$status" = 0 ] && waited "$second" "$first" && in_order "$first" "$second"'
echo "$MODE failed=$failed"
exit "$failed"
