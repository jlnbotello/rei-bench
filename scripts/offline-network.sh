# Sourced by run-swe-bench.sh. Keeps the agent off the internet while it works on a task.
#
# Why: with open internet the agent can look the task up. On SWE-bench it searched for the
# upstream fix ("swe-bench django__django-11848 gold patch") and read the commit's diff from
# the GitHub API: the score then measures copying, not fixing. Every SWE-bench task is a public
# commit, so any agent with a shell (curl) can do it, not only one with a web-search tool.
#
# How: the task container joins an internal Docker network, which has no route out. One relay
# container sits on both that network and the default one and forwards only the ports of the
# local model servers to the Mac. The container's names for the Mac resolve to the relay, so the
# model server keeps working and nothing else is reachable.

OFFLINE_NETWORK="rei-bench-offline"
HOST_RELAY="rei-bench-host-relay"
# Splash/oMLX/vLLM (8000), LM Studio (1234), Ollama (11434). BENCH_HOST_PORTS replaces the list.
HOST_RELAY_PORTS="${BENCH_HOST_PORTS:-8000 1234 11434}"

start_offline_network() {
  docker network inspect "$OFFLINE_NETWORK" >/dev/null 2>&1 \
    || docker network create --internal "$OFFLINE_NETWORK" >/dev/null
  docker rm -f "$HOST_RELAY" >/dev/null 2>&1 || true
  local forwards=""
  for port in $HOST_RELAY_PORTS; do
    forwards="$forwards socat TCP-LISTEN:$port,fork,reuseaddr TCP:host.docker.internal:$port &"
  done
  docker run -d --name "$HOST_RELAY" --add-host=host.docker.internal:host-gateway \
    --entrypoint sh alpine/socat -c "$forwards wait" >/dev/null
  docker network connect "$OFFLINE_NETWORK" "$HOST_RELAY"
  HOST_RELAY_IP="$(docker inspect -f "{{(index .NetworkSettings.Networks \"$OFFLINE_NETWORK\").IPAddress}}" "$HOST_RELAY")"
  if [ -z "$HOST_RELAY_IP" ]; then
    echo "[ERROR] The host relay has no address on $OFFLINE_NETWORK."
    exit 1
  fi
}

stop_offline_network() {
  docker rm -f "$HOST_RELAY" >/dev/null 2>&1 || true
}

# Refuses to run tasks unless the internet is really unreachable from a task container: a run
# that silently had internet again would publish a contaminated score.
assert_offline() {
  local image="$1" network_args="$2"
  local reached
  reached="$(docker run --rm --platform linux/amd64 $network_args "$image" bash -c \
    'for url in https://api.github.com https://pypi.org https://www.google.com; do
       curl -s -m 8 -o /dev/null "$url" && echo "$url"
     done; true' 2>/dev/null)"
  if [ -n "$reached" ]; then
    echo "[ERROR] The task container can still reach the internet: $reached"
    exit 1
  fi
  echo "[INFO] Offline check passed: the agent can reach the model server only."
}
