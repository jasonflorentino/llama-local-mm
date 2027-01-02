#!/usr/bin/env bash
set -euo pipefail

readonly ENV_FILE=".env"
readonly BACKUP_FILE=".env.before-model-switch"

die() {
  echo "Error: $*" >&2
  exit 1
}

check_model_quant() {
  local repo="$1",
  local quant="$2"
  local files

  if ! files="$(curl --fail --silent --show-error --location \
    --connect-timeout 5 --max-time 30 \
    "https://huggingface.co/api/models/${repo}/tree/main?recursive=true&expand=false" 2>/dev/null)"; then
    echo "Warning: could not check Hugging Face for ${repo}; continuing without preflight."
    return 0
  fi

  if ! printf '%s' "$files" |
    jq -e --arg quant "$quant" \
      'any(.[]; (.path | ascii_downcase | endswith(($quant | ascii_downcase) + ".gguf")))' \
      >/dev/null; then
    die "No ${quant}.gguf file found in Hugging Face repo ${repo}; .env and the running model were not changed."
  fi
}

run_setup_with_progress() {
  local err_file="${HOME}/Library/Logs/home-llama/llama-server.err.log"
  local start_line=0
  local setup_pid
  local started="$SECONDS"
  local last_report=0
  local elapsed
  local new_errors

  if [[ -f "$err_file" ]]; then
    start_line="$(wc -l < "$err_file" | tr -d ' ')"
  fi

  ./setup.sh &
  setup_pid=$!

  while kill -0 "$setup_pid" 2>/dev/null; do
    if [[ -f "$err_file" ]]; then
      new_errors="$(tail -n +"$((start_line + 1))" "$err_file" |
        grep -E 'no GGUF files found|failed to load model|exiting due to model loading error' || true)"
      if [[ -n "$new_errors" ]]; then
        echo "Model load error detected; stopping setup so the previous configuration can be restored:" >&2
        printf '%s\n' "$new_errors" >&2
        kill "$setup_pid" 2>/dev/null || true
        wait "$setup_pid" 2>/dev/null || true
        return 1
      fi
    fi

    elapsed=$((SECONDS - started))
    if (( elapsed - last_report >= 30 )); then
      echo "Still waiting for setup/model health (${elapsed}s elapsed; timeout is ${LLAMA_STARTUP_TIMEOUT:-1800}s)..."
      last_report="$elapsed"
    fi
    sleep 5
  done

  wait "$setup_pid"
}

if [[ "$(id -u)" -eq 0 ]]; then
  die "Run this script as your normal user; setup.sh invokes sudo where needed."
fi

cd "$(dirname "$0")"
[[ -f "$ENV_FILE" ]] || die "Missing .env. Run: cp .env.example .env"

if [[ "${1:-}" == "--previous" ]]; then
  [[ $# -eq 1 ]] || die "Usage: $0 --previous"
  [[ -f "$BACKUP_FILE" ]] || die "No previous configuration is available"

  current_tmp="$(mktemp)"
  trap 'rm -f "$current_tmp"' EXIT
  cp "$ENV_FILE" "$current_tmp"
  cp "$BACKUP_FILE" "$ENV_FILE"
  cp "$current_tmp" "$BACKUP_FILE"
  rm -f "$current_tmp"
  trap - EXIT

  echo "Restoring the previous model configuration..."
  run_setup_with_progress
  exit 0
fi

[[ $# -eq 1 ]] || die "Usage: $0 OWNER/REPOSITORY:QUANTIZATION"
readonly NEW_MODEL="$1"

[[ "$NEW_MODEL" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+:[A-Za-z0-9._-]+$ ]] ||
  die "Model must use the Hugging Face form OWNER/REPOSITORY:QUANTIZATION"

set -a
# shellcheck disable=SC1091
source "$ENV_FILE"
set +a

if [[ "${LLAMA_MODEL:-}" == "$NEW_MODEL" ]]; then
  echo "Already configured for ${NEW_MODEL}"
  exec ./status.sh
fi

readonly NEW_REPO="${NEW_MODEL%%:*}"
readonly NEW_QUANT="${NEW_MODEL#*:}"
check_model_quant "$NEW_REPO" "$NEW_QUANT"

cp "$ENV_FILE" "$BACKUP_FILE"
sed -i '' "s|^LLAMA_MODEL=.*$|LLAMA_MODEL=${NEW_MODEL}|" "$ENV_FILE"

echo "Switching from ${LLAMA_MODEL:-unknown} to ${NEW_MODEL}..."
if ! run_setup_with_progress; then
  echo "The candidate did not become healthy; restoring the previous configuration..." >&2
  cp "$BACKUP_FILE" "$ENV_FILE"
  if run_setup_with_progress; then
    echo "Previous model restored." >&2
  else
    echo "Automatic restoration also failed. Inspect the logs and .env.before-model-switch." >&2
  fi
  exit 1
fi

echo
echo "Model switch complete. The client-facing alias remains ${LLAMA_MODEL_ALIAS:-home-llama}."
echo "To swap the current and previous configurations, run: ./switch-model.sh --previous"

