#!/usr/bin/env bash
# setup.sh で作った環境で場面を順に動かし、期待どおりかを確かめる。
#   RELAY_GATE_SRC=<relay-gate のリポジトリ> relay-gate/verify.sh host|podman|ssh
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
BIN="$INSTALL/facade/bin"
OPS="$INSTALL/ops/bin"
passed=0
failed=0

scene() { printf '\n## %s\n' "$1"; }
# 引数: 説明 コマンド...(成功すれば OK)
check() {
  local title="$1"
  shift
  if "$@"; then
    printf 'OK  %s\n' "$title"
    passed=$((passed + 1))
  else
    printf 'NG  %s\n' "$title"
    failed=$((failed + 1))
  fi
}
eq() { [ "$1" = "$2" ] || { printf '    actual=[%s] expected=[%s]\n' "$1" "$2"; return 1; }; }
has() { [[ "$1" == *"$2"* ]] || { printf '    [%s] does not contain [%s]\n' "$1" "$2"; return 1; }; }
absent() { [ ! -e "$1" ] || { printf '    exists: %s\n' "$1"; return 1; }; }
less() { [ "$1" -lt "$2" ] || { printf '    %s is not less than %s\n' "$1" "$2"; return 1; }; }

last_run() { ls -t "$WORK/var/facade" | head -n 1; }
# 条件が成り立つまで待つ
# 引数: 秒 コマンド...
wait_for() {
  local limit=$((SECONDS + $1))
  shift
  until "$@" >/dev/null 2>&1; do
    [ "$SECONDS" -lt "$limit" ] || return 1
    sleep 0.2
  done
}
code_of() { cat "$WORK/var/facade/$1/$2/exitcode.txt" 2>/dev/null; }

# 業務ジョブを動かす。結果は status / stdout / stderr / elapsed / run
job() {
  local begin=$SECONDS
  "$BIN/relay-gate.sh" "$@" >"$WORK/stdout" 2>"$WORK/stderr"
  status=$?
  elapsed=$((SECONDS - begin))
  stdout="$(<"$WORK/stdout")" stderr="$(<"$WORK/stderr")" run="$(last_run)"
}
# 業務ジョブを裏で動かす。結果は launcher / run
job_start() {
  local before
  before="$(last_run)"
  "$BIN/relay-gate.sh" "$@" >"$WORK/stdout" 2>"$WORK/stderr" &
  launcher=$!
  wait_for 20 changed_run "$before"
  run="$(last_run)"
  wait_for 20 test -e "$WORK/var/facade/$run/green/started-at.txt"
  sleep 1
}
changed_run() { [ "$(last_run)" != "$1" ]; }
job_wait() {
  status=0
  wait "$launcher" || status=$?
  stdout="$(<"$WORK/stdout")" stderr="$(<"$WORK/stderr")"
}
# 検証側の終わりを待ち、速報比較を 1 回動かして、結果の全文を rapid に入れる
rapid() {
  wait_for "${1:-30}" test -e "$WORK/var/facade/$run/green/exitcode.txt"
  sleep 1.5
  local try
  # 前の場面の依頼が残っていれば、それも順に片付ける
  for try in {1..20}; do
    rapid="$("$INSTALL/rapid-crosscheck/bin/rapid-crosscheck-result.sh" --run-id "$run" --show-output 2>&1)"
    [[ "$rapid" == *request_status=REQUESTED* ]] || [ "$try" = 1 ] || break
    "$INSTALL/rapid-crosscheck/bin/rapid-crosscheck-worker.sh" --once >/dev/null 2>"$WORK/worker.err"
  done
}
patrol() {
  patrol_status=0
  patrol="$("$OPS/hang-detector.sh" 2>&1)" || patrol_status=$?
}
# 動いている probe の数(slot ごと)。どの形でも、このサーバーのプロセスとして見える
impl_dir="$WORK/impl"
[ "$MODE" != podman ] || impl_dir=/opt/sample-batch
probes() { pgrep -fc "$impl_dir/$1/bin/probe(\.sh)? --sleep $2" || true; }
fore_probes() { probes fore "$1"; }
back_probes() { probes "back[^/]*" "$1"; }
no_fore_probe() { [ "$(fore_probes "$1")" = 0 ]; }
no_back_probe() { [ "$(back_probes "$1")" = 0 ]; }

