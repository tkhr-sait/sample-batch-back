#!/usr/bin/env bash
# 試作(ordered-runner.sh)の確認。setup.sh で作った host か podman の環境で動かす
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
failed=0
ok() { if eval "$2"; then echo "OK  $1"; else echo "NG  $1"; failed=1; fi; }
order() { printf 'job_id,after\nSALES020,%s\nSALES030,SALES020\n' "$1" >"$WORK/config/job-order.csv"; }
job() { local s=$SECONDS; "$INSTALL/facade/bin/relay-gate.sh" "$@" >/dev/null 2>&1; status=$?; elapsed=$((SECONDS - s)); run="$(ls "$WORK/var/facade" | grep -- "-$1-" | sort | tail -n 1)"; }
file() { cat "$WORK/var/facade/$1/green/$2" 2>/dev/null; }
wait_back() { local i; for i in {1..200}; do [ ! -e "$WORK/var/facade/$1/green/exitcode.txt" ] || return 0; sleep 0.2; done; return 1; }
compare() {
  local i
  sleep 1
  for i in {1..10}; do "$INSTALL/rapid-crosscheck/bin/rapid-crosscheck-worker.sh" --once >/dev/null 2>&1; done
  "$INSTALL/rapid-crosscheck/bin/rapid-crosscheck-result.sh" --run-id "$1" --show-output 2>&1
}
rerun() { "$INSTALL/ops/bin/background-rerun.sh" --source-run-id "$1" --role green 2>/dev/null | sed -n 's/^run_id=//p'; }

runner="$INSTALL/facade/runners/standard-runner.sh"
if [ "$MODE" = podman ]; then
  runner=/opt/relay-gate/facade/runners/standard-runner.sh
  grep -q ordered-runner "$WORK/container-args" || echo "--volume=$HERE/ordered-runner.sh:$HERE/ordered-runner.sh:ro" >>"$WORK/container-args"
fi
sed -i "s|^GREEN_RUNNER=.*|GREEN_RUNNER=$HERE/ordered-runner.sh|" "$WORK/config/feature-flag.env"
printf 'STANDARD_RUNNER=%s\nWAIT_LIMIT_SEC=60\n' "$runner" >"$WORK/config/job-order.env"

echo "## 前の back が長引く(前回の古い取込結果が残っている)"
order SALES010
job SALES010 "$DATE"; wait_back "$run"
order SALES010_SLOW
echo 'A0099,S001,P001,5,150,0' >>"$WORK/data/in/$DATE/orders.csv"
job SALES010_SLOW "$DATE"; first="$run"
job SALES020 "$DATE"; second="$run"
ok "本番の集計は待たない(${elapsed}秒)" '[ "$status" = 0 ] && [ "$elapsed" -lt 5 ]'
job SALES030 "$DATE"; third="$run"
ok "この時点で back の取込は続いている" '[ ! -e "$WORK/var/facade/$first/green/exitcode.txt" ]'
wait_back "$third"
ok "back は 取込→集計→帳票 の順に動いた" '[ "$(file "$first" exitcode.txt)$(file "$second" exitcode.txt)$(file "$third" exitcode.txt)" = 000 ] && [ "$WORK/var/facade/$first/green/exitcode.txt" -ot "$WORK/var/facade/$second/green/started-at.txt" ] && [ "$WORK/var/facade/$second/green/exitcode.txt" -ot "$WORK/var/facade/$third/green/started-at.txt" ]'
result="$(compare "$second")"
ok "集計の速報比較が一致" '[[ "$result" == *"match: $DATE/SALES020"* ]]'
result="$(compare "$third")"
ok "帳票の速報比較が一致" '[[ "$result" == *"match: $DATE/SALES030"* ]]'

echo "## 前の back が失敗する"
order SALES010
mv "$WORK/data/back" "$WORK/data/back.off" && : >"$WORK/data/back"
job SALES010 "$DATE"; first="$run"
ok "本番の取込は成功" '[ "$status" = 0 ]'
job SALES020 "$DATE"; second="$run"
ok "本番の集計も成功" '[ "$status" = 0 ]'
wait_back "$second"
ok "back の集計は動かさずに終わる" '[ "$(file "$second" exitcode.txt)" = 75 ]'
echo "    $(file "$second" stderr.log)"
result="$(compare "$second")"
ok "誤った「差分あり」を出さない" '[[ "$result" != *"+++ back"* ]]'
rm "$WORK/data/back" && mv "$WORK/data/back.off" "$WORK/data/back"
again="$(rerun "$first")"; wait_back "$again"
again="$(rerun "$second")"; wait_back "$again"
ok "原因を直して back を順にやり直すと成功" '[ "$(file "$again" exitcode.txt)" = 0 ]'
result="$(compare "$again")"
ok "やり直した集計の速報比較が一致" '[[ "$result" == *"match: $DATE/SALES020"* ]]'

echo "## 前の back が終わらない"
sed -i 's/^WAIT_LIMIT_SEC=.*/WAIT_LIMIT_SEC=2/' "$WORK/config/job-order.env"
order SALES010_SLOW
job SALES010_SLOW "$DATE"
job SALES020 "$DATE"; wait_back "$run"
ok "上限で待つのをやめ、動かさずに終わる" '[ "$(file "$run" exitcode.txt)" = 75 ] && [[ "$(file "$run" stderr.log)" == *timeout* ]]'
echo "$MODE failed=$failed"
exit "$failed"
