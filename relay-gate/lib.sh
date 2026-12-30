#!/usr/bin/env bash
# 検証環境の組み立てと、確認の補助。setup.sh と verify.sh が読み込む
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BACK_REPO="$(dirname "$HERE")"
FORE_REPO="${FORE_REPO:-$(dirname "$BACK_REPO")/sample-batch-fore}"
RELAY_GATE_SRC="${RELAY_GATE_SRC:?relay-gate のリポジトリの場所を指定する}"
MODE="${1:?host | podman | ssh}"
WORK="${WORK:-$HOME/relay-gate-verify/$MODE}"
# 3 つの形を同時に動かせるように、管理 DB は形ごとに分ける
declare -A ports=([host]=55431 [podman]=55432 [ssh]=55433)
PGPORT_TEST="${ports[$MODE]:?unknown mode: $MODE}"
PG_CONTAINER="sample-batch-db-$MODE"
DATE=20261228
# 新実装の版と、そのコミット
declare -A BACK_VERSIONS=([v1.0.0]=ca4af21cb562da909a9aa7329ffbf4c09c7671f7 [v1.1.0]=d42b073c8cdebd994cdd6ef1782e433d0873cbf6)

export RELAY_GATE_CONFIG_DIR="$WORK/config" RELAY_GATE_ARTIFACT_ROOT="$WORK/var" RELAY_GATE_LOG_DIR="$WORK/log"
export PGSERVICEFILE="$WORK/pg_service.conf" COMPARE_DATA_DIR="$WORK/data"
# setup.sh が、relay-gate をここへ設置する
INSTALL="$WORK/relay-gate"

pg_start() {
  podman start "$PG_CONTAINER" >/dev/null
  until psql -Xqtc 'SELECT 1' service=admin >/dev/null 2>&1; do sleep 0.2; done
}
pg_stop() { podman stop -t 5 "$PG_CONTAINER" >/dev/null; }

# 新実装の版を切り替える
# 引数: 版(BACK_VERSIONS のキー)
use_back() {
  rm -f "$WORK/impl/back"
  ln -s "back-$1" "$WORK/impl/back"
  if [ "$MODE" = podman ]; then
    sed -i "s|^JOB_IMAGE_GREEN=.*|JOB_IMAGE_GREEN=localhost/sample-batch-back:$1|" "$INSTALL/facade/bin/relay-gate.env"
  fi
}

# 引数: BLUE_MODE GREEN_MODE RAPID_CROSSCHECK_MODE
use_flags() {
  local home="$INSTALL"
  [ "$MODE" != podman ] || home=/opt/relay-gate
  cat >"$WORK/config/feature-flag.env" <<EOF
BLUE_MODE=$1
GREEN_MODE=$2
RAPID_CROSSCHECK_MODE=$3
BLUE_IMPL=sample-batch-fore
GREEN_IMPL=sample-batch-back
BLUE_RUNNER=$home/facade/runners/standard-runner.sh
GREEN_RUNNER=$home/facade/runners/standard-runner.sh
RAPID_CROSSCHECK_RUNNER=$home/rapid-crosscheck/bin/rapid-crosscheck-runner.sh
RAPID_CROSSCHECK_WORKER=$home/rapid-crosscheck/bin/rapid-crosscheck-worker.sh
EOF
}

# ジョブマップ 1 枚を書く
# 引数: ファイル名 host スクリプトの置き場 拡張子 出力先(fore | back)。残りは「JOB_ID スクリプト名 追加の固定引数」の行(標準入力)
write_job_map() {
  local job script extra params target=""
  [ -z "$2" ] || target="$2,batch"
  {
    echo 'job_id,host,user,work_dir,script,fixed_params,hang_detect_limit_minutes,map_version'
    while read -r job script extra; do
      case "$script" in
        probe) params="$extra" ;;
        *) params="--in $WORK/data/in --out $WORK/data/$5 $extra" ;;
      esac
      params="$(printf '%s\n' $params | sed '/^$/d; s/.*/""&""/' | paste -sd, -)"
      echo "$job,${target:-,},/tmp,$3/$script$4,\"[$params]\",1,v1"
    done
  } >"$WORK/config/$1"
}
