#!/usr/bin/env bash
# 2 つのサーバーで記録の置き場を共有したときの確認。サーバーの代わりに、ホスト名と PID 名前空間が別のコンテナを 2 つ立て、
# 設定・設置先・記録の置き場を同じ場所で共有する。setup.sh host で作った環境で動かす
# 本物のサーバー 2 台で確かめるときは、SERVERS="<A の ssh 先> <B の ssh 先>" を渡す。置き場(WORK)とこのリポジトリは、
# 2 台とも同じパスで見えるようにしておく(NFS など)。A は途中で電源を落とすので、置き場や管理 DB を持たせない
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/checks.sh"
[ "$MODE" = host ] || { echo "run with host" >&2; exit 2; }
OPS="$INSTALL/ops/bin"
if [ -n "${SERVERS:-}" ]; then
  read -r server_a server_b <<<"$SERVERS"
  # 引数: サーバー(a | b) コマンド...
  on() {
    local dest="server_$1"
    shift
    ssh "${!dest}" "RELAY_GATE_CONFIG_DIR=$RELAY_GATE_CONFIG_DIR RELAY_GATE_ARTIFACT_ROOT=$RELAY_GATE_ARTIFACT_ROOT RELAY_GATE_LOG_DIR=$RELAY_GATE_LOG_DIR" \
      "PGSERVICEFILE=$PGSERVICEFILE COMPARE_DATA_DIR=$COMPARE_DATA_DIR $(printf '%q ' "$@")"
  }
  lose_a() { ssh "$server_a" sudo -n systemctl poweroff -ff >/dev/null 2>&1; sleep 3; }
else
  for server in a b; do
    podman rm -f -t 0 "app-$server" >/dev/null 2>&1
    podman run -d --name "app-$server" --hostname "app-$server" --network=host -v "$WORK:$WORK" -v "$HERE:$HERE:ro" \
      -e RELAY_GATE_CONFIG_DIR -e RELAY_GATE_ARTIFACT_ROOT -e RELAY_GATE_LOG_DIR -e PGSERVICEFILE -e COMPARE_DATA_DIR \
      localhost/sample-batch-back:v1.1.0 sleep infinity >/dev/null || exit 1
  done
  on() { local server="$1"; shift; podman exec "app-$server" "$@"; }
  lose_a() { podman rm -f -t 0 app-a >/dev/null; }
fi
# サーバーで業務ジョブを動かす。結果は status / run
# 引数: サーバー JOB_ID [PARAM...]
job_on() {
  local server="$1" before
  shift
  before="$(ls "$WORK/var/facade" 2>/dev/null)"
  on "$server" "$INSTALL/facade/bin/relay-gate.sh" "$@" >/dev/null 2>&1
  status=$?
  run="$(comm -13 <(echo "$before") <(ls "$WORK/var/facade") | grep -- "-$1-" | tail -n 1)"
}
in_order() { [ ! "$(back "$1")/exitcode.txt" -nt "$(back "$2")/started-at.txt" ]; }
probes() { on "$1" pgrep -fc "probe(\.sh)? --sleep $2" || true; }
use_back v1.1.0
use_flags foreground background background

echo "## 1. 順番: サーバー A で取込(back が遅い)、サーバー B で集計"
job_on a SALES010_SLOW "$DATE"; first="$run"
job_on b SALES020 "$DATE"; second="$run"
ok "B の本番は待たない" '[ "$status" = 0 ]'
wait_file "$second" exitcode.txt
ok "B の back は、A の back が終わってから動いた" 'grep -qx "run_id=$first" "$(back "$second")/waiting.txt" && in_order "$first" "$second"'
for try in {1..6}; do on b "$INSTALL/rapid-crosscheck/bin/rapid-crosscheck-worker.sh" --once >/dev/null 2>&1; done
result="$(on b "$INSTALL/rapid-crosscheck/bin/rapid-crosscheck-result.sh" --run-id "$second" --show-output 2>&1)"
ok "B で動かした速報比較が一致" '[[ "$result" == *"match: $DATE/SALES020"* ]]'

echo "## 2. A で動いている back を、B から見回り、中止する"
job_on a PROBE_BACKSLOW x; slow="$run"
sleep 2
patrol="$(on b "$OPS/hang-detector.sh" 2>&1)"
ok "B の見回りは、A で動いている back を異常としない" '[[ "$patrol" != *"$slow"* ]]'
on b "$OPS/abort-green.sh" --run-id "$slow" --yes >/dev/null 2>&1
ok "B から中止できる" '[ $? = 0 ] && [ -e "$(back "$slow")/aborted.txt" ]'
sleep 1
ok "A の処理が止まっている" '[ "$(probes a 25)" = 0 ]'

echo "## 3. A で動いている本番を、B から見回り、中止する"
on a "$INSTALL/facade/bin/relay-gate.sh" PROBE_LONG y >/dev/null 2>&1 &
launcher=$!
sleep 4
long="$(ls "$WORK/var/facade" | grep -- -PROBE_LONG- | tail -n 1)"
patrol="$(on b "$OPS/hang-detector.sh" 2>&1)"
ok "B の見回りは、A で動いている本番を異常としない" '[[ "$patrol" != *"$long"* ]]'
on b "$OPS/abort-blue.sh" --run-id "$long" --yes >/dev/null 2>&1
ok "B から中止できる" '[ $? = 0 ]'
wait "$launcher"
ok "A の入口は終了コード 6(中断)で終わる" '[ $? = 6 ]'
ok "A の処理が止まっている" '[ "$(probes a 60)" = 0 ]'

echo "## 4. 片方のサーバーが消える"
job_on a PROBE_BACKSLOW z; lost="$run"
sleep 2
lose_a
job_on b PROBE_OK w; next="$run"
ok "B の本番は動く" '[ "$status" = 0 ]'
echo BACKGROUND_WAIT_LIMIT_SEC=5 >>"$WORK/config/job-runtime.env"
job_on b PROBE_OK v; next="$run"
wait_file "$next" exitcode.txt
ok "消えたサーバーの back は、待つ上限を過ぎたら待たずに動き、記録に残る" 'grep -qx "run_id=$lost result=timeout" "$(back "$next")/predecessors.txt"'
sed -i /BACKGROUND_WAIT_LIMIT_SEC/d "$WORK/config/job-runtime.env"

[ -n "${SERVERS:-}" ] || podman rm -f -t 0 app-a app-b >/dev/null 2>&1
echo "$MODE failed=$failed"
exit "$failed"
