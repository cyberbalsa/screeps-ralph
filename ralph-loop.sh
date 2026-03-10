#!/bin/bash
set -euo pipefail

WORKSPACE="/workspace"
BOT_DIR="$WORKSPACE/bot"
ITERATION_FILE="$WORKSPACE/.iteration"
NO_CHANGE_COUNT_FILE="$WORKSPACE/.no_change_count"
BOT_DEPS_HASH_FILE="$WORKSPACE/.bot_deps_hash"
BENCHMARK_SUMMARY_FILE="$WORKSPACE/simdata/latest-summary.txt"
DEPLOY_STATUS_FILE="$WORKSPACE/.deploy_status"
HOOK_SOURCE="$WORKSPACE/post-commit"
HOOK_TARGET="$WORKSPACE/.git/hooks/post-commit"
COMPACTION_PROMPT_TEMPLATE="$WORKSPACE/prompts/context-compaction.md"
COMPACTION_FILES=("AGENTS.md" "PROGRESS.md" "memory.md")
COMPACTION_TOKEN_LIMIT=4000
APPROX_CHARS_PER_TOKEN=4
COMPACTION_BYTE_LIMIT=$((COMPACTION_TOKEN_LIMIT * APPROX_CHARS_PER_TOKEN))

cd "$WORKSPACE"

# Fix ownership on mounted volume so the container user can write everywhere.
# The host UID may differ from the container UID; sudo chown aligns them.
echo ">>> Fixing workspace permissions..."
sudo chown -R "$(id -u):$(id -g)" "$WORKSPACE" 2>/dev/null || true

# Export workspace secrets for opencode, deploy.js, and status.js.
if [ -f "$WORKSPACE/.env" ]; then
  set -a
  . "$WORKSPACE/.env"
  set +a
fi

MODEL_NAME="$(jq -r '.model // empty' "$WORKSPACE/opencode.json" 2>/dev/null || true)"
MODEL_NAME="${MODEL_NAME:-unknown}"

# Fix git ownership for mounted volumes
git config --global --add safe.directory /workspace

# Initialize git repo if not exists
if [ ! -d ".git" ]; then
  git init
  git config user.email "ai@screeps-bot.local"
  git config user.name "Screeps AI"
  git add -A
  git commit -m "initial: seed workspace with docs, mission, and config" || true
else
  git config user.email "ai@screeps-bot.local"
  git config user.name "Screeps AI"
fi

# Initialize counters
if [ ! -f "$ITERATION_FILE" ]; then
  echo "0" > "$ITERATION_FILE"
fi
if [ ! -f "$NO_CHANGE_COUNT_FILE" ]; then
  echo "0" > "$NO_CHANGE_COUNT_FILE"
fi

# Squash git history to save disk space (every 100 commits)
cleanup_git() {
  COMMIT_COUNT=$(git rev-list --count HEAD 2>/dev/null || echo "0")
  if [ "$COMMIT_COUNT" -ge 100 ]; then
    echo ">>> Git cleanup: $COMMIT_COUNT commits, squashing to 1..."
    git checkout --orphan _cleanup
    git add -A
    git commit -m "squash: compacted history at iteration $ITERATION ($COMMIT_COUNT commits)"
    git branch -D main 2>/dev/null || git branch -D master 2>/dev/null || true
    CURRENT_BRANCH=$(git rev-parse --abbrev-ref HEAD)
    git branch -m "$CURRENT_BRANCH" main
    git gc --aggressive --prune=now
    echo ">>> Git cleanup complete. Was $COMMIT_COUNT commits, now 1."
  fi
}

compute_bot_deps_hash() {
  (
    if [ -f "$BOT_DIR/package.json" ]; then
      sha256sum "$BOT_DIR/package.json"
    fi
    if [ -f "$BOT_DIR/package-lock.json" ]; then
      sha256sum "$BOT_DIR/package-lock.json"
    fi
  ) | sha256sum | awk '{print $1}'
}

get_file_bytes() {
  local file_path="$1"

  if [ ! -f "$file_path" ]; then
    echo "0"
    return
  fi

  wc -c < "$file_path" | tr -d ' '
}

estimate_tokens_from_bytes() {
  local byte_count="$1"

  if ! [[ "$byte_count" =~ ^[0-9]+$ ]] || [ "$byte_count" -le 0 ]; then
    echo "0"
    return
  fi

  echo $(( (byte_count + APPROX_CHARS_PER_TOKEN - 1) / APPROX_CHARS_PER_TOKEN ))
}

