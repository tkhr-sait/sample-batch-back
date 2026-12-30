#!/usr/bin/env bash
# 検証環境を作る(前の環境は作り直す)。一般ユーザーで動かす。
#   RELAY_GATE_SRC=<relay-gate のリポジトリ> relay-gate/setup.sh host|podman|ssh
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
[ "$(id -u)" -ne 0 ] || { echo "run as a non-root user" >&2; exit 2; }

podman rm -f -v "$PG_CONTAINER" >/dev/null 2>&1 || true
rm -rf -- "$WORK"
mkdir -p "$WORK"/{config,var,log,relay-gate,impl,data/{in,fore,back}}
cp -r "$BACK_REPO/test/data/." "$WORK/data/in/"

# relay-gate を設置する(試す版は、RELAY_GATE_SRC で取り出してあるもの)
cp -r "$RELAY_GATE_SRC"/{facade,rapid-crosscheck,final-crosscheck,ops} "$INSTALL/"

# 新旧の実装を版ごとに取り出す
mkdir "$WORK/impl/fore"
git -C "$FORE_REPO" archive HEAD | tar -x -C "$WORK/impl/fore"
for tag in "${!BACK_VERSIONS[@]}"; do
  mkdir "$WORK/impl/back-$tag"
  git -C "$BACK_REPO" archive "${BACK_VERSIONS[$tag]}" | tar -x -C "$WORK/impl/back-$tag"
done

# 管理 DB(PostgreSQL のコンテナ。この環境だけで使うので、パスワードは付けず、このサーバーの中からだけつなげる)
printf '[%s]\nhost=127.0.0.1\nport=%s\ndbname=relay_gate\nuser=%s\n\n' \
  admin "$PGPORT_TEST" postgres relaygate-db "$PGPORT_TEST" app_rw >"$PGSERVICEFILE"
podman create --name "$PG_CONTAINER" -p "127.0.0.1:$PGPORT_TEST:5432" -e POSTGRES_HOST_AUTH_METHOD=trust \
  -e POSTGRES_DB=relay_gate docker.io/library/postgres:17 >/dev/null
pg_start
psql -Xq -v ON_ERROR_STOP=1 -f "$RELAY_GATE_SRC/ops/migrations/0001_create_tables.sql" service=admin
psql -Xq -v ON_ERROR_STOP=1 service=admin <<'SQL'
CREATE ROLE app_rw LOGIN;
GRANT SELECT, INSERT, UPDATE ON parallel_runs, slot_executions, rapid_runs, rapid_crosscheck_requests, final_crosscheck_requests, monitor_records TO app_rw;
SQL

# relay-gate の設定
cat >"$WORK/config/rapid-crosscheck.env" <<EOF
RAPID_DB_CONN_REF=relaygate-db
RAPID_COMPARE_COMMAND=$HERE/compare.sh --job {job_id} {params}
EOF
cat >"$WORK/config/final-crosscheck.env" <<EOF
FINAL_DB_CONN_REF=relaygate-db
FINAL_COMPARE_COMMAND=$HERE/compare.sh --full
FINAL_POLL_INTERVAL_SEC=1
FINAL_POLL_LIMIT_SEC=120
EOF
echo 'HANG_DB_CONN_REF=relaygate-db' >"$WORK/config/hang-detector.env"
printf 'STOP_TIMEOUT_SEC=10\nCOMPLETION_NOTICE_LIMIT_SEC=5\n' >"$WORK/config/job-runtime.env"

fore_dir="$WORK/impl/fore/bin" back_dir="$WORK/impl/back/bin" fore_host="" back_host=""
case "$MODE" in
  podman) fore_dir=/opt/sample-batch/fore/bin back_dir=/opt/sample-batch/back/bin ;;
  ssh) fore_host=fore-server back_host=back-server ;;
esac
write_job_map blue-job-map.csv "$fore_host" "$fore_dir" .sh fore <<'EOF'
SALES010 import_orders
SALES010_SLOW import_orders
SALES020 daily_sales
SALES030 store_report
PROBE_OK probe
PROBE_FOREFAIL probe --exit 7
PROBE_BACKFAIL probe
PROBE_BACKSLOW probe
PROBE_3S probe --sleep 3
PROBE_LONG probe --sleep 60
EOF
# 遅い環境では、SLOW_WAIT_SEC で「back が遅い取込」の待ち時間を延ばす
write_job_map green-job-map.csv "$back_host" "$back_dir" "" back <<EOF
SALES010 import_orders
SALES010_SLOW import_orders --wait ${SLOW_WAIT_SEC:-8}
SALES020 daily_sales
SALES030 store_report
PROBE_OK probe
PROBE_FOREFAIL probe
PROBE_BACKFAIL probe --exit 9
PROBE_BACKSLOW probe --sleep 25
PROBE_3S probe --sleep 3
PROBE_LONG probe --sleep 60
EOF

