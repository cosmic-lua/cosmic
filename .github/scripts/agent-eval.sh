#!/bin/sh
# The steps of agent-eval.yml, under EVAL_DIR.
#
#     sh .github/scripts/agent-eval.sh prepare|round|guide|gather|tree-prepare|tree-round|tree-gather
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
# report's totals in the run's summary. It prints the report, the failed
# runs, the guide's transcripts and main's other runs in the job's log.
#
# The `tree-` steps run eval/tree with `cosmic agent` on two commits of main, EVAL_OLD and EVAL_NEW: EVAL_TASKS,
# and of EVAL_REPS the part EVAL_PART (K/N). The round is EVAL_JOBS such jobs, which make EVAL_PAIRS pairs of tasks, and
# spends at most EVAL_USD: each job has a share of its own, and what one leaves goes to no other. EVAL_RUNNER claude has Claude Code work in the second arm, pi has Pi, and
# EVAL_EFFORT, where it is not empty, is that arm's effort. Its runs
# last longer than an access token, so eval/signer.tl signs their requests in.
# `tree-gather` prints runs.db in the log too, as base64 of gzip, so that the parts of a round can be put together,
# and of each run that failed its grade, its change and its words.
set -eu
# A runner's steps run with umask 0, which bin/cosmic refuses for its build directory.
umask 022

# The agent's sandbox makes user namespaces, which Ubuntu 24.04 refuses.
allow_namespaces() {
  if [ -e /proc/sys/kernel/apparmor_restrict_unprivileged_userns ]; then
    sudo sysctl -qw kernel.apparmor_restrict_unprivileged_userns=0
  fi
}

# The artifact is public.
drop_tokens() {
  grep -rlaE 'sk-ant-[a-z0-9]+-[A-Za-z0-9_-]{20,}|eyJ[A-Za-z0-9_-]{20,}\.eyJ' "$1" | while IFS= read -r file; do
    echo "agent-eval.sh: $file holds a token, and is not kept" >&2
    rm "$file"
  done
}

refuse() {
  echo "agent-eval.sh: $1" >&2
  exit 2
}

# The most one run may spend, in dollars.
RUN_USD=0.25
# What a run of eval/tree with Haiku is taken to cost where a round's dollars are too few for its runs: more than the
# dearest job's mean, $0.026.
EXPECT_USD=0.03

# Claude Code, as npm serves it: its version, and the digest of its package for this platform.
CLAUDE_VERSION=2.1.357
CLAUDE_SHA256=d6171f94a00222373b9d7ee93b5c052f1d89776c0b549e55e286626a1c430c56

# Puts Claude Code in /usr/local/bin, on the PATH of a round. No script of the package runs.
install_claude() {
  package=claude-code-linux-x64
  curl -fsSL --retry 3 -o "$EVAL_DIR/claude.tgz" \
    "https://registry.npmjs.org/@anthropic-ai/$package/-/$package-$CLAUDE_VERSION.tgz"
  echo "$CLAUDE_SHA256  $EVAL_DIR/claude.tgz" | sha256sum -c -
  sudo tar -xzf "$EVAL_DIR/claude.tgz" -C /usr/local/bin --no-same-owner --strip-components=1 package/claude
  rm "$EVAL_DIR/claude.tgz"
  /usr/local/bin/claude --version
}

# Pi, as its GitHub release serves it: a program with the files it reads beside it.
PI_VERSION=1.11.0
PI_SHA256=347e2f9f2a33eca08b60587e227ea9262772bf1f344708a9b7fc31f7d2bcb6ba

# Puts Pi in /opt/pi, and on the PATH of a round.
install_pi() {
  curl -fsSL --retry 3 -o "$EVAL_DIR/pi.tgz" \
    "https://github.com/earendil-works/pi/releases/download/v$PI_VERSION/pi-linux-x64.tar.gz"
  echo "$PI_SHA256  $EVAL_DIR/pi.tgz" | sha256sum -c -
  sudo tar -xzf "$EVAL_DIR/pi.tgz" -C /opt --no-same-owner pi
  sudo ln -sf /opt/pi/pi /usr/local/bin/pi
  rm "$EVAL_DIR/pi.tgz"
  PI_OFFLINE=1 /usr/local/bin/pi --version
}

tree() {
  eval/tree --arm "old=$EVAL_OLD" --arm "new=$EVAL_NEW" --out "$EVAL_DIR/tree" --tasks "$EVAL_TASKS" --reps "$EVAL_REPS" \
    --part "$EVAL_PART" "$@"
}

