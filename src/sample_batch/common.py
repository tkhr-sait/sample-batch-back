"""全ジョブ共通の引数の読み取りと、出力ファイルの確定"""
import argparse
import csv
import re
import shutil
import sys
import time
from pathlib import Path


class InputError(Exception):
    """入力データの不備(終了コード 1)"""


def business_date(value):
    if not re.fullmatch(r"[0-9]{8}", value):
        raise argparse.ArgumentTypeError("business date (YYYYMMDD) required")
    return value


class Job:
    def __init__(self, job_id, argv):
        parser = argparse.ArgumentParser(prog=job_id)
        parser.add_argument("--in", dest="in_dir", type=Path, required=True)
        parser.add_argument("--out", dest="out_dir", type=Path, required=True)
        parser.add_argument("--import-dir", type=Path, help="取込結果の場所(既定は --out)")
        parser.add_argument("--wait", type=int, default=0)
        parser.add_argument("date", type=business_date)
        self.args = parser.parse_args(argv)
        self.date = self.args.date
        self.in_dir = self.args.in_dir
        self.result_dir = self.args.out_dir / self.date
        self.import_dir = (self.args.import_dir or self.args.out_dir) / self.date
        self.output = self.result_dir / job_id
        self.work = self.result_dir / f"{job_id}.tmp"

    def begin(self):
        """確定(commit)までは .tmp に書き、途中の結果を後続に見せない"""
        shutil.rmtree(self.work, ignore_errors=True)
        self.work.mkdir(parents=True)
        time.sleep(self.args.wait)

    def commit(self):
        shutil.rmtree(self.output, ignore_errors=True)
        self.work.rename(self.output)

    def write_csv(self, name, rows):
        with open(self.work / name, "w", encoding="utf-8", newline="") as f:
            csv.writer(f, lineterminator="\n").writerows(rows)


def read_csv(path, header=True):
    try:
        with open(path, encoding="utf-8", newline="") as f:
            rows = list(csv.reader(f))
    except FileNotFoundError:
        raise InputError(f"input file not found: {path}") from None
    return rows[1:] if header else rows


def run(job_id, main):
    try:
        main(Job(job_id, sys.argv[2:]))
    except InputError as e:
        print(f"ERROR {e}", file=sys.stderr)
        sys.exit(1)
