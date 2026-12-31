#!/usr/bin/env bash
# setup.sh で作った環境で場面を順に動かし、コマごとに「操作・呼び出し元への結果・その時点の状況」を採取して、
# コマ送り再生のページ(docs/index.html)を作り直す。サーバーで直接動かす形(host)だけに対応する。5 分ほどかかる。
#   RELAY_GATE_SRC=<relay-gate のリポジトリ> relay-gate/setup.sh host && relay-gate/replay/capture.sh host
# 要るもの: verify.sh と同じもののほかに、jq、bc、python3
set -uo pipefail
REPLAY="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# ページの時刻を日本時間にそろえる(relay-gate と psql は、この設定の時刻で記録する)
export TZ=Asia/Tokyo PGTZ=Asia/Tokyo
source "$REPLAY/../lib.sh"
BIN="$INSTALL/facade/bin" OPS="$INSTALL/ops/bin" RAPID="$INSTALL/rapid-crosscheck/bin" FINAL="$INSTALL/final-crosscheck/bin"
mkdir -p "$WORK/replay"
OUT="$WORK/replay/capture.jsonl"
: >"$OUT"
scene="" NOTE=""
# 引数: 立場 見出し コマンドの表示 標準出力 標準エラー 終了コード 秒
rec() {
  python3 "$REPLAY/snap.py" "$WORK" "$DATE" >"$WORK/snap.json"
  jq -cn --arg scene "$scene" --arg who "$1" --arg title "$2" --arg cmd "$3" --arg out "$4" --arg err "$5" \
    --arg code "$6" --arg sec "$7" --arg at "$(date +%H:%M:%S)" --arg note "$NOTE" --slurpfile snap "$WORK/snap.json" \
    '{scene:$scene,who:$who,title:$title,cmd:$cmd,stdout:$out,stderr:$err,exit:$code,sec:$sec,at:$at,note:$note,snap:$snap[0]}' >>"$OUT"
  NOTE=""
}
# 引数: 立場(sched | ops | look) 見出し コマンド...
cap() {
  local who="$1" title="$2" t0 t1
  shift 2
  t0=$(date +%s.%N)
  "$@" >"$WORK/cap.out" 2>"$WORK/cap.err"
  status=$?
  t1=$(date +%s.%N)
  # 業務ジョブは、返った少し後の状況を残す(検証側が動き始めるまでの間を空ける)
  [ "$who" != sched ] || [[ "$1" != */relay-gate.sh ]] || sleep 0.7
  rec "$who" "$title" "$*" "$(cat "$WORK/cap.out")" "$(cat "$WORK/cap.err")" "$status" "$(printf '%.1f' "$(echo "$t1 - $t0" | bc)")"
}
# コマンドの結果が無いコマ(環境の操作、待ち、起動した直後)
# 引数: 立場(env | wait | start) 見出し 行った操作の表示
mark() { rec "$1" "$2" "${3:-}" "" "" "" ""; }
last_run() { ls -t "$WORK/var/facade" | head -n 1; }
changed_run() { [ "$(last_run)" != "$1" ]; }
wait_for() {
  local limit=$((SECONDS + $1))
  shift
  until "$@" >/dev/null 2>&1; do
    [ "$SECONDS" -lt "$limit" ] || return 1
    sleep 0.2
  done
}
green_done() { wait_for "${2:-40}" test -e "$WORK/var/facade/$1/green/exitcode.txt"; }
drain() {
  local i
  sleep 1.5
  for i in {1..8}; do "$RAPID/rapid-crosscheck-worker.sh" --once >/dev/null 2>&1; done
}
job() { cap sched "$1" "$BIN/relay-gate.sh" "${@:2}"; run="$(last_run)"; }
# 検証側の終わりと速報比較を待ったコマ
settle() {
  green_done "$1" "${2:-40}"
  drain
  mark wait "検証側と速報比較が終わるのを待つ"
}
look() { cap look "$1" bash -c 'cd "$1" && for f in blue/exitcode.txt green/exitcode.txt blue/stdout.log green/stdout.log blue/stderr.log green/stderr.log; do [ -e "$f" ] && printf "%-19s %s\n" "$f" "$(head -c 300 "$f" | tr "\n" " ")"; done; true' _ "$WORK/var/facade/$2"; }
result() { cap ops "$1" "$RAPID/rapid-crosscheck-result.sh" --run-id "$2" --show-output; }
patrol() { cap sched "${1:-見回り(定期のジョブ)}" "$OPS/hang-detector.sh" "${@:2}"; }
anomalies() { cap ops "${1:-異常の一覧}" "$OPS/list-anomalies.sh"; }
final() { cap sched "${1:-確報比較(日次のジョブ)}" "$FINAL/final-crosscheck-runner.sh"; }