get_compaction_guidance() {
  case "$1" in
    AGENTS.md)
      cat <<'EOF'
Rewrite `AGENTS.md` as the authoritative agent contract.
- Preserve the goal, environment paths, constraints, validation commands, mandatory startup reads, and pause command.
- Remove duplicate guidance and compress wording aggressively.
- Keep clear markdown sections.
- Aim to get comfortably under the requested token ceiling.
EOF
      ;;
    PROGRESS.md)
      cat <<'EOF'
Rewrite `PROGRESS.md` as a short handoff log.
- Keep only the latest useful status, blockers, and next step.
- Drop stale session history, duplicated instructions, and broad backlog text.
- Prefer a tiny dated note or a few bullets over paragraphs.
- Aim to get comfortably under the requested token ceiling.
EOF
      ;;
    memory.md)
      cat <<'EOF'
Rewrite `memory.md` as durable memory only.
- Keep only still-true facts, decisions, constraints, and open questions.
- Remove temporary status chatter, duplicated mission text, and anything that belongs in `PROGRESS.md` instead.
- If there are no real durable facts yet, leave a minimal placeholder rather than inventing content.
- Aim to get comfortably under the requested token ceiling.
EOF
      ;;
    *)
      cat <<'EOF'
Rewrite the target note in place while preserving only the essential information.
EOF
      ;;
  esac
}

already_compacted_this_iteration() {
  case "${COMPACTED_THIS_ITERATION:-|}" in
    *"|$1|"*)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

mark_compacted_this_iteration() {
  COMPACTED_THIS_ITERATION="${COMPACTED_THIS_ITERATION:-|}$1|"
}

compact_context_file() {
  local relative_path="$1"
  local phase="$2"
  local absolute_path="$WORKSPACE/$relative_path"
  local current_bytes current_tokens new_bytes new_tokens prompt prompt_bytes

  if [ ! -f "$absolute_path" ]; then
    return
  fi

  if already_compacted_this_iteration "$relative_path"; then
    return
  fi

  current_bytes="$(get_file_bytes "$absolute_path")"
  current_tokens="$(estimate_tokens_from_bytes "$current_bytes")"

  if [ "$current_tokens" -lt "$COMPACTION_TOKEN_LIMIT" ]; then
    return
  fi

  if [ ! -f "$COMPACTION_PROMPT_TEMPLATE" ]; then
    echo ">>> Context compaction skipped for $relative_path: missing prompt template"
    return
  fi

  prompt="$(cat "$COMPACTION_PROMPT_TEMPLATE")

---

Target file: /workspace/$relative_path
Trigger phase: $phase
Current size: $current_bytes bytes
Approx current tokens: $current_tokens
Approx token ceiling: $COMPACTION_TOKEN_LIMIT
Approx byte ceiling: $COMPACTION_BYTE_LIMIT

$(get_compaction_guidance "$relative_path")"

  prompt_bytes=$(printf "%s" "$prompt" | wc -c | tr -d ' ')
  echo ">>> Context compaction triggered for $relative_path during $phase (~${current_tokens} tokens >= ${COMPACTION_TOKEN_LIMIT})"
  echo ">>> Context compaction prompt size: ${prompt_bytes} bytes"
  cd "$WORKSPACE"
  opencode run "$prompt" 2>&1 || echo ">>> compaction opencode exited with code $?"
  new_bytes="$(get_file_bytes "$absolute_path")"
  new_tokens="$(estimate_tokens_from_bytes "$new_bytes")"
  echo ">>> Context compaction result for $relative_path: ${current_bytes} bytes (~${current_tokens} tokens) -> ${new_bytes} bytes (~${new_tokens} tokens)"
  if [ "$new_tokens" -ge "$COMPACTION_TOKEN_LIMIT" ]; then
    echo ">>> Warning: $relative_path is still at or above the approximate compaction ceiling"
  fi
  mark_compacted_this_iteration "$relative_path"
}

maybe_compact_context_files() {
  local phase="$1"
  local relative_path

  for relative_path in "${COMPACTION_FILES[@]}"; do
    compact_context_file "$relative_path" "$phase"
  done
}

install_git_hook() {
  if [ ! -f "$HOOK_SOURCE" ]; then
    return
  fi

  mkdir -p "$(dirname "$HOOK_TARGET")"
  if ! cmp -s "$HOOK_SOURCE" "$HOOK_TARGET" 2>/dev/null; then
    cp "$HOOK_SOURCE" "$HOOK_TARGET"
    chmod +x "$HOOK_TARGET"
  fi
}

