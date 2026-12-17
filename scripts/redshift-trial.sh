#!/usr/bin/env bash
# Trials Qwen4-35B-A3B (vllm-redshift) in place of the production model, with
# rollback to the untouched production container.
#
# Usage: scripts/redshift-trial.sh <command>
#   prepare   pull the pinned image and download pinned weights (production
#             keeps serving)
#   start     stop production, start the trial on the same API port, check it;
#             rolls back by itself if the trial does not come up healthy
#   rollback  remove the trial and start production again
#   status    show both containers and the served model
#   logs      follow the trial's logs
#
# The production container is only ever stopped and started, never removed or
# recreated, and the recorded known-good profile is not changed.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

TRIAL_PROFILE="qwen4-35b-a3b-redshift"
TRIAL_CONTAINER="radiance-qwen4-trial"
TRIAL_ROOT="${TRIAL_ROOT:-/var/lib/radiance-vllm/qwen4-trial}"
HEALTH_TIMEOUT="${HEALTH_TIMEOUT:-1800}"
POLL_INTERVAL="${POLL_INTERVAL:-10}"
# VRAM the desktop/driver may still hold once production has stopped.
MAX_IDLE_VRAM_BYTES=$((2 * 1024 * 1024 * 1024))
MIN_FREE_DISK_KB=$((60 * 1024 * 1024))

require_env_file
load_env
PROD_CONTAINER="${CONTAINER_NAME:-radiance-vllm}"
set -a
# shellcheck source=/dev/null
source "${REPO_ROOT}/VERSIONS"
# shellcheck source=/dev/null
source "$(resolve_model_profile "$TRIAL_PROFILE")"
set +a
export TRIAL_ROOT
URL="$(api_base_url)"

trial_compose() {
  (cd "$REPO_ROOT" && $(compose_cmd) -f compose.redshift.yaml "$@")
}

container_state() {
  docker inspect -f '{{.State.Status}}' "$1" 2> /dev/null || echo missing
}

# Used VRAM of the largest GPU, read from amdgpu's sysfs. Empty if unavailable.
vram_used_bytes() {
  local d total best=0 used=""
  for d in /sys/class/drm/card*/device; do
    [[ -r "$d/mem_info_vram_total" ]] || continue
    total="$(< "$d/mem_info_vram_total")"
    if ((total > best)); then
      best="$total"
      used="$(< "$d/mem_info_vram_used")"
    fi
  done
  printf '%s' "$used"
}

wait_vram_free() {
  local used
  for _ in $(seq 1 30); do
    used="$(vram_used_bytes)"
    if [[ -z "$used" ]]; then
      log_warn "cannot read VRAM usage from sysfs -- continuing without that check"
      return 0
    fi
    ((used < MAX_IDLE_VRAM_BYTES)) && return 0
    sleep 2
  done
  log_fail "GPU still has $((used / 1024 / 1024)) MiB in use after stopping ${PROD_CONTAINER}; something else is on the card"
  return 1
}

# wait_healthy <container>
wait_healthy() {
  local container="$1" elapsed=0 state
  until curl -fsS --max-time 5 "${URL}/v1/models" > /dev/null 2>&1; do
    state="$(container_state "$container")"
    if [[ "$state" != "running" && "$state" != "created" ]]; then
      log_fail "${container} is '${state}' while waiting for the API"
      return 1
    fi
    if ((elapsed >= HEALTH_TIMEOUT)); then
      log_fail "${container} was not healthy within ${HEALTH_TIMEOUT}s"
      return 1
    fi
    sleep "$POLL_INTERVAL"
    elapsed=$((elapsed + POLL_INTERVAL))
  done
}

# One request with a fixed right answer: catches fluent-but-broken output.
check_known_answer() {
  local resp answer
  resp="$(curl -fsS --max-time 120 "${URL}/v1/chat/completions" \
    -H 'Content-Type: application/json' \
    -d "{\"model\":\"${SERVED_MODEL_NAME}\",\"temperature\":0,\"max_tokens\":32,\"chat_template_kwargs\":{\"enable_thinking\":false},\"messages\":[{\"role\":\"user\",\"content\":\"What is 17*23? Reply with only the number.\"}]}")" || return 1
  answer="$(python3 -c "import json,sys; print(json.load(sys.stdin)['choices'][0]['message']['content'] or '')" <<< "$resp")" || return 1
  if [[ "$answer" != *391* ]]; then
    log_fail "known-answer check: expected 391, got: ${answer:0:200}"
    return 1
  fi
  log_pass "known-answer check (17*23 = 391)"
}

save_trial_logs() {
  [[ "$(container_state "$TRIAL_CONTAINER")" == "missing" ]] && return 0
  local out
  out="${TRIAL_ROOT}/logs/trial-$(date -u +%Y%m%dT%H%M%SZ).log"
  if mkdir -p "${TRIAL_ROOT}/logs" && docker logs "$TRIAL_CONTAINER" > "$out" 2>&1; then
    log_info "trial logs saved to ${out}"
  else
    log_warn "could not save the trial logs"
  fi
}

