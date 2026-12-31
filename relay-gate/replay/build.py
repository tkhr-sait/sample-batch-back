#!/usr/bin/env python3
# capture.sh が採取した記録から、コマ送り再生のページ(1 ファイル)を作る
#   build.py <採取した記録のディレクトリ> <template.html> <出力する HTML>
import json, os, re, sys
src, template, out = sys.argv[1:4]
cap, inputs_path = f"{src}/capture.jsonl", f"{src}/inputs.json"
meta = json.load(open(f"{src}/meta.json", encoding="utf-8"))
W = meta["work"]
SHOWN = "~/" + os.path.relpath(W, os.path.expanduser("~"))
# 表示では、relay-gate のコマンドの置き場を省き、検証環境の場所を ~ からの形にする
def short(s):
    if not isinstance(s, str):
        return s
    s = re.sub(re.escape(W) + r"/relay-gate/(facade|ops|rapid-crosscheck|final-crosscheck)/bin/", "", s)
    return s.replace(W, SHOWN)
SCENES = {"1": "正常な日", "2": "back に誤りがある日", "3": "back の失敗・遅れ・ハング", "4": "fore の失敗", "5": "停止と強制終了",
          "6": "同じジョブの重なり", "7": "back の順番", "8": "管理 DB の停止", "9": "切り替えと切り戻し"}
pool, index, frames = [], {}, []
for line in open(cap, encoding="utf-8"):
    r = json.loads(line)
    cmd = r["cmd"]
    if cmd.startswith("bash -c"):
        args = cmd.split(" _ ", 1)[1].split()
        if r["title"] == "実行ごとの記録を見る":
            cmd = f"{args[0]}/ の blue/ と green/ にある exitcode.txt、stdout.log、stderr.log"
        elif r["title"] == "記録の置き場を見る":
            cmd = f"ls {args[0]}"
            r["who"] = "ops"
        else:
            cmd = f"{args[0]}/ の 2 つの実行の green/started-at.txt と green/exitcode.txt"
    snap = r["snap"]
    fmap = {}
    for k, v in snap["files"].items():
        if v not in index:
            index[v] = len(pool)
            pool.append(v)
        fmap[k] = index[v]
    snap["files"] = fmap
    snap["anomalies"] = short(snap["anomalies"])
    frames.append({"scene": r["scene"], "who": r["who"], "title": r["title"], "note": r["note"], "cmd": short(cmd),
                   "stdout": short(r["stdout"]), "stderr": short(r["stderr"]), "exit": r["exit"], "sec": r["sec"], "at": r["at"], "snap": snap})
inputs = {k: short(v) for k, v in json.load(open(inputs_path, encoding="utf-8")).items()}
data = {
    "frames": frames, "pool": pool, "scenes": SCENES, "inputs": inputs,
    "env": f"{meta['date']} に実行。relay-gate は {meta['relay_gate']}、fore は sample-batch-fore({meta['fore']})、back は sample-batch-back の v1.1.0({meta['back_good']})と v1.0.0({meta['back_bad']})。サーバーで直接動かす形(host)、管理 DB は PostgreSQL 17 のコンテナ。",
    "foot": f"出力は、この実行で採取したものをそのまま載せています。表示では、relay-gate のコマンドの置き場({SHOWN}/relay-gate/*/bin/)を省いて名前だけにしました。時刻は日本時間(JST)です。サーバーの時計を日本時間にして動かしました。relay-gate が UTC で書く項目(started-at.txt の Z 付きの時刻)はそのままです。← → キーでコマ送り、スペースキーで再生と停止ができます。PROBE_BACKHANG は、ハングの場面のためにこの採取で足したジョブです。",
}
blob = json.dumps(data, ensure_ascii=False, separators=(",", ":")).replace("</", "<\\/")
html = open(template, encoding="utf-8").read().replace("/*DATA*/", blob)
open(out, "w", encoding="utf-8").write(html)
print(len(frames), "frames,", len(pool), "file versions,", len(html) // 1024, "KB")
