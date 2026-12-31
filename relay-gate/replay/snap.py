#!/usr/bin/env python3
# その時点の状況を JSON で出す: フラグ、動いている業務処理、実行ごとの記録、比較の状態、異常の一覧、新旧の出力ファイル
import json, os, re, subprocess, sys
work, date = sys.argv[1], sys.argv[2]
install = f"{work}/relay-gate"

def sh(cmd, timeout=10):
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return r.returncode, r.stdout, r.stderr
    except Exception as e:
        return 99, "", str(e)

def read(path):
    try:
        with open(path, "rb") as f:
            raw = f.read()
    except OSError:
        return None
    try:
        return raw.decode("utf-8")
    except UnicodeDecodeError:
        return raw.decode("cp932", "replace")

flags = {}
for line in (read(f"{work}/config/feature-flag.env") or "").splitlines():
    k, _, v = line.partition("=")
    if k in ("BLUE_MODE", "GREEN_MODE", "RAPID_CROSSCHECK_MODE"):
        flags[k] = v
back_version = os.readlink(f"{work}/impl/back").replace("back-", "")

def psql(sql):
    env = dict(os.environ, PGCONNECT_TIMEOUT="2")
    try:
        r = subprocess.run(["psql", "-XAt", "-F", "\t", "-c", sql, "service=admin"], capture_output=True, text=True, timeout=8, env=env)
    except Exception:
        return None
    if r.returncode != 0:
        return None
    return [l.split("\t") for l in r.stdout.splitlines() if l]

rapid_rows = psql("SELECT run_id, status, coalesce(exit_code::text,'') FROM rapid_crosscheck_requests")
db = "up" if rapid_rows is not None else "down"
rapid = {r[0]: r[1] for r in (rapid_rows or [])}
final_rows = psql("SELECT status, coalesce(exit_code::text,''), to_char(requested_at,'HH24:MI:SS') FROM final_crosscheck_requests ORDER BY requested_at DESC LIMIT 1") or []
final = {"status": final_rows[0][0], "exit": final_rows[0][1], "at": final_rows[0][2]} if final_rows else None

def slot(run, role):
    d = f"{work}/var/facade/{run}/{role}"
    if not os.path.exists(f"{d}/started-at.txt"):
        return None
    if os.path.exists(f"{d}/aborted.txt"):
        return "aborted"
    code = read(f"{d}/exitcode.txt")
    if code is not None:
        return "exit " + code.strip()
    return "running"

def modes(run):
    try:
        spec = json.loads(read(f"{work}/var/facade/{run}/execution-spec.json"))
        return {k: v.get("mode") for k, v in spec.get("slots", {}).items()}
    except Exception:
        return {}

runs = []
facade = f"{work}/var/facade"
for run in sorted(os.listdir(facade)) if os.path.isdir(facade) else []:
    runs.append({"id": run, "blue": slot(run, "blue"), "green": slot(run, "green"), "rapid": rapid.get(run), "modes": modes(run)})

procs = []
_, out, _ = sh(["pgrep", "-fa", f"{work}/impl/"])
for line in out.splitlines():
    m = re.match(r"\d+ (?:bash|python3?|/\S*python\S*) (?:-\S+ )*" + re.escape(work) + r"/impl/(fore|back)[^/]*/bin/(.*)$", line)
    if m:
        procs.append(f"{m.group(1)}: {m.group(2)}")

_, anomalies, _ = sh([f"{install}/ops/bin/list-anomalies.sh"])

files = {}
for side in ("fore", "back"):
    base = f"{work}/data/{side}"
    for root, _, names in os.walk(base):
        for n in sorted(names):
            p = os.path.join(root, n)
            files[os.path.relpath(p, f"{work}/data")] = read(p)

json.dump({"flags": flags, "back_version": back_version, "db": db, "procs": sorted(procs), "runs": runs,
           "final": final, "anomalies": anomalies, "files": files}, sys.stdout, ensure_ascii=False)
