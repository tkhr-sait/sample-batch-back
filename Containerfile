# 新実装(back)の業務処理のイメージ。relay-gate は入れない(起動時に重ねる)
FROM docker.io/library/ubuntu:24.04
# procps(ps)は relay-gate に、postgresql-client は完了通知が管理 DB に書くために要る
RUN apt-get update && apt-get install -y --no-install-recommends python3 procps postgresql-client && rm -rf /var/lib/apt/lists/*
COPY bin /opt/sample-batch/back/bin
COPY src /opt/sample-batch/back/src