# 検証側が終わらない場面のために、ジョブを 1 つ足す(fore はすぐ終わり、back は 300 秒かかる)
echo "PROBE_BACKHANG,,,/tmp,$WORK/impl/fore/bin/probe.sh,\"[]\",1,v1" >>"$WORK/config/blue-job-map.csv"
echo "PROBE_BACKHANG,,,/tmp,$WORK/impl/back/bin/probe,\"[\"\"--sleep\"\",\"\"300\"\"]\",1,v1" >>"$WORK/config/green-job-map.csv"
jq -n --rawfile orders "$WORK/data/in/$DATE/orders.csv" --rawfile products "$WORK/data/in/master/products.csv" \
  --rawfile stores "$WORK/data/in/master/stores.csv" --rawfile flag "$WORK/config/feature-flag.env" \
  --rawfile blue "$WORK/config/blue-job-map.csv" --rawfile green "$WORK/config/green-job-map.csv" \
  '{orders:$orders,products:$products,stores:$stores,flag:$flag,blue:$blue,green:$green}' >"$WORK/replay/inputs.json"

scene=1
NOTE="並行稼働の設定です。fore(blue)が本番、back(green)が検証側、速報比較あり。back は正しい版(v1.1.0)です。"
mark env "はじめの状態" "feature-flag.env: BLUE_MODE=foreground GREEN_MODE=background RAPID_CROSSCHECK_MODE=background"
notes=("ジョブスケジューラへ返るのは fore の標準出力・標準エラー・終了コードだけです。back も裏で同じ引数で動きます。"
  "集計です。fore の出力だけが返ります。" "帳票です。帳票は CP932 で出力されます。")
i=0
for id in SALES010 SALES020 SALES030; do
  NOTE="${notes[i]}"
  job "$id を起動" "$id" "$DATE"
  NOTE="back が終わると速報比較の依頼ができ、比較の受け持ちが新旧の出力を比べます。右の「新旧の出力」が同じになっています。"
  settle "$run"
  [ "$id" != SALES010 ] || { NOTE="実行ごとの記録です。fore と back のそれぞれに、標準出力・標準エラー・終了コードが残ります。"; look "実行ごとの記録を見る" "$run"; }
  NOTE="速報比較の結果は、運用者がこのコマンドで見ます。request_status=SUCCEEDED、比較ツールの出力は match です。"
  result "$id の速報比較の結果" "$run"
  i=$((i + 1))
done
while sleep 1; do "$FINAL/final-crosscheck-worker.sh" --once; done >/dev/null 2>&1 &
final_worker=$!
NOTE="確報比較は、ジョブスケジューラの日次のジョブです。全体が一致し、終了コード 0 で終わります。"
final
NOTE="見回りは定期のジョブです。異常が無いときは、何も出さずに終了コード 0 で終わります。"
patrol
NOTE="異常の一覧は見出しだけです。"
anomalies

scene=2
use_back v1.0.0
NOTE="back を、円未満の丸めを誤っている版(v1.0.0)に替えます。新実装に誤りがある日を再現します。"
mark env "back を誤りのある版に替える" "back の版: v1.1.0 → v1.0.0"
NOTE="ジョブスケジューラからは正常な日と同じに見えます。fore の出力と終了コード 0 が返ります。"
job "SALES020 を起動" SALES020 "$DATE"
diff020="$run"
NOTE="速報比較が FAILED になりました。右の「新旧の出力」で、金額が 1 円ずつ違う行が分かります。"
settle "$run"
NOTE="記録を見ると、back の標準出力は売上合計が 2 円少なくなっています。"
look "実行ごとの記録を見る" "$run"
NOTE="比較ツールの出力に、新旧の差分がそのまま残っています。"
result "SALES020 の速報比較の結果" "$run"
NOTE="帳票のジョブも、ジョブスケジューラからは正常に見えます。"
job "SALES030 を起動" SALES030 "$DATE"
diff030="$run"
settle "$run"
NOTE="CP932 の帳票の差分も、読める文字で出ます。"
result "SALES030 の速報比較の結果" "$run"
NOTE="確報比較のジョブは、差分を出して終了コード 3 で終わります。ジョブスケジューラは、ここで初めて異常を受け取ります。"
final
NOTE="見回りは alert を標準エラーに出します。検証側の異常なので、終了コードは 0 のままです。"
patrol
NOTE="一覧の next の列に、次に使うコマンドが出ます。"
anomalies
use_back v1.1.0
NOTE="back を直した版(v1.1.0)に戻します。"
mark env "back を直した版に替える" "back の版: v1.0.0 → v1.1.0"
for src in "$diff020" "$diff030"; do
  NOTE="検証側だけをやり直します。本番は動かしません。新しい run_id が付き、元の実行が親になります。"
  cap ops "back だけをやり直す" "$OPS/background-rerun.sh" --source-run-id "$src" --role green
  rerun="$(sed -n 's/^run_id=//p' "$WORK/cap.out")"
  NOTE="やり直した back が終わり、速報比較が動きました。"
  settle "$rerun"
  NOTE="やり直しの速報比較は SUCCEEDED、match です。"
  result "やり直しの速報比較の結果" "$rerun"