ensure_bot_dependencies() {
  if [ ! -f "$BOT_DIR/package.json" ]; then
    return
  fi

  CURRENT_HASH="$(compute_bot_deps_hash)"
  PREVIOUS_HASH=""
  if [ -f "$BOT_DEPS_HASH_FILE" ]; then
    PREVIOUS_HASH="$(cat "$BOT_DEPS_HASH_FILE")"
  fi

  if [ ! -x "$BOT_DIR/node_modules/.bin/rollup" ] || [ ! -d "$BOT_DIR/node_modules/typescript" ] || [ "$CURRENT_HASH" != "$PREVIOUS_HASH" ]; then
    echo ">>> Syncing bot dependencies..."
    if (
      cd "$BOT_DIR" &&
      npm install --no-fund --no-audit
    ) > "$WORKSPACE/.npm_install_output" 2>&1; then
      echo "$CURRENT_HASH" > "$BOT_DEPS_HASH_FILE"
      tail -n 20 "$WORKSPACE/.npm_install_output" || true
    else
      echo ">>> npm install failed; recent output:"
      tail -n 40 "$WORKSPACE/.npm_install_output" || true
    fi
  fi
}

capture_command_output() {
  local target_file="$1"
  shift

  local temp_file="${target_file}.tmp.$$"
  local rc=0

  set +e
  "$@" > "$temp_file" 2>&1
  rc=$?
  set -e

  if [ "$rc" -eq 75 ]; then
    echo ">>> Rate limited; leaving $(basename "$target_file") unchanged"
    rm -f "$temp_file"
    return 0
  fi

  mv "$temp_file" "$target_file"
  return $rc
}

install_git_hook

echo "=== Screeps AI Ralph Loop Starting ==="
echo "=== Model: $MODEL_NAME ==="
echo "=== Target: screeps.com MMO ==="
echo "=== Mode: Forever ==="

while true; do
  ITERATION=$(cat "$ITERATION_FILE")
  NO_CHANGE_COUNT=$(cat "$NO_CHANGE_COUNT_FILE")
  ITERATION=$((ITERATION + 1))
  echo "$ITERATION" > "$ITERATION_FILE"

  echo ""
  echo "============================================"
  echo "=== ITERATION $ITERATION - $(date -Iseconds) ==="
  echo "============================================"

  COMPACTED_THIS_ITERATION="|"
  install_git_hook
  ensure_bot_dependencies
  maybe_compact_context_files "pre-run"

  BOT_SOURCE_FILES="$(
    {
      find "$BOT_DIR" -maxdepth 1 -type f \
        \( -name 'package.json' -o -name 'package-lock.json' -o -name 'tsconfig*.json' -o -name 'jest.config.js' -o -name 'rollup.config.js' -o -name '.eslintrc.js' -o -name '.eslintignore' -o -name '.gitignore' -o -name 'deploy.js' -o -name 'status.js' -o -name 'memdump.js' -o -name 'reset-memory.js' -o -name 'screeps-api.js' -o -name 'rate-limit-alert.js' -o -name 'room-vision.js' \) \
        ! -name '*.bak' ! -name '*.backup';
      find "$BOT_DIR/src" -type f \
        \( -name '*.ts' -o -name '*.js' -o -name '*.d.ts' \) \
        ! -name '*.bak' ! -name '*.backup';
    } | sort | sed 's#^/workspace/##'
  )"

  # Build the prompt
  PROMPT="$(cat "$WORKSPACE/AGENTS.md")

---

## Ralph Loop — Iteration $ITERATION