# 業務ジョブの起動の設定。background-rerun.sh も同じファイルを読む
{
  echo "LAUNCH_WITH=$([ "$MODE" = podman ] && echo podman || echo host)"
  printf 'RELAY_GATE_CONFIG_DIR=%s\nRELAY_GATE_ARTIFACT_ROOT=%s\nRELAY_GATE_LOG_DIR=%s\n' "$WORK/config" "$WORK/var" "$WORK/log"
} >"$INSTALL/facade/bin/relay-gate.env"
ln -s ../../facade/bin/relay-gate.env "$INSTALL/ops/bin/relay-gate.env"

if [ "$MODE" = podman ]; then
  # SKIP_IMAGE_BUILD=1 なら、作ってあるイメージをそのまま使う(外へつながらない環境で、podman load したとき)
  if [ "${SKIP_IMAGE_BUILD:-}" != 1 ]; then
    for tag in "${!BACK_VERSIONS[@]}"; do
      podman build -q --network=host -t "localhost/sample-batch-back:$tag" "$WORK/impl/back-$tag"
    done
    podman build -q --network=host -t localhost/sample-batch-fore:v1.0.0 "$WORK/impl/fore"
    # 新旧それぞれのイメージに、relay-gate の要るコマンドがそろっているかを確かめる
    for image in sample-batch-back:v1.1.0 sample-batch-fore:v1.0.0; do
      podman build -q --network=host -f "$RELAY_GATE_SRC/container/Containerfile" --target relay-gate \
        --build-arg "JOB_IMAGE=localhost/$image" --build-arg EXTRA_COMMANDS=psql -t localhost/relay-gate:verify "$RELAY_GATE_SRC"
    done
  fi
  cat >>"$INSTALL/facade/bin/relay-gate.env" <<EOF
RELAY_GATE_IMAGE=localhost/relay-gate:verify
JOB_IMAGE=localhost/sample-batch-fore:v1.0.0
JOB_IMAGE_BLUE=localhost/sample-batch-fore:v1.0.0
JOB_IMAGE_GREEN=localhost/sample-batch-back:v1.1.0
CONTAINER_ARGS_FILE=$WORK/container-args
EOF
  cat >"$WORK/container-args" <<EOF
--network=host
--volume=$WORK/data:$WORK/data
--volume=$PGSERVICEFILE:$PGSERVICEFILE:ro
--env=PGSERVICEFILE=$PGSERVICEFILE
--env=TZ=Asia/Tokyo
EOF
fi

if [ "$MODE" = ssh ]; then
  # 新旧の実装サーバーの代わりに、sshd だけを動かすコンテナを 2 つ立てる
  podman build -q --network=host -t localhost/sample-batch-sshd -f "$HERE/Containerfile.sshd" "$HERE"
  ssh-keygen -q -t ed25519 -N '' -f "$WORK/id_ed25519"
  port=22201
  for side in fore back; do
    podman rm -f "$side-server" >/dev/null 2>&1 || true
    podman run -d --name "$side-server" --hostname "$side-server" -p "127.0.0.1:$port:22" --userns=keep-id:uid=1000,gid=1000 --user=0 \
      -v "$WORK/id_ed25519.pub:/etc/ssh/batch_keys:ro" -v "$WORK/impl:$WORK/impl:ro" -v "$WORK/data:$WORK/data" localhost/sample-batch-sshd
    port=$((port + 1))
  done
  mkdir -p -m 700 "$HOME/.ssh"
  cat >"$HOME/.ssh/relay-gate-verify.conf" <<EOF
Host fore-server
  Port 22201
Host back-server
  Port 22202
Host fore-server back-server
  HostName 127.0.0.1
  IdentityFile $WORK/id_ed25519
  UserKnownHostsFile $WORK/known_hosts
  StrictHostKeyChecking accept-new
EOF
  # 利用者の設定は残し、先頭に読み込みの行だけを足す
  if ! grep -qs '^Include relay-gate-verify.conf$' "$HOME/.ssh/config"; then
    { echo 'Include relay-gate-verify.conf'; cat "$HOME/.ssh/config" 2>/dev/null || true; } >"$WORK/ssh_config"
    install -m 600 "$WORK/ssh_config" "$HOME/.ssh/config"
  fi
fi

use_back v1.1.0
use_flags foreground background background
echo "ready: $WORK"
