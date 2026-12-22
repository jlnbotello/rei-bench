#!/bin/bash
set -e

# Run rei-bench tasks inside official SWE-bench evaluation containers.
# Each task runs in its own container with the correct Python version and dependencies.
#
# Usage:
#   ./run-swe-bench.sh tasks/verified-mini/ --provider openrouter --judge-provider openrouter --judge-model google/gemini-3.1-pro-preview --platform strix-halo
#   ./run-swe-bench.sh tasks/verified-mini/django__django-12209.json --provider openrouter --model deepseek/deepseek-v4-flash
#   ./run-swe-bench.sh tasks/verified-mini/ --provider openrouter --pass 2   # retry failed tasks (pass@2)
#
# The script:
#   1. Iterates over task files in the given directory (or runs a single task file)
#   2. For each task, launches the corresponding SWE-bench container
#   3. Installs bun + rei-bench deps inside the container (cached via Docker volume)
#   4. Runs the benchmark: agent works in /testbed, then FAIL_TO_PASS tests are executed
#   5. Results are written back to the host via the bind-mounted rei-bench directory

TARGET="${1:?Usage: ./run-swe-bench.sh <task-file-or-dir> [extra-args...]}"
shift

PASS_COUNT=1
EXTRA_ARGS=""
while [[ $# -gt 0 ]]; do
  case $1 in
    --pass)
      PASS_COUNT="$2"
      shift 2
      ;;
    *)
      EXTRA_ARGS="$EXTRA_ARGS $1"
      shift
      ;;
  esac
done
# These containers are published for linux/amd64 only (no arm64 manifest exists), so
# --platform is passed explicitly below. On x86_64 hosts it's a no-op; on Apple Silicon
# (or arm64 Linux) Docker runs them emulated (QEMU, or Rosetta if enabled in Docker
# Desktop's settings for much better performance) instead of erroring on a platform
# mismatch.
REGISTRY="ghcr.io/epoch-research/swe-bench.eval.x86_64"
REI_BENCH_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Containers run as root; results written through the bind mount must be handed
# back to the invoking user so host-side post-processing can write to them.
HOST_UID="$(id -u)"
HOST_GID="$(id -g)"

# rei-bench deep-imports the rei agent from ../rei/dist (+ rei's node_modules).
# That sibling repo lives outside /rei-bench, so it must be bind-mounted into the
# container at /rei for `../../rei/...` (resolved from /rei-bench/src) to exist.
# Override REI_DIR to point elsewhere if rei is not a sibling of rei-bench.
REI_DIR="${REI_DIR:-$(cd "$REI_BENCH_DIR/../rei" 2>/dev/null && pwd)}"
if [ -z "$REI_DIR" ] || [ ! -d "$REI_DIR" ]; then
  echo "[ERROR] rei repo not found. Expected $REI_BENCH_DIR/../rei,"
  echo "        or set REI_DIR to the rei repo path."
  exit 1
fi

# Always rebuild rei so the bench tests the CURRENT source, not a stale dist/
# (rei-bench deep-imports rei/dist). Skip with REI_SKIP_BUILD=1 for fast iteration.
if [ "${REI_SKIP_BUILD:-0}" != "1" ]; then
  echo "[INFO] Building rei ($REI_DIR) so the bench tests current code..."
  ( cd "$REI_DIR" && npm run build ) || { echo "[ERROR] rei build failed."; exit 1; }
fi

if [ ! -f "$REI_DIR/dist/core/agent.js" ]; then
  echo "[ERROR] rei build not found at $REI_DIR/dist (build may have failed)."
  exit 1
fi

# Create persistent bun cache volume (shared across all container runs)
docker volume create rei-bench-bun-cache 2>/dev/null || true