done
NOTE="やり直しの履歴です。元の実行と、やり直した実行のつながりが分かります。"
cap ops "やり直しの履歴を見る" "$OPS/run-lineage.sh" --run-id "$rerun"
NOTE="確報比較をもう一度動かすと、一致して終了コード 0 に戻ります。"
final "確報比較(やり直しの後)"
NOTE="見回りは新しい異常を出しません。"
patrol "見回り(やり直しの後)"
NOTE="元の rapid-crosscheck-error の行は一覧に残ります。一覧は管理 DB につながないためで、手引き(recovery.md)に書いてあるとおりの動きです。"
anomalies "異常の一覧(やり直しの後)"

scene=3
NOTE="back だけが終了コード 9 で失敗するジョブです。ジョブスケジューラへは fore の終了コード 0 が返ります。"
job "PROBE_BACKFAIL を起動" PROBE_BACKFAIL
green_done "$run"
NOTE="記録には、back の終了コード 9 が残っています。"
look "実行ごとの記録を見る" "$run"
NOTE="見回りが、back の失敗を alert で知らせます。終了コードは 0 です。"
patrol
NOTE="back が 25 秒かかるジョブです。ジョブスケジューラは待たされません(0.2 秒で返ります)。右の状況では、back がまだ動いています。"
job "PROBE_BACKSLOW を起動" PROBE_BACKSLOW
slow="$run"
wait_for 20 test -e "$WORK/var/facade/$slow/green/impl-process.txt"
NOTE="back だけを中止します。status が RUNNING から ABORTED に変わります。"
cap ops "back だけを中止する" "$OPS/abort-green.sh" --run-id "$slow" --yes
sleep 2
NOTE="back の処理は残っていません。"
mark wait "中止の後"
NOTE="back が終わらないジョブです(300 秒かかる)。ジョブマップの見張りの上限は 1 分です。"
job "PROBE_BACKHANG を起動" PROBE_BACKHANG
hang="$run"
sleep 5
NOTE="まだ上限の内なので、見回りは何も出しません。"
patrol "見回り(5 秒後)"
sleep 122
NOTE="2 分を過ぎました。見回りが hang-suspected の alert を出します。--verbose を付けると、対象ごとの判定も出ます。"
patrol "見回り(2 分を過ぎた後)" --verbose
NOTE="一覧では process が running、next が abort-green.sh です。"
anomalies
NOTE="ハングした back を中止します。"
cap ops "back だけを中止する" "$OPS/abort-green.sh" --run-id "$hang" --yes
sleep 2
patrol "見回り(中止の後)"
NOTE="中止すると、hang-suspected の行は一覧から外れます。"
anomalies "異常の一覧(中止の後)"
NOTE="ハング検知の傾向です。見張りの上限を見直すときに使います。"
cap ops "ハング検知の傾向を見る" "$OPS/hang-detect-trend.sh"

scene=4
NOTE="fore が終了コード 7 で失敗するジョブです。fore の出力と終了コードが、そのまま返ります。"
job "PROBE_FOREFAIL を起動" PROBE_FOREFAIL
NOTE="入力ファイルが無い業務日付です。業務処理の終了コード 1 が返ります。"
job "入力が無い業務日付で SALES010 を起動" SALES010 20991231
NOTE="引数の誤りです。業務処理の終了コード 2 が返ります。"
job "誤った引数で SALES010 を起動" SALES010 2026
NOTE="ジョブマップに無いジョブです。relay-gate のエラーで、終了コード 2 が返ります。"
job "ジョブマップに無いジョブを起動" NO_SUCH_JOB
sleep 2
NOTE="back も同じ理由で失敗しているので、見回りは back の失敗を知らせます。"
patrol