cmd_prepare() {
  if ! mkdir -p "${TRIAL_ROOT}"/{model,draft,cache,logs}; then
    log_fail "cannot write ${TRIAL_ROOT}; create it with sudo and chown it to $(id -un)"
    return 1
  fi
  local free_kb
  free_kb="$(df -Pk "$TRIAL_ROOT" | awk 'NR==2 {print $4}')"
  if [[ ! -f "${TRIAL_ROOT}/.prepared" ]] && ((free_kb < MIN_FREE_DISK_KB)); then
    log_fail "need about 60 GiB free in ${TRIAL_ROOT} for the weights, have $((free_kb / 1024 / 1024)) GiB"
    return 1
  fi

  log_step "Pulling ${REDSHIFT_IMAGE_REF}"
  docker pull "$REDSHIFT_IMAGE_REF"

  # Download with the image's own hf CLI: nothing to install on the host. No
  # GPU devices are passed, so this cannot disturb production.
  download "$MODEL_ID" "$MODEL_REVISION" model
  download "$DRAFT_MODEL_ID" "$DRAFT_REVISION" draft
  printf '%s\n' "${MODEL_REVISION} ${DRAFT_REVISION}" > "${TRIAL_ROOT}/.prepared"
  log_pass "Prepared. Next: scripts/redshift-trial.sh start"
}

# download <repo> <revision> <subdir>
download() {
  log_step "Downloading $1 @ ${2:0:12}"
  docker run --rm --user "$(id -u):$(id -g)" -e HF_HOME=/dl/.hf \
    -v "${TRIAL_ROOT}/$3:/dl" "$REDSHIFT_IMAGE_REF" \
    hf download "$1" --revision "$2" --local-dir /dl
}

cmd_start() {
  if [[ "$(cat "${TRIAL_ROOT}/.prepared" 2> /dev/null || true)" != "${MODEL_REVISION} ${DRAFT_REVISION}" ]]; then
    log_fail "pinned weights are not downloaded. Run: scripts/redshift-trial.sh prepare"
    return 1
  fi
  if [[ "$(container_state "$PROD_CONTAINER")" == "missing" ]]; then
    log_fail "production container '${PROD_CONTAINER}' does not exist, so there would be nothing to roll back to"
    return 1
  fi
  if [[ "$(container_state "$TRIAL_CONTAINER")" == "running" ]]; then
    log_fail "the trial is already running"
    return 1
  fi
  resolve_gpu_gids

  # From here on, any failure or Ctrl-C puts production back.
  trap 'trap - EXIT INT TERM; log_fail "trial did not start -- rolling back"; cmd_rollback; exit 1' EXIT
  trap 'exit 130' INT TERM

  log_step "Stopping ${PROD_CONTAINER} (container kept)"
  docker stop -t 60 "$PROD_CONTAINER" > /dev/null
  wait_vram_free
  log_step "Starting the trial at ${URL} (the first start compiles kernels and is slow)"
  trial_compose up -d --force-recreate
  wait_healthy "$TRIAL_CONTAINER"
  log_pass "API healthy at ${URL}"
  check_known_answer

  trap - EXIT INT TERM
  log_step "Running the tool-calling matrix"
  if ! "${SCRIPT_DIR}/test-tool-calling.sh" "$TRIAL_PROFILE"; then
    log_warn "tool-calling scenarios failed; the trial is still running so you can look into it"
  fi
  log_pass "Trial is serving as '${SERVED_MODEL_NAME}' and '${SERVED_MODEL_ALIAS}'"
  log_info "Go back to production with: scripts/redshift-trial.sh rollback"
}

cmd_rollback() {
  save_trial_logs
  log_step "Removing the trial container"
  if ! trial_compose down; then
    log_warn "compose down failed; removing ${TRIAL_CONTAINER} directly"
    docker rm -f "$TRIAL_CONTAINER" > /dev/null 2>&1 || true
  fi
  wait_vram_free || log_warn "starting production anyway"

  if [[ "$(container_state "$PROD_CONTAINER")" == "missing" ]]; then
    local profile
    profile="$(load_current_profile)"
    profile="${profile:-${DEFAULT_MODEL_PROFILE:-$DEFAULT_MODEL_PROFILE_FALLBACK}}"
    log_warn "${PROD_CONTAINER} is gone; redeploying '${profile}'"
    DEPLOY_IS_RESTORE=1 "${SCRIPT_DIR}/deploy.sh" "$profile"
    return
  fi
  log_step "Starting ${PROD_CONTAINER}"
  docker start "$PROD_CONTAINER" > /dev/null
  wait_healthy "$PROD_CONTAINER"
  log_pass "Production is serving again at ${URL}"
}

cmd_status() {
  log_info "production (${PROD_CONTAINER}): $(container_state "$PROD_CONTAINER")"
  log_info "trial (${TRIAL_CONTAINER}): $(container_state "$TRIAL_CONTAINER")"
  curl -fsS --max-time 5 "${URL}/v1/models" || log_warn "no API at ${URL}"
  echo
}

case "${1:-}" in
  prepare) cmd_prepare ;;
  start) cmd_start ;;
  rollback) cmd_rollback ;;
  status) cmd_status ;;
  logs) docker logs -f --tail 200 "$TRIAL_CONTAINER" ;;
  *)
    log_info "Usage: $(basename "$0") prepare|start|rollback|status|logs"
    exit 2
    ;;
esac
