#!/usr/bin/env bash
# Score a finished attempt the way SWE-bench does, and write the verdict into its results file.
#
#   scripts/swe-eval.sh <task.json> <results-….json>
#
# The agent's container tested the patch itself, by running the FAIL_TO_PASS node ids alone and
# reading the exit code. That made four Verified Mini tasks unwinnable even with the upstream fix
# (see scripts/swe_eval.py). This runs the patch in a FRESH container of the task's image, runs the
# test files, and decides from every FAIL_TO_PASS and PASS_TO_PASS status.
#
# The fresh container is online by default: the agent has finished, so nothing looked up now can
# change what it wrote, and some tests need the network (linkcheck). BENCH_EVAL_NETWORK=none keeps
# it offline.
#
# The container's own verdict stays in the file as legacyResolved, so a run can be compared with
# the ones scored before.
set -euo pipefail

task_file="$1"
results_file="$2"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
registry="${REGISTRY:-ghcr.io/epoch-research/swe-bench.eval.x86_64}"

task_id="$(python3 -c "import json,sys;print(json.load(open(sys.argv[1]))['id'])" "$task_file")"
work="$(mktemp -d /tmp/rei-bench-eval.XXXXXX)"
trap 'rm -rf "$work"' EXIT

cp "$task_file" "$work/task.json"
cp "$here/swe_eval.py" "$work/swe_eval.py"
python3 -c "import json,sys;print(json.load(open(sys.argv[1])).get('diff') or '',end='')" "$results_file" > "$work/patch.diff"

network_args=()
[ -n "${BENCH_EVAL_NETWORK:-}" ] && network_args=(--network "$BENCH_EVAL_NETWORK")

echo "[INFO] Scoring $task_id in a fresh container (each FAIL_TO_PASS/PASS_TO_PASS test)..."
docker run --rm --platform linux/amd64 ${network_args[@]+"${network_args[@]}"} -v "$work:/o" "$registry.${task_id}:latest" \
  bash -c 'cd /testbed && /opt/miniconda3/envs/testbed/bin/python /o/swe_eval.py /o/task.json /o/patch.diff /o/eval.json' \
  | tail -1

if [ ! -f "$work/eval.json" ]; then
  echo "[WARN] The evaluation produced no verdict; the attempt keeps its own." >&2
  exit 0
fi

python3 - "$results_file" "$work/eval.json" <<'PY'
import json, sys
results_path, eval_path = sys.argv[1], sys.argv[2]
r = json.load(open(results_path))
e = json.load(open(eval_path))
r.setdefault("legacyResolved", r.get("resolved"))
r.setdefault("legacyTestExitCode", r.get("testExitCode"))
r["resolved"] = bool(e["resolved"])
r["judgeScore"] = 1 if e["resolved"] else 0
r["testExitCode"] = 0 if e["resolved"] else 1
r["judgeRationale"] = "Scored by scripts/swe_eval.py: every FAIL_TO_PASS and PASS_TO_PASS test, in a fresh container"
r["swebenchEval"] = {k: v for k, v in e.items() if k != "logTail"}
r["testOutput"] = e.get("logTail", r.get("testOutput", ""))
json.dump(r, open(results_path, "w"), indent=2)
PY