## Working Set
\`\`\`
$BOT_SOURCE_FILES
\`\`\`"

  # Append last deploy output if available
  if [ -f "$WORKSPACE/.deploy_output" ]; then
    PROMPT="$PROMPT

---

## Last Deploy Output
\`\`\`
$(tail -n 40 "$WORKSPACE/.deploy_output")
\`\`\`"
  fi

  # Append last status output if available
  if [ -f "$WORKSPACE/.status_output" ]; then
    PROMPT="$PROMPT

---

## Live Bot Status (from last iteration)
\`\`\`
$(tail -n 80 "$WORKSPACE/.status_output")
\`\`\`

Use this status to understand how your bot is performing on the live server.
Only prioritize live errors if they block survival, deployment, or the current focus."
  fi

  # Append room vision output if available
  if [ -f "$WORKSPACE/.vision_output" ]; then
    PROMPT="$PROMPT

---

## Room Vision (from last iteration)
\`\`\`

Use this spatial data to understand room layout, creep positions, and defense gaps.
Run \`node room-vision.js <room> --shard <shard>\` for on-demand snapshots of any room."
  fi

  # If stuck, add a hint
  if [ "$NO_CHANGE_COUNT" -ge 3 ]; then
    PROMPT="$PROMPT

WARNING: No code changes detected for $NO_CHANGE_COUNT iterations.
You are probably re-auditing or wandering.
Re-check live state and choose one concrete issue with the highest leverage.
Avoid a full repo rescan; inspect only the files needed to test the new direction.
If truly blocked, write the blocker and next hypothesis
to PROGRESS.md."
    echo ">>> STUCK DETECTION: No changes for $NO_CHANGE_COUNT iterations, injecting hint"
  fi

  PROMPT_BYTES=$(printf "%s" "$PROMPT" | wc -c | tr -d ' ')
  echo ">>> Prompt size: ${PROMPT_BYTES} bytes"

  # Check for STOP file (AI-requested sleep)
  STOP_FILE="$WORKSPACE/.STOP"
  if [ -f "$STOP_FILE" ]; then
    SLEEP_MIN=$(cat "$STOP_FILE" | tr -dc '0-9')
    SLEEP_MIN=${SLEEP_MIN:-1}
    if [ "$SLEEP_MIN" -gt 15 ]; then
      SLEEP_MIN=15
    fi
    if [ "$SLEEP_MIN" -lt 1 ]; then
      SLEEP_MIN=1
    fi
    echo ">>> STOP file found. Sleeping ${SLEEP_MIN} minutes..."
    rm -f "$STOP_FILE"
    sleep $((SLEEP_MIN * 60))
    echo ">>> Sleep complete. Resuming."
    continue
  fi

  # Run opencode
  echo ">>> Starting opencode..."
  cd "$WORKSPACE"
  opencode run "$PROMPT" 2>&1 || echo ">>> opencode exited with code $?"
  maybe_compact_context_files "post-run"

  # Git checkpoint
  echo ">>> Git checkpoint..."
  cd "$WORKSPACE"
  install_git_hook
  git add -A

  if git diff --cached --quiet; then
    echo ">>> No changes this iteration"
    NO_CHANGE_COUNT=$((NO_CHANGE_COUNT + 1))
  else
    rm -f "$DEPLOY_STATUS_FILE"
    git commit -m "ralph-loop: iteration $ITERATION - $(date -Iseconds)" || true
    NO_CHANGE_COUNT=0
    echo ">>> Changes committed"
    cleanup_git

    DEPLOY_STATUS="failure"
    if [ -f "$DEPLOY_STATUS_FILE" ]; then
      DEPLOY_STATUS="$(tr -d '\r\n' < "$DEPLOY_STATUS_FILE")"
    fi

    if [ "$DEPLOY_STATUS" = "success" ]; then
      echo ">>> Deploy succeeded."

      # Run status check after successful deploy (post-commit hook runs deploy)
      echo ">>> Running bot status check..."
      capture_command_output "$WORKSPACE/.status_output" /bin/bash -lc "cd \"$WORKSPACE/bot\" && node status.js" || true
      # Capture room vision snapshots (ASCII maps + PNGs + spatial analysis)
      capture_command_output "$WORKSPACE/.vision_output" /bin/bash -lc "cd \"$WORKSPACE/bot\" && node room-vision.js" || true
      cd "$WORKSPACE"
    else
      echo ">>> Deploy failed for this iteration."
      if [ -f "$BENCHMARK_SUMMARY_FILE" ]; then
        echo ">>> Latest benchmark summary:"
        tail -n 40 "$BENCHMARK_SUMMARY_FILE" || true
      fi
      if [ -f "$WORKSPACE/.deploy_output" ]; then
        echo ">>> Deploy output:"
        tail -n 40 "$WORKSPACE/.deploy_output" || true
      fi
    fi
  fi
  echo "$NO_CHANGE_COUNT" > "$NO_CHANGE_COUNT_FILE"

  echo ">>> Skipping automatic bot memory dump (use node memdump.js --shard <shard> --segment <id>)"

  echo ">>> Iteration $ITERATION complete. Sleeping 120s..."
  sleep 120
done