# rei/node_modules is bind-mounted from the host (see REI_DIR above), but its native
# addons (e.g. sharp, pulled in by @xenova/transformers for rei's RAG embedder) are
# platform-specific binaries resolved at install time. If `rei` was built on a Mac host,
# those binaries are for Darwin — and CANNOT load inside this Linux container, crashing
# the harness on startup with e.g. "Cannot find module '../build/Release/sharp-linux-x64.node'"
# (confirmed by reproducing it locally). Rather than mutating the host's node_modules — which
# would break `rei`'s non-Docker local runs right back — a named volume is mounted OVER
# /rei/node_modules, shadowing it inside the container only; the underlying host directory
# under $REI_DIR is never touched. It's populated with a real linux-x64 `bun install` on
# first use and cached thereafter, exactly like the existing bun-cache volume above.
docker volume create rei-node-modules-linux 2>/dev/null || true

# -t needs a terminal: a run launched from a script or in the background has none, and docker
# refuses to start ("the input device is not a TTY").
TTY_ARGS="-i"
[ -t 0 ] && [ -t 1 ] && TTY_ARGS="-it"

# Node for the harness and REI inside the container (see the setup step below).
NODE_VERSION="${NODE_VERSION:-v24.15.0}"

# Collect env file args
ENV_ARGS=""
if [ -f "$REI_DIR/.env" ]; then
  ENV_ARGS="--env-file $REI_DIR/.env"
fi
if [ -f "$REI_BENCH_DIR/.env" ]; then
  ENV_ARGS="$ENV_ARGS --env-file $REI_BENCH_DIR/.env"
fi
# Skip RAG embedding indexing for faster SWE-bench runs.
# REI still generates the flat repo map (file list + function signatures)
# in the system prompt — only the vector store chunking/embedding is skipped.
ENV_ARGS="$ENV_ARGS -e REI_SKIP_RAG=true"

# --network host (Linux) puts the container directly on the host's network namespace, so
# 127.0.0.1-bound local model servers (LM Studio, Ollama both default to loopback-only —
# verified against real servers: `ss -tln` showed 127.0.0.1:1234 / 127.0.0.1:11434, not
# 0.0.0.0) are reachable as-is, with zero config. It's Linux-only (unsupported/beta on
# Docker Desktop for Mac), so macOS instead uses --add-host=host.docker.internal:host-gateway.
# Unlike Linux's host-gateway (a real route to the bridge IP, which can't reach
# loopback-only ports), Docker Desktop proxies host.docker.internal through to the Mac's
# own 127.0.0.1, so loopback-bound local servers stay reachable there without
# reconfiguring them either. Only macOS needs the base URL pointed at that hostname —
# and only when the user hasn't already set a custom value, so an explicit remote
# endpoint is never clobbered.
DOCKER_NETWORK_ARGS="--network host"
LOCAL_PROVIDER_ENV_ARGS=""
if [ "$(uname -s)" = "Darwin" ]; then
  DOCKER_NETWORK_ARGS="--add-host=host.docker.internal:host-gateway"
  # Splash serves only the names it was started with, and its app always passes the Mac's own
  # mDNS name (--allowed-host=<name>.local), never host.docker.internal: it answers 403 to that.
  # Mapping the Mac's name to the host lets the container call Splash by a name it accepts.
  MAC_HOST="$(scutil --get LocalHostName 2>/dev/null | tr 'A-Z' 'a-z').local"
  [ "$MAC_HOST" != ".local" ] && DOCKER_NETWORK_ARGS="$DOCKER_NETWORK_ARGS --add-host=${MAC_HOST}:host-gateway"
  # Without internet by default (see scripts/offline-network.sh); BENCH_ALLOW_INTERNET=1 opts out.
  [ "${BENCH_ALLOW_INTERNET:-0}" != "1" ] && OFFLINE=1
  default_local_provider_env() {
    local var="$1" default="$2"
    if [ -n "${!var:-}" ]; then return; fi
    if [ -f "$REI_BENCH_DIR/.env" ] && grep -qE "^${var}=.+" "$REI_BENCH_DIR/.env"; then return; fi
    echo "-e ${var}=${default}"
  }
  LOCAL_PROVIDER_ENV_ARGS="$(default_local_provider_env LLM_STUDIO_BASE_URL 'http://host.docker.internal:1234/v1') $(default_local_provider_env OLLAMA_BASE_URL 'http://host.docker.internal:11434')"

  # Laminar (telemetry) runs on the Mac host, but LMNR_BASE_URL is typically set to
  # localhost/127.0.0.1 — which inside the container resolves to the container itself,
  # so rei's canConnect() check fails and it silently disables tracing. Unlike the
  # local providers above (where a user-set value is left untouched), a loopback LMNR
  # host is *always* wrong in the container, so rewrite it to host.docker.internal.
  # A genuinely remote endpoint (non-loopback) is left as-is.
  lmnr_host_override() {
    local url=""
    [ -n "${LMNR_BASE_URL:-}" ] && url="$LMNR_BASE_URL"
    # env-file order is rei then rei-bench, so rei-bench wins (checked last).
    for f in "$REI_DIR/.env" "$REI_BENCH_DIR/.env"; do
      if [ -z "${LMNR_BASE_URL:-}" ] && [ -f "$f" ] && grep -qE '^LMNR_BASE_URL=.+' "$f"; then
        url="$(grep -E '^LMNR_BASE_URL=' "$f" | tail -1 | cut -d= -f2-)"
      fi
    done
    case "$url" in
      *localhost*|*127.0.0.1*) echo "-e LMNR_BASE_URL=http://host.docker.internal" ;;
    esac
  }
  LOCAL_PROVIDER_ENV_ARGS="$LOCAL_PROVIDER_ENV_ARGS $(lmnr_host_override)"
