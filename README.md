# sample-batch-back

relay-gate を試すためのサンプル業務の、新実装(back)です。Python で書いてあります。旧実装は [sample-batch-fore](https://github.com/tkhr-sait/sample-batch-fore) です。架空の業務で、実データは含みません。

## ジョブ

| JOB_ID | コマンド | 内容 |
|---|---|---|
| SALES010 | `bin/import_orders` | 受注 CSV を検査して取り込む |
| SALES020 | `bin/daily_sales` | 店舗と商品分類ごとに売上を集計する |
| SALES030 | `bin/store_report` | 店舗ごとの帳票を作る(CP932・CRLF) |
| PROBE_* | `bin/probe` | 待ち時間と終了コードを指定できる動作確認用 |

引数は `--in <入力> --out <出力> [--import-dir <取込結果>] 業務日付` です。

検証では、次の 2 つの版を使い分けます。

- `v1.0.0`(コミット `ca4af21`): 円未満の丸めを誤っている版です。クロスチェックで見つかることを試すために残しています。`test/run.sh` もこの版では失敗します
- `v1.1.0`(コミット `d42b073`): 旧実装と同じ結果になる版です

業務処理だけの確認は `test/run.sh` です。

## relay-gate での検証

一般ユーザーで動かします。要るものは rootless の Podman、`psql`、`ssh`、`git` です。sample-batch-fore を隣のディレクトリに置きます。

```sh
export RELAY_GATE_SRC=<relay-gate のリポジトリ>
relay-gate/setup.sh podman    # 環境を作る(~/relay-gate-verify/podman)
relay-gate/verify.sh podman   # 場面を順に動かして確かめる(1〜2 分)
```

`podman` のところは次の 3 つから選びます。3 つを同時に動かせます。管理 DB は、どれも PostgreSQL 17 のコンテナです。

| 形 | 業務処理の動かし方 |
|---|---|
| `host` | サーバーで直接動かす |
| `podman` | 新旧別々のイメージを、実行のたびにコンテナで動かす |
| `ssh` | 新旧別々のサーバー(sshd のコンテナ)へ SSH で入って動かす。`~/.ssh/config` の先頭に読み込みの行を 1 行足す |

イメージは手元で作るだけで、どこにも push しません。 外へつながらないサーバーでは、作ったイメージを `podman save` / `podman load` で運び、`SKIP_IMAGE_BUILD=1` を付けて `setup.sh` を動かします。

SELinux が有効なサーバーで `podman` の形を試すときは、`setup.sh` の後に `chcon -R -t container_file_t ~/relay-gate-verify/podman` を実行します。

後片付け:

```sh
podman rm -f -v sample-batch-db-host sample-batch-db-podman sample-batch-db-ssh fore-server back-server
rm -rf ~/relay-gate-verify
```

### 検証の様子をコマ送りで見る

場面を順に動かしたときの様子を、1 コマずつ再生できるページにしてあります。

<https://tkhr-sait.github.io/sample-batch-back/>

コマごとに、実行したコマンド、呼び出し元(ジョブスケジューラや運用者)に返った標準出力・標準エラー・終了コード、その時点の状況(fore と back の実行状態、比較の結果、異常の一覧、新旧の出力の差分)が見られます。出力は、実際に動かして採取したものです。

ページ(`docs/index.html`)を作り直すには、サーバーで直接動かす形(`host`)の環境で次を動かします。`jq`、`bc`、`python3` も要ります。5 分ほどかかります。

```sh
relay-gate/setup.sh host && relay-gate/replay/capture.sh host
```

## 検証で分かった注意点

relay-gate は、back を本番の実績と同じ順番で動かします。前のジョブの back が終わる前に、次の back が動くことはありません。確かめるには次を動かします。

```sh
relay-gate/setup.sh podman && relay-gate/verify-background-order.sh podman   # host、ssh でも動く
# 遅い環境では、back が遅い取込の待ち時間を延ばして作る: SLOW_WAIT_SEC=40 relay-gate/setup.sh podman
```

この機能が無い版の relay-gate で試すと、SALES010 の back が長引いたとき、SALES020 の back は取込結果が無いか、前回の取込結果のまま動き、業務処理が正しくても「差分あり」になります。

### 切り替えの通し

`feature-flag.env` だけを書き換えて、fore 単独 → 並行稼働 → back を本番 → back 単独 → 切り戻し と進められることを確かめます。

```sh
relay-gate/setup.sh podman && relay-gate/verify-cutover.sh podman   # host、ssh でも動く
```

### 2 つのサーバーで記録の置き場を共有する

サーバーの代わりのコンテナを 2 つ立て、設定・設置先・記録の置き場を共有して確かめます。片方で動かした back をもう片方から見回り、中止でき、back の順番もサーバーをまたいで守られます。

```sh
relay-gate/setup.sh host && relay-gate/verify-shared.sh host
```

本物のサーバー 2 台(A と B)で確かめるときは、置き場とこのリポジトリを 2 台から同じパスで見えるようにし(NFS なら `lookupcache=positive` を付けてマウントします)、B の側で動かします。A は途中で電源を落とします。

```sh
export WORK=/mnt/share/host
relay-gate/setup.sh host && SERVERS="<A の ssh 先> <B の ssh 先>" relay-gate/verify-shared.sh host
```

### fore の取込が入力を片づけるとき

fore の取込が、読んだ入力を入力の置き場から片づける場合(`--done-dir`)です。back は fore の後から読むことがあるので、同じ場所を読ませると入力が無く失敗します。back には入力の複製を読ませます。

```sh
relay-gate/setup.sh podman && relay-gate/verify-consume.sh podman   # host、ssh でも動く
```

### fore と back でジョブの流れや粒度が違うとき

ジョブスケジューラが起動するのは fore のジョブなので、back の側はジョブマップの対応付けで合わせます。

```sh
relay-gate/setup.sh podman && relay-gate/verify-mapping.sh podman   # host、ssh でも動く
```

| back の形 | 対応付け | 結果 |
|---|---|---|
| 2 つのジョブが 1 つの処理にまとまった | 先のジョブに、まとめた処理を割り当てる。後のジョブには、何もせず 0 で終わるスクリプトを割り当てる | 速報・確報とも一致 |
| ジョブの前に追加の処理が要る | そのジョブに、追加の処理と元の処理を続けて行うスクリプトを割り当てる | 速報・確報とも一致 |
| 対応する処理が無いジョブを、ジョブマップに書かない | (勧めない) | back が設定エラーで終わり、見回りが毎回知らせる。何もしないスクリプトを割り当てる |

比べる時点で fore と back の出力がそろうように割り当てます。back が先のジョブでまとめて出力しても、relay-gate は back を本番の実績と同じ順番で動かすので、後のジョブの比較までに出力がそろいます。

## ライセンス

MIT License([LICENSE](LICENSE))