# The reps of this job: those of 1 to EVAL_REPS that are every Nth from the Kth.
own_reps() {
  echo $(((EVAL_REPS + ${EVAL_PART#*/} - ${EVAL_PART%/*}) / ${EVAL_PART#*/}))
}

# This job's share of the round's dollars, rounded down: RUN_USD twice, as its two runs under way hold it back, and of
# what all jobs leave after that, as much as it has of the reps. With less, a job makes one run at a time.
share() {
  awk "BEGIN { all = $EVAL_USD - $EVAL_JOBS * 2 * $RUN_USD
    printf \"%.4f\", int((2 * $RUN_USD + all * $(own_reps) / ($EVAL_PAIRS * $EVAL_REPS)) * 10000) / 10000 }"
}

case "${1-}" in
prepare)
  allow_namespaces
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
  # An access token has 7 minutes left at the least when an ask starts (ci/identity.tl).
  eval/agent --tool "main=$EVAL_DIR/main" --tool "ctl=$EVAL_DIR/main" --control ctl --fixture "$EVAL_DIR/fixture" \
    --out "$EVAL_DIR/round" --model haiku --tasks "$EVAL_TASKS" --reps "$EVAL_REPS" --no-agents-md --timeout 400 || status=$?
  echo "$status" > "$EVAL_DIR/status"
  # 1 is a crash's too, which leaves no results.
  if [ "$status" -gt 1 ] || ! [ -s "$EVAL_DIR/round/results.json" ]; then
    echo "agent-eval.sh: the round is not whole (exit $status)" >&2
    exit 3
  fi
  ;;
guide)
  export PATH=/usr/local/bin:/usr/bin:/bin
  bin/cosmic eval/guide.tl "$EVAL_DIR/main" "$EVAL_DIR/guide"
  ;;
gather)
  # What a cancelled round left running would still ask, and write as this reads.
  pkill -KILL -f "$EVAL_DIR/" || true
  sleep 1
  results=$EVAL_DIR/results
  mkdir -p "$results/main" "$results/ctl" "$results/guide"
  for name in runs.db runs.db-wal round.log report.md results.json main ctl; do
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
  drop_tokens "$results"
  status=$(cat "$EVAL_DIR/status" 2>/dev/null || echo none)
  case $status in
  0 | 1) ;;
  *) echo "**The round is not whole (exit $status): its numbers are not a result.**" >> "$GITHUB_STEP_SUMMARY" ;;
  esac
  if [ -e "$results/report.md" ]; then
    # The totals; each task's lines are in the artifact.
    sed '/^## largest/,$d' "$results/report.md" | head -c 60000 >> "$GITHUB_STEP_SUMMARY"
  else
    echo "The round wrote no report: see round.log in the artifact." >> "$GITHUB_STEP_SUMMARY"
  fi
  # The log too, which the API serves where an artifact's host is not reachable: the report, the runs that failed, the
  # guide's transcripts, and last, as they are the most, main's other runs: the report does not say what a slow one that
  # passed read and ran. What a model wrote is in them, so no line of theirs is taken as a workflow command.
  stop=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')
  echo "::stop-commands::$stop"
  show() {
    printf '\n===== %s\n' "${1#"$results/"}"
    cat "$1"
  }
  for file in "$results/report.md" "$results"/main/*.txt "$results"/ctl/*.txt "$results"/guide/*; do
    [ -s "$file" ] || continue
    case $file in
    "$results"/main/*.txt | "$results"/ctl/*.txt) [ "$(head -n 1 "$file")" = "grade: fail" ] || continue ;;
    esac
    show "$file"
  done
  for file in "$results"/main/*.txt; do
    [ -s "$file" ] && [ "$(head -n 1 "$file")" != "grade: fail" ] || continue
    show "$file"
  done
  printf '\n::%s::\n' "$stop"
  ;;
tree-prepare)
  allow_namespaces
  # Refused here, and not after an hour of building.
  case $EVAL_USD in
  *[!0-9.]* | "" | .* | *. | *.*.*) refuse "usd is dollars, such as 0.5" ;;
  esac
  case $EVAL_REPS in
  *[!0-9]* | "" | 0*) refuse "reps is a whole number above 0" ;;
  esac
  # What an earlier attempt paid is not known here.
  [ "$GITHUB_RUN_ATTEMPT" = 1 ] || refuse "a re-run could pass usd: dispatch a new round"
  # A pair of tasks with two arms is 4 runs a rep.
  need=$(awk "BEGIN { print $EVAL_JOBS * 2 * $RUN_USD + $EVAL_PAIRS * 4 * $EVAL_REPS * $EXPECT_USD }")
  awk "BEGIN { exit !($EVAL_USD >= $need) }" || refuse "usd is too few for $EVAL_REPS reps: give $need or more"
  if [ "$(own_reps)" -eq 0 ]; then
    echo "agent-eval.sh: part $EVAL_PART of $EVAL_REPS reps is empty"
    echo "idle=true" >> "$GITHUB_OUTPUT"
    exit 0
  fi
  for commit in "$EVAL_OLD" "$EVAL_NEW"; do
    # A model is asked in what these commits hold, so they are main's.
    # Main holds the commits of each pull request too, which passed no train.
    git rev-list --first-parent HEAD | grep -qx "$(git rev-parse --verify --quiet "$commit^{commit}")" || refuse "not a commit main stood at: $commit"
    # The last of the tasks to land, which an older tree does not hold. Before #6287, older still, an agent counted a long
    # prompt at a fifth of its price, and passed its limit.
    git merge-base --is-ancestor 7a1280ae "$commit" || refuse "older than #6391, which a task undoes: $commit"
  done
  case $EVAL_RUNNER in
  agent) ;;
  claude)
    mkdir -p "$EVAL_DIR"
    install_claude
    ;;
  pi)
    mkdir -p "$EVAL_DIR"
    install_pi
    ;;
  *) refuse "runner is agent, claude or pi" ;;
  esac
  case $EVAL_EFFORT in
  "" | low | medium | high | xhigh | max) ;;
  *) refuse "effort is low, medium, high, xhigh or max, or empty" ;;
  esac
  # The round does not name this store: its runs are to compile what they change.
  mkdir -p -m 0700 "$RUNNER_TEMP/build-cache"
  export COSMIC_BUILD_CACHE="$RUNNER_TEMP/build-cache/cache.db"
  # 1 is a task that is unfit, which no arm runs, and a crash's too: the round prepares what is missing.
  tree --prepare || [ $? -eq 1 ]
  ;;
tree-round)
  export PATH=/usr/local/bin:/usr/bin:/bin
  status=0
  # Each agent's own default for Haiku unless one is given, said so that the round notes it.
  effort=low
  [ "$EVAL_RUNNER" = agent ] || effort=medium
  effort=${EVAL_EFFORT:-$effort}
  tree --runner "new=$EVAL_RUNNER" --effort old=low --effort "new=$effort" --model haiku --run-usd "$RUN_USD" --round-usd "$(share)" --timeout 1200 || status=$?
  # 1 is a crash's too, which leaves no report.
  if [ "$status" -gt 1 ] || ! [ -s "$EVAL_DIR/tree/report.md" ]; then
    echo "agent-eval.sh: the round is not whole (exit $status)" >&2
    exit 3
  fi
  ;;
tree-gather)
  pkill -KILL -f "$EVAL_DIR/" || true
  sleep 1
  results=$EVAL_DIR/results
  mkdir -p "$results"
  for name in runs.db runs.db-wal report.md paid.txt runs; do
    [ ! -e "$EVAL_DIR/tree/$name" ] || cp -R "$EVAL_DIR/tree/$name" "$results/"
  done
  # Of a round that was ended, the runs under way.
  for db in "$EVAL_DIR"/tree/slots/*/home/.local/share/cosmic/agent/sessions.db*; do
    [ -e "$db" ] || continue
    slot=${db#"$EVAL_DIR/tree/slots/"}
    mkdir -p "$results/unfinished/${slot%%/*}"
    cp "$db" "$results/unfinished/${slot%%/*}/"
  done
  for transcripts in "$EVAL_DIR"/tree/slots/*/home/.cache/cosmic/agent/home/.claude/projects \
    "$EVAL_DIR"/tree/slots/*/home/.cache/cosmic/agent/home/.pi/sessions; do
    [ -d "$transcripts" ] || continue
    slot=${transcripts#"$EVAL_DIR/tree/slots/"}
    mkdir -p "$results/unfinished/${slot%%/*}"
    cp -R "$transcripts" "$results/unfinished/${slot%%/*}/"
  done
  drop_tokens "$results"
  stop=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')
  echo "::stop-commands::$stop"
  if [ -e "$results/report.md" ]; then
    head -c 60000 "$results/report.md" >> "$GITHUB_STEP_SUMMARY"
    cat "$results/report.md"
  fi
  for name in paid.txt runs.db runs.db-wal; do
    [ -s "$results/$name" ] || continue
    printf '\n===== %s\n' "$name"
    gzip -9 < "$results/$name" | base64
  done
  for grade in "$results"/runs/*/*/grade.txt; do
    [ -s "$grade" ] && [ "$(head -n 1 "$grade")" = "grade: fail" ] || continue
    run=${grade%/grade.txt}
    for name in grade.txt change.diff words.txt; do
      [ -s "$run/$name" ] || continue
      printf '\n===== failed %s/%s\n' "${run#"$results/runs/"}" "$name"
      # Its end, where an agent's answer is; set in, as a line of a model's could pass for the start of a file.
      tail -c 30000 "$run/$name" | tr '\r' '\n' | sed 's/^/| /'
    done
  done
  printf '\n::%s::\n' "$stop"
  ;;
*)
  echo "usage: agent-eval.sh prepare|round|guide|gather|tree-prepare|tree-round|tree-gather" >&2
  exit 2
  ;;
esac