scene=5
before="$(last_run)"
t0=$(date +%s.%N)
"$BIN/relay-gate.sh" PROBE_LONG >"$WORK/stdout.term" 2>"$WORK/stderr.term" &
launcher=$!
wait_for 20 changed_run "$before"
run="$(last_run)"
wait_for 20 test -e "$WORK/var/facade/$run/green/started-at.txt"
sleep 2
NOTE="60 秒かかるジョブを起動しました。まだ終わっていません。fore と back の両方が動いています。"
mark start "PROBE_LONG を起動(実行中)" "$BIN/relay-gate.sh PROBE_LONG"
kill -TERM "$launcher"
status=0
wait "$launcher" || status=$?
t1=$(date +%s.%N)
NOTE="ジョブスケジューラが TERM で停止しました。終了コード 6 と status=aborted が返ります。fore も back も止まっています。"
rec sched "PROBE_LONG を停止する(TERM)" "kill -TERM <relay-gate.sh の PID>   # relay-gate.sh PROBE_LONG の結果" \
  "$(cat "$WORK/stdout.term")" "$(cat "$WORK/stderr.term")" "$status" "$(printf '%.1f' "$(echo "$t1 - $t0" | bc)")"
sleep 3
before="$(last_run)"
"$BIN/relay-gate.sh" PROBE_3S >"$WORK/kill.out" 2>"$WORK/kill.err" &
launcher=$!
wait_for 20 changed_run "$before"
run="$(last_run)"
sleep 1
NOTE="3 秒かかるジョブを起動しました。実行中です。"
mark start "PROBE_3S を起動(実行中)" "$BIN/relay-gate.sh PROBE_3S"
kill -KILL "$launcher"
status=0
wait "$launcher" 2>/dev/null || status=$?
NOTE="入口の relay-gate.sh が強制終了(KILL)されました。呼び出し元には何も返りません(137 は、KILL されたことを示すシェルの値です)。fore の処理は動き続けています。"
rec sched "入口を強制終了する(KILL)" "kill -KILL <relay-gate.sh の PID>   # relay-gate.sh PROBE_3S の結果" "$(cat "$WORK/kill.out")" "$(cat "$WORK/kill.err")" "$status" ""
wait_for 20 test -e "$WORK/var/facade/$run/blue/exitcode.txt"
sleep 1
NOTE="fore は最後まで動き、結果が記録に残りました。終了コードは 0 です。"
look "実行ごとの記録を見る" "$run"
NOTE="受け取り手のいない本番の結果を、見回りが level=error で知らせます。本番の異常なので、見回りの終了コードは 6 です。"
patrol
NOTE="一覧の rerun は check、next は確かめる記録の場所です。"
anomalies

scene=6
before="$(last_run)"
"$BIN/relay-gate.sh" PROBE_3S >"$WORK/first.out" 2>"$WORK/first.err" &
first=$!
wait_for 20 changed_run "$before"
sleep 1
NOTE="同じジョブの 1 つ目を起動しました。実行中です。"
mark start "PROBE_3S の 1 つ目を起動(実行中)" "$BIN/relay-gate.sh PROBE_3S"
NOTE="1 つ目が終わらないうちに、2 つ目を起動します。relay-gate は止めません(多重起動の制御は、ジョブスケジューラに任せる仕様です)。"
job "PROBE_3S の 2 つ目を起動" PROBE_3S
status=0
wait "$first" || status=$?
NOTE="1 つ目も終了コード 0 で終わりました。"
rec sched "1 つ目の結果" "$BIN/relay-gate.sh PROBE_3S   # 1 つ目" "$(cat "$WORK/first.out")" "$(cat "$WORK/first.err")" "$status" ""
sleep 3
drain
NOTE="残っていた速報比較の依頼が片付きました。"
mark wait "検証側と速報比較が終わるのを待つ"

