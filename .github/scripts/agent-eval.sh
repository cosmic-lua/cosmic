#!/bin/sh
# The steps of agent-eval.yml, under EVAL_DIR.
#
#     sh .github/scripts/agent-eval.sh prepare|round|guide|gather
#
# `prepare` boots this checkout's tool, keeps a copy of it as the round's
# binary, and lays the fixture: this commit's tree.
#
# `round` and `guide` run under `cosmic-ci identity-run`. `round` runs
# eval/agent (EVAL_TASKS, EVAL_REPS) with the binary twice, `main` and its
# control `ctl`, whose difference is the noise. A task that fails is the
# round's result, not this script's failure: it fails where the round is
# not whole (eval/agent's exit 3: a sign-in refused, a run broken or
# missing). `guide` records the transcripts of doc/guides/agent.md.
#
# `gather` puts what the workflow uploads in EVAL_DIR/results, as far as
# the steps before it came, without the homes and the binaries, and the
# report's totals in the run's summary.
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
round)
  # The system's programs alone: the agent's sandbox grants each directory of PATH, and a runner's names many.
  export PATH=/usr/local/bin:/usr/bin:/bin
  status=0
  eval/agent --tool "main=$EVAL_DIR/main" --tool "ctl=$EVAL_DIR/main" --control ctl --fixture "$EVAL_DIR/fixture" \
    --out "$EVAL_DIR/round" --model haiku --tasks "$EVAL_TASKS" --reps "$EVAL_REPS" --no-agents-md || status=$?
  case $status in
  0 | 1) ;;
  *) exit "$status" ;;
  esac
  ;;
guide)
  export PATH=/usr/local/bin:/usr/bin:/bin
  bin/cosmic eval/guide.tl "$EVAL_DIR/main" "$EVAL_DIR/guide"
  ;;
gather)
  results=$EVAL_DIR/results
  mkdir -p "$results/main" "$results/ctl" "$results/guide"
  for name in runs.db round.log report.md results.json main ctl; do
    [ -e "$EVAL_DIR/round/$name" ] || continue
    if [ -d "$EVAL_DIR/round/$name" ]; then
      find "$EVAL_DIR/round/$name" -maxdepth 1 -name '*.txt' -exec cp {} "$results/$name/" \;
    else
      cp "$EVAL_DIR/round/$name" "$results/"
    fi
  done
  if [ -d "$EVAL_DIR/guide" ]; then
    find "$EVAL_DIR/guide" -maxdepth 1 -type f -exec cp {} "$results/guide/" \;
  fi
  if [ -e "$results/report.md" ]; then
    # The totals; each task's lines are in the artifact.
    sed '/^## largest/,$d' "$results/report.md" | head -c 60000 >> "$GITHUB_STEP_SUMMARY"
  else
    echo "The round wrote no report: see round.log in the artifact." >> "$GITHUB_STEP_SUMMARY"
  fi
  ;;
*)
  echo "usage: agent-eval.sh prepare|round|guide|gather" >&2
  exit 2
  ;;
esac