scene "1. 正常: 3 本のジョブを順に動かす"
expected_stdout=("受注取込 業務日付=$DATE 取込=6件 除外=3件" "日次売上集計 業務日付=$DATE 売上合計=2845円" "店舗別帳票 業務日付=$DATE 帳票=3件")
index=0
for id in SALES010 SALES020 SALES030; do
  job "$id" "$DATE"
  check "$id: 終了コード 0" eq "$status" 0
  check "$id: 標準出力は fore のものだけ" eq "$stdout" "${expected_stdout[index]}"
  [ "$id" != SALES010 ] || check "$id: 標準エラーも fore のものだけ" eq "$stderr" "WARN rejected=3"
  rapid
  check "$id: back も成功" eq "$(code_of "$run" green)" 0
  check "$id: 速報比較が一致" has "$rapid" "match: $DATE/$id"
  index=$((index + 1))
done
check "fore の出力が期待値と同じ" diff -r "$BACK_REPO/test/expected" "$WORK/data/fore/$DATE"
while sleep 1; do "$INSTALL/final-crosscheck/bin/final-crosscheck-worker.sh" --once; done >/dev/null 2>&1 &
final_worker=$!
status=0
output="$("$INSTALL/final-crosscheck/bin/final-crosscheck-runner.sh" 2>&1)" || status=$?
check "確報比較が一致で終了コード 0" eq "$status:$output" "0:match: ."
patrol
check "見回りで異常なし" eq "$patrol_status:$patrol" "0:"

scene "2. 差分: 丸めを誤った back(v1.0.0)を動かす"
use_back v1.0.0
job SALES020 "$DATE"
check "本番は終了コード 0" eq "$status" 0
rapid
check "速報比較が FAILED" has "$rapid" FAILED
check "差分の内容に金額の 1 円の違いが出る" has "$rapid" "+S001,青果,1,142"
job SALES030 "$DATE"
rapid
check "CP932 の帳票の差分も読める" has "$rapid" "合計,4,655"
status=0
output="$("$INSTALL/final-crosscheck/bin/final-crosscheck-runner.sh" 2>&1)" || status=$?
check "確報比較は終了コード 3" eq "$status" 3
patrol
check "見回りが差分を知らせる(検証側なので終了コード 0)" has "$patrol_status:$patrol" "0:alert: "
check "異常の一覧に出る" has "$("$OPS/list-anomalies.sh" 2>&1)" rapid-crosscheck-error
use_back v1.1.0

scene "3. back の失敗と遅れは本番に影響しない"
job PROBE_BACKFAIL
check "back が終了コード 9 でも本番は 0" eq "$status" 0
wait_for 20 test -e "$WORK/var/facade/$run/green/exitcode.txt"
check "back の終了コードを記録" eq "$(code_of "$run" green)" 9
patrol
check "見回りが back の失敗を知らせる" has "$patrol" "$run"
job PROBE_BACKSLOW
check "back が 25 秒かかっても本番は待たない" less "$elapsed" 8
slow_run="$run"
wait_for 20 test -e "$WORK/var/facade/$run/green/impl-process.txt"
"$OPS/abort-green.sh" --run-id "$slow_run" --yes >"$WORK/abort.log" 2>&1
check "abort-green.sh で back だけを中止できる" eq "$?" 0
check "back の処理が残っていない" wait_for 10 no_back_probe 25

scene "4. fore の失敗はそのまま返る"
job PROBE_FOREFAIL
check "終了コード 7" eq "$status" 7
check "標準エラーに fore の出力" has "$stderr" "fore probe end exit=7"
job SALES010 20991231
check "入力ファイルが無い日付は終了コード 1" eq "$status" 1
check "引数の誤りは業務処理の終了コード 2 のまま返る" bash -c '"$0" SALES010 2026 >/dev/null 2>&1; [ $? -eq 2 ]' "$BIN/relay-gate.sh"
job NO_SUCH_JOB
check "ジョブマップに無いジョブは 0 で終わらない" test "$status" -ne 0

scene "5. 停止と強制終了"
job_start PROBE_LONG
check "fore と back が動いている" eq "$(($(fore_probes 60) > 0)):$(($(back_probes 60) > 0))" 1:1
kill -TERM "$launcher"
job_wait
check "TERM で終了コード 6(中断)" eq "$status" 6
check "中断と表示する" has "$stderr" "status=aborted"
check "fore が止まっている" wait_for 5 no_fore_probe 60
check "back も止まっている" wait_for 20 no_back_probe 60
job_start PROBE_3S
kill -KILL "$launcher"
wait "$launcher" 2>/dev/null
check "入口を KILL しても、fore は最後まで動いて結果が残る" wait_for 20 test -e "$WORK/var/facade/$run/blue/exitcode.txt"
check "その終了コードは 0" eq "$(code_of "$run" blue)" 0
patrol
check "見回りが、受け取り手のいない結果を知らせる" has "$patrol" "$run"