scene=7
rm -rf "$WORK/data/back/$DATE"
NOTE="back の出力を消して、取込からやり直します。"
mark env "back の出力を消す" "rm -rf data/back/$DATE"
NOTE="back の取込だけが 8 秒かかるジョブです。本番はすぐに返ります。"
job "SALES010_SLOW を起動" SALES010_SLOW "$DATE"
slow="$run"
NOTE="前のジョブの back(取込)がまだ動いているうちに、次のジョブ(集計)を起動します。本番はすぐに返ります。集計の back は、まだ始まっていません。"
job "SALES020 を起動" SALES020 "$DATE"
next="$run"
green_done "$slow" 60
NOTE="back の取込が終わりました。"
mark wait "back の取込が終わるのを待つ"
NOTE="集計の back は、取込の back が終わってから動きました。新旧の出力は同じです。"
settle "$next" 60
NOTE="back が動き始めた時刻です。集計の back は、取込の back の後です。"
cap look "back が動き始めた時刻を見る" bash -c 'cd "$1" && for r in "$2" "$3"; do printf "%s\n  green/started-at.txt=%s  green/exitcode.txt=%s\n" "$r" "$(cat "$r/green/started-at.txt")" "$(cat "$r/green/exitcode.txt")"; done' _ "$WORK/var/facade" "$slow" "$next"
NOTE="速報比較は match です。predecessors_failed には、前に失敗した検証側の実行が並びます。"
result "SALES020 の速報比較の結果" "$next"

scene=8
kill "$final_worker" && wait "$final_worker" 2>/dev/null
pg_stop
NOTE="管理 DB(PostgreSQL のコンテナ)を止めます。"
mark env "管理 DB を止める" "podman stop sample-batch-db-host"
NOTE="管理 DB が止まっていても、本番は待たされず、終了コード 0 で返ります。"
job "SALES010 を起動" SALES010 "$DATE"
green_done "$run" 60
NOTE="fore も back も終わっています。速報比較の依頼は、管理 DB に書けていません。"
look "実行ごとの記録を見る" "$run"
pg_start
NOTE="管理 DB を起動し直します。"
mark env "管理 DB を起動する" "podman start sample-batch-db-host"
NOTE="見回りが、比較の抜け(compare-missing)を alert で知らせます。"
patrol "見回り(管理 DB の復旧後)"
sleep 6
NOTE="同じ異常は 2 回知らせません。"
patrol "見回り(もう一度)"
anomalies

scene=9
use_flags background foreground background
NOTE="feature-flag.env を書き換えて、back を本番、fore を検証側にします。"
mark env "back を本番にする" "feature-flag.env: BLUE_MODE=background GREEN_MODE=foreground RAPID_CROSSCHECK_MODE=background"
NOTE="ジョブスケジューラへ返るのは back の出力です。fore は裏で動きます。"
job "SALES020 を起動" SALES020 "$DATE"
settle "$run"
NOTE="動作確認用のジョブで、標準出力が back のものだと分かります。"
job "PROBE_OK を起動" PROBE_OK
NOTE="back が失敗すれば、その終了コード 9 が返ります。"
job "PROBE_BACKFAIL を起動" PROBE_BACKFAIL
use_flags off foreground off
NOTE="fore を止め、back だけの運用にします。"
mark env "back だけにする" "feature-flag.env: BLUE_MODE=off GREEN_MODE=foreground RAPID_CROSSCHECK_MODE=off"
NOTE="back だけが動きます。fore の記録はできません。"
job "PROBE_OK を起動" PROBE_OK
sleep 1
cap look "記録の置き場を見る" bash -c 'cd "$1" && ls' _ "$WORK/var/facade/$run"
use_flags foreground off off
NOTE="切り戻しです。fore だけの運用に戻します。"
mark env "fore だけに戻す" "feature-flag.env: BLUE_MODE=foreground GREEN_MODE=off RAPID_CROSSCHECK_MODE=off"
NOTE="fore の出力が返ります。"
job "PROBE_OK を起動" PROBE_OK
use_flags foreground background background
jq -n --arg work "$WORK" --arg date "$(date +%F)" --arg relay_gate "$(git -C "$RELAY_GATE_SRC" rev-parse --short HEAD)" \
  --arg fore "$(git -C "$FORE_REPO" rev-parse --short HEAD)" --arg good "${BACK_VERSIONS[v1.1.0]:0:7}" --arg bad "${BACK_VERSIONS[v1.0.0]:0:7}" \
  '{work:$work,date:$date,relay_gate:$relay_gate,fore:$fore,back_good:$good,back_bad:$bad}' >"$WORK/replay/meta.json"
mkdir -p "$BACK_REPO/docs"
python3 "$REPLAY/build.py" "$WORK/replay" "$REPLAY/template.html" "$BACK_REPO/docs/index.html"
