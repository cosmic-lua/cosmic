#!/bin/sh
# The two steps of agent-eval.yml's round, under EVAL_DIR.
#
#     sh .github/scripts/agent-eval.sh prepare
#     sh .github/scripts/agent-eval.sh run
#
# `prepare` boots this checkout's tool, keeps a copy of it as the round's
# binary, and lays the fixture: this commit's tree. `run`, under
# `cosmic-ci identity-run`, asks the model for one word, which stops here
# where the sign-in is refused, before the round would grade each refusal
# as a wrong answer. Then it runs the round (EVAL_TASKS, EVAL_REPS) with
# the binary twice, `main` and its control `ctl`, whose difference is the
# noise, and records the transcripts of doc/guides/agent.md. A task that
# fails is the round's result, not this script's failure: it fails where
# the round wrote no report. What the workflow uploads is put in
# EVAL_DIR/results, without the homes and the binaries.
set -eu
# A runner's steps run with umask 0, which bin/cosmic refuses for its build directory.
umask 022

case "${1-}" in
prepare)
  # The agent's sandbox makes user namespaces, which Ubuntu 24.04 refuses.
  if [ -e /proc/sys/kernel/apparmor_restrict_unprivileged_userns ]; then
    sudo sysctl -qw kernel.apparmor_restrict_unprivileged_userns=0
  fi
  bin/zig build boot
  mkdir -p "$EVAL_DIR/fixture"
  git archive HEAD | tar -x -C "$EVAL_DIR/fixture"
  cp -L "$(bin/cosmic-bootstrap --standalone internal/build/paths.tl "$PWD")/bin/cosmic" "$EVAL_DIR/main"
  "$EVAL_DIR/main" --version
  ;;
run)
  mkdir -p "$EVAL_DIR/hello" "$EVAL_DIR/home" "$EVAL_DIR/results"
  (
    cd "$EVAL_DIR/hello"
    HOME="$EVAL_DIR/home" XDG_DATA_HOME="$EVAL_DIR/home/data" "$EVAL_DIR/main" agent ask --model haiku \
      'Reply with one word: ready'
  )
  status=0
  eval/agent --tool "main=$EVAL_DIR/main" --tool "ctl=$EVAL_DIR/main" --control ctl --fixture "$EVAL_DIR/fixture" \
    --out "$EVAL_DIR/round" --model haiku --tasks "$EVAL_TASKS" --reps "$EVAL_REPS" --no-agents-md || status=$?
  if ! [ -s "$EVAL_DIR/round/report.md" ]; then
    echo "agent-eval.sh: the round wrote no report (exit $status)" >&2
    exit 1
  fi
  bin/cosmic eval/guide.tl "$EVAL_DIR/main" "$EVAL_DIR/guide" || echo "agent-eval.sh: the guide's transcripts are not whole" >&2
  for arm in main ctl; do
    mkdir -p "$EVAL_DIR/results/$arm"
    cp "$EVAL_DIR/round/$arm"/*.txt "$EVAL_DIR/results/$arm/"
  done
  cp "$EVAL_DIR/round/report.md" "$EVAL_DIR/round/results.json" "$EVAL_DIR/round/runs.db" "$EVAL_DIR/results/"
  mkdir -p "$EVAL_DIR/results/guide"
  find "$EVAL_DIR/guide" -maxdepth 1 -type f -exec cp {} "$EVAL_DIR/results/guide/" \;
  # The totals; each task's lines are in the artifact.
  sed '/^## largest/,$d' "$EVAL_DIR/round/report.md" | head -c 60000 >> "$GITHUB_STEP_SUMMARY"
  ;;
*)
  echo "usage: agent-eval.sh prepare|run" >&2
  exit 2
  ;;
esac