scene "6. 同じジョブの重なり(止めないのが仕様。ジョブスケジューラの多重起動の制御に任せる)"
job_start PROBE_3S
first="$launcher"
"$BIN/relay-gate.sh" PROBE_3S >/dev/null 2>&1
check "2 つ目も動いて終了コード 0" eq "$?" 0
wait "$first"
check "1 つ目も終了コード 0" eq "$?" 0

scene "7. 前のジョブの back が終わらないうちに、次のジョブが始まる"
rm -rf "$WORK/data/back/$DATE"
job SALES010_SLOW "$DATE"
check "SALES010 の本番は待たずに終わる" eq "$status" 0
slow_run="$run"
job SALES020 "$DATE"
check "SALES020 の本番は 0" eq "$status" 0
wait_for 20 test -e "$WORK/var/facade/$run/green/exitcode.txt"
echo "INFO SALES020 の back の終了コード=$(code_of "$run" green): $(tail -n 1 "$WORK/var/facade/$run/green/stderr.log")"
wait_for 30 test -e "$WORK/var/facade/$slow_run/green/exitcode.txt"
"$OPS/background-rerun.sh" --source-run-id "$run" --role green >"$WORK/rerun.log" 2>&1
check "back だけをやり直せる" eq "$?" 0
run="$(sed -n 's/^run_id=//p' "$WORK/rerun.log")"
rapid
check "やり直した back が成功" eq "$(code_of "$run" green)" 0
check "やり直した結果を比べて一致" has "$rapid" "match: $DATE/SALES020"

scene "8. 管理 DB の停止は本番に影響しない"
kill "$final_worker" && wait "$final_worker" 2>/dev/null
pg_stop
job SALES010 "$DATE"
check "本番は終了コード 0" eq "$status" 0
check "標準出力は fore のものだけ" eq "$stdout" "${expected_stdout[0]}"
check "本番は待たされない" less "$elapsed" 10
wait_for 60 test -e "$WORK/var/facade/$run/green/exitcode.txt"
echo "INFO back の終了コード=$(code_of "$run" green)"
pg_start
patrol
sleep 6
patrol2="$patrol"
patrol
check "見回りが比較の抜けを知らせる" has "$patrol2$patrol" compare-missing

scene "9. 切り替え: back を本番にし、fore を検証側にする"
use_flags background foreground background
job SALES020 "$DATE"
check "終了コード 0 で back の出力を返す" eq "$status:$stdout" "0:${expected_stdout[1]}"
job PROBE_OK
check "標準出力は back のもの" has "$stdout" "back probe start"
job PROBE_BACKFAIL
check "back の終了コード 9 が返る" eq "$status" 9
use_flags off foreground off
job PROBE_OK
check "back だけの運用(fore は起動しない)" eq "$status" 0
sleep 1
check "fore の記録が無い" absent "$WORK/var/facade/$run/blue/started-at.txt"
use_flags foreground off off
job PROBE_OK
check "fore だけに戻せる" has "$status:$stdout" "0:fore probe start"
use_flags foreground background background

if [ "$MODE" = ssh ]; then
  scene "10. SSH 先の不調"
  podman stop -t 0 back-server >/dev/null
  job SALES010 "$DATE"
  check "back のサーバーが止まっていても、本番は 0" eq "$status" 0
  podman start back-server >/dev/null
  sleep 1
  job_start PROBE_3S
  podman exec fore-server pkill -KILL -u batch sshd
  job_wait
  check "本番の接続が切れたら、結果不明の終了コード 6" eq "$status" 6
  check "結果不明と表示する" has "$stderr" "status=result-unknown"
  echo "INFO $stderr"
fi

if [ "$MODE" = podman ]; then
  scene "10. コンテナの不調"
  sed -i 's|^JOB_IMAGE_GREEN=.*|JOB_IMAGE_GREEN=localhost/sample-batch-back:missing|' "$BIN/relay-gate.env"
  job SALES010 "$DATE"
  check "back のイメージが無くても、本番は 0" eq "$status:$stdout" "0:${expected_stdout[0]}"
  use_back v1.1.0
  sleep 2
  check "コンテナが残っていない" eq "$(podman ps -aq --filter name=relay-gate- | wc -l)" 0
fi

printf '\n%s: passed=%d failed=%d\n' "$MODE" "$passed" "$failed"
[ "$failed" -eq 0 ]