fi

# Collect task files
TASK_FILES=()
if [ -d "$TARGET" ]; then
  for f in "$TARGET"/*.json; do
    [ -f "$f" ] && TASK_FILES+=("$f")
  done
else
  TASK_FILES+=("$TARGET")
fi

if [ ${#TASK_FILES[@]} -eq 0 ]; then
  echo "[ERROR] No task JSON files found in $TARGET"
  exit 1
fi

TOTAL=${#TASK_FILES[@]}
COUNT=0
PASSED=0
FAILED=0

VOLUME_ARGS="-v $REI_BENCH_DIR:/rei-bench:z -v $REI_DIR:/rei:z \
  -v rei-node-modules-linux:/rei/node_modules -v rei-bench-bun-cache:/root/.bun"

# Installs what the harness needs into the cached volumes. Only the first run downloads anything;
# later runs find it all cached and need no network, which is what lets the tasks run offline.
SETUP_SCRIPT="
  set -e

  # Install bun (cached after first run via volume). Its installer is the only step that needs
  # unzip, so unzip is installed here and not on every run: apt-get would fail offline.
  if [ ! -f /root/.bun/bin/bun ]; then
    echo '[SETUP] Installing bun...'
    apt-get update -qq && apt-get install -y -qq unzip >/dev/null 2>&1
    curl -fsSL https://bun.sh/install | bash >/dev/null 2>&1
    echo '[SETUP] bun installed.'
  fi
  export PATH=/root/.bun/bin:\$PATH

  # REI is a Node program. Run under Bun, a pipeline stage it had finished was never reaped
  # (find left <defunct>), REI's command timeout never fired, and a task hung for 20 minutes;
  # the model also found no real \`node\` to verify with. Node is cached in the bun volume.
  NODE_DIR=/root/.bun/node-$NODE_VERSION
  if [ ! -x \$NODE_DIR/bin/node ]; then
    echo '[SETUP] Installing Node $NODE_VERSION...'
    mkdir -p \$NODE_DIR
    curl -fsSL https://nodejs.org/dist/$NODE_VERSION/node-$NODE_VERSION-linux-x64.tar.gz | tar -xz -C \$NODE_DIR --strip-components=1
  fi
  export PATH=\$NODE_DIR/bin:\$PATH

  # Install rei-bench dependencies (fast if node_modules exists from bind mount)
  cd /rei-bench && bun install --frozen-lockfile 2>/dev/null || bun install 2>/dev/null

  # rei/node_modules is shadowed by the rei-node-modules-linux volume (see the volume note
  # above) — install into it directly so native addons (sharp, etc.) are real linux-x64
  # binaries, not whatever the host built. Fast no-op after the first run since the volume
  # persists. The rei repo is bind-mounted and uses npm, so a bun.lock written here lands in it
  # as a stray file; bun writes one even with --no-save, so it is removed unless it was already
  # there. Subshell so the cwd stays /rei-bench for the harness below.
  (cd /rei && if [ -f bun.lock ]; then bun install 2>&1 | tail -5; \
    else bun install 2>&1 | tail -5; rm -f bun.lock; fi)
"

if [ "${OFFLINE:-0}" = "1" ]; then
  source "$REI_BENCH_DIR/scripts/offline-network.sh"
  FIRST_ID=$(python3 -c "import json; print(json.load(open('${TASK_FILES[0]}'))['id'])")
  FIRST_IMAGE="${REGISTRY}.${FIRST_ID}:latest"
  echo "[INFO] Preparing the cache with internet, once, before the offline tasks..."
  docker run --init --rm --platform linux/amd64 $VOLUME_ARGS "$FIRST_IMAGE" bash -c "$SETUP_SCRIPT" \
    || { echo "[ERROR] Setup failed."; exit 1; }
  start_offline_network
  trap stop_offline_network EXIT
  DOCKER_NETWORK_ARGS="--network $OFFLINE_NETWORK --add-host=host.docker.internal:$HOST_RELAY_IP"
  [ "$MAC_HOST" != ".local" ] && DOCKER_NETWORK_ARGS="$DOCKER_NETWORK_ARGS --add-host=${MAC_HOST}:$HOST_RELAY_IP"
  assert_offline "$FIRST_IMAGE" "$DOCKER_NETWORK_ARGS"
fi

# Determine results directory on the host to check for cached results.
# --print-output-dir emits the path last, but banners (e.g. the telemetry notice)
# may precede it on stdout, so keep only the final line.
RESULTS_DIR=$(node src/index.ts --print-output-dir "$TARGET" $EXTRA_ARGS 2>/dev/null | tail -1 | tr -d '\r' || true)

echo "========================================================"
echo "[INFO] SWE-bench Runner — $TOTAL tasks queued"
if [ -n "$RESULTS_DIR" ]; then
  echo "[INFO] Results directory: $RESULTS_DIR"
fi
echo "========================================================"

for task_file in "${TASK_FILES[@]}"; do
  COUNT=$((COUNT + 1))
  TASK_ID=$(python3 -c "import json; print(json.load(open('$task_file'))['id'])")

  # Skip if result already exists (check on host to avoid docker startup overhead)
  if [ -n "$RESULTS_DIR" ] && [ -f "$RESULTS_DIR/results-${TASK_ID}.json" ]; then
    echo ""
    echo "========================================================"
    echo "[$COUNT/$TOTAL] Task: $TASK_ID"
    echo "[INFO] Skipping $TASK_ID, result already exists."
    echo "========================================================"
    PASSED=$((PASSED + 1))
    continue
  fi

  IMAGE="${REGISTRY}.${TASK_ID}:latest"

  echo ""
  echo "========================================================"
  echo "[$COUNT/$TOTAL] Task: $TASK_ID"
  echo "         Image: $IMAGE"
  echo "========================================================"

  REL_TASK_FILE=$(python3 -c "import os; print(os.path.relpath('$(realpath "$task_file")', '$(realpath "$REI_BENCH_DIR")'))")

  for ATTEMPT in $(seq 1 $PASS_COUNT); do
    if [ $PASS_COUNT -gt 1 ]; then
      echo "[INFO] Starting attempt $ATTEMPT of $PASS_COUNT for $TASK_ID"
    fi

    # Run container and tee output to a temp file so we can extract the results dir
    LOGFILE=$(mktemp /tmp/rei-bench-log.XXXXXX)
    docker run --init $TTY_ARGS --rm --platform linux/amd64 $DOCKER_NETWORK_ARGS \
      $ENV_ARGS $LOCAL_PROVIDER_ENV_ARGS \
      $VOLUME_ARGS \
      "$IMAGE" \
      bash -c "
        $SETUP_SCRIPT

        # Activate the SWE-bench testbed conda environment so 'python' resolves
        # to the correct version (e.g. Python 3.6 for Django, 3.8+ for Sphinx)
        source /opt/miniconda3/etc/profile.d/conda.sh
        conda activate testbed

        # The image's clone holds the upstream fix in newer commits (see the script).
        bash /rei-bench/scripts/strip-future-history.sh /testbed || exit 1

        # Run the benchmark
        RC=0
        node src/index.ts $REL_TASK_FILE $EXTRA_ARGS || RC=\$?

        # The container runs as root, so everything it writes into the bind-mounted
        # results dir lands root-owned and the host-side steps below (attempt renames,
        # combine, aggregate summary) cannot touch it. Hand ownership back.
        if [ -n '$RESULTS_DIR' ] && [ -d '/rei-bench/$RESULTS_DIR' ]; then
          chown -R $HOST_UID:$HOST_GID '/rei-bench/$RESULTS_DIR' 2>/dev/null || true
        fi

        exit \$RC
      " 2>&1 | tee "$LOGFILE"

    EXIT_CODE=${PIPESTATUS[0]}

    # Capture the results directory from container output (first occurrence only)
    if [ -z "$RESULTS_DIR" ]; then
      RESULTS_DIR=$(grep -m1 'Saving results to directory:' "$LOGFILE" | sed 's/.*Saving results to directory: //' | tr -d '\r' || true)
    fi
    rm -f "$LOGFILE"

    if [ $EXIT_CODE -eq 2 ]; then
      echo "[FATAL] Inference backend is unreachable or crashed. Aborting entire benchmark run."
      exit 2
    fi

    # Rename the outputs for this attempt
    if [ -n "$RESULTS_DIR" ]; then
      mv "$RESULTS_DIR/results-${TASK_ID}.json" "$RESULTS_DIR/results-${TASK_ID}-attempt${ATTEMPT}.json" 2>/dev/null || true
      mv "$RESULTS_DIR/transcript-${TASK_ID}.json" "$RESULTS_DIR/transcript-${TASK_ID}-attempt${ATTEMPT}.json" 2>/dev/null || true

      # Score the attempt as SWE-bench does, in a fresh container (see scripts/swe-eval.sh).
      if [ -f "$RESULTS_DIR/results-${TASK_ID}-attempt${ATTEMPT}.json" ]; then
        bash "$REI_BENCH_DIR/scripts/swe-eval.sh" "$task_file" "$RESULTS_DIR/results-${TASK_ID}-attempt${ATTEMPT}.json" || true
      fi

      # Check if this attempt succeeded
      JUDGE_SCORE=$(python3 -c "import json, sys; r=json.load(open(sys.argv[1], 'r')); print(r.get('judgeScore', 0))" "$RESULTS_DIR/results-${TASK_ID}-attempt${ATTEMPT}.json" 2>/dev/null || echo "0")
      if [ "$JUDGE_SCORE" = "1" ]; then
        break
      fi
    fi
  done

  # Combine attempts and determine pass/fail
  python3 -c "
import json, sys, os, shutil
results_dir = sys.argv[1]
task_id = sys.argv[2]
pass_count = int(sys.argv[3])

attempts = []
best_attempt = None
succeeded_at = None

for a in range(1, pass_count + 1):
    res_path = os.path.join(results_dir, f'results-{task_id}-attempt{a}.json')
    if os.path.exists(res_path):
        with open(res_path, 'r') as f:
            data = json.load(f)
            attempts.append(data)
            best_attempt = a
            if data.get('judgeScore') == 1:
                succeeded_at = a
                break

if attempts:
    final_data = attempts[-1].copy() # use the last run as base
    final_data['attempts'] = attempts
    final_data['succeededAtAttempt'] = succeeded_at

    with open(os.path.join(results_dir, f'results-{task_id}.json'), 'w') as f:
        json.dump(final_data, f, indent=2)

    # Copy the best transcript to standard name for legacy support
    best_trans = os.path.join(results_dir, f'transcript-{task_id}-attempt{best_attempt}.json')
    final_trans = os.path.join(results_dir, f'transcript-{task_id}.json')
    if os.path.exists(best_trans):
        shutil.copy2(best_trans, final_trans)
" "$RESULTS_DIR" "$TASK_ID" "$PASS_COUNT"

  # Count passes/fails based on the final combined file. Exit code 0 only means the
  # harness completed, not that the judge scored it a pass, so if the results file
  # can't be read (e.g. the results dir could not be determined), fail closed rather
  # than trusting the exit code.
  if [ -n "$RESULTS_DIR" ] && [ -f "$RESULTS_DIR/results-${TASK_ID}.json" ]; then
    FINAL_SCORE=$(python3 -c "import json, sys; r=json.load(open(sys.argv[1], 'r')); print(r.get('judgeScore', 0))" "$RESULTS_DIR/results-${TASK_ID}.json" 2>/dev/null || echo "0")
  else
    echo "[WARN] No results file for $TASK_ID under '${RESULTS_DIR:-<unknown>}'; counting as failed."
    FINAL_SCORE=0
  fi

  if [ "$FINAL_SCORE" = "1" ]; then
    PASSED=$((PASSED + 1))
  else
    FAILED=$((FAILED + 1))
    echo "[WARN] Task $TASK_ID failed after $ATTEMPT attempts"
  fi
done

echo ""
echo "========================================================"
echo "[INFO] SWE-bench Runner Complete!"
echo "[INFO] Tasks: $TOTAL | Succeeded: $PASSED | Failed: $FAILED"
echo "========================================================"

# Generate aggregate summary.json from all individual result files.
# Each container writes its own summary.json with only 1 task, overwriting the previous.
# This step reads all results-*.json and builds the real aggregate.
if [ -n "$RESULTS_DIR" ] && [ -d "$RESULTS_DIR" ]; then
  echo "[INFO] Generating aggregate summary from $RESULTS_DIR ..."
  python3 -c "
import json, glob, os, sys

results_dir = sys.argv[1]
# Per-attempt files (results-<task>-attemptN.json) are folded into the canonical
# results-<task>.json by the combine step, so exclude them from the aggregate.
result_files = sorted(
    f for f in glob.glob(os.path.join(results_dir, 'results-*.json'))
    if '-attempt' not in os.path.basename(f)
)

if not result_files:
    print('[WARN] No result files found, skipping summary generation.')
    sys.exit(0)

results = []
passed = 0
total_duration = 0

for f in result_files:
    with open(f) as fh:
        r = json.load(fh)
        results.append(r)
        if r.get('judgeScore') == 1:
            passed += 1
        total_duration += r.get('durationMs', 0)

summary = {
    'totalTasks': len(results),
    'passedTasks': passed,
    'passRate': passed / len(results) if results else 0,
    'totalDurationMs': total_duration,
    'averageDurationMs': total_duration / len(results) if results else 0,
    'results': results
}

summary_path = os.path.join(results_dir, 'summary.json')
try:
    with open(summary_path, 'w') as fh:
        json.dump(summary, fh, indent=2)
except OSError as e:
    print(f'[WARN] Could not write {summary_path}: {e}')
    sys.exit(0)

print(f'[INFO] Aggregate summary: {passed}/{len(results)} passed ({summary[\"passRate\"]*100:.1f}%)')
print(f'[INFO] Summary saved to {summary_path}')
" "$RESULTS_DIR" || echo "[WARN] Aggregate summary generation failed; individual results are unaffected."
else
  echo "[WARN] Could not determine results directory for aggregate summary."
fi
