import sys

from . import daily_sales, import_orders, store_report
from .common import run

JOBS = {"SALES010": import_orders, "SALES020": daily_sales, "SALES030": store_report}

if len(sys.argv) < 2 or sys.argv[1] not in JOBS:
    sys.exit(f"usage: sample_batch {{{'|'.join(JOBS)}}} --in DIR --out DIR [--import-dir DIR] [--wait SEC] YYYYMMDD")
sys.stdout.reconfigure(encoding="utf-8")
run(sys.argv[1], JOBS[sys.argv[1]].main)
