--- The production POSIX launcher template for portable artifacts.
---
--- This is a Teal module, rather than a loose build-time asset, because a
--- shipped Cosmic reads [`internal.build.artifact`] and its dependencies from its Store
--- projection. `render` substitutes the generated target arms into it,
--- and, for a test build, the portable test hook and its call sites.

local record launcher
end

local template = [=[#!/bin/sh
# Cosmic portable artifact format v2.
#
# The directory containing the managed cache leaf is the trust boundary: it
# must be controlled by this user, or be a sticky temp directory. The launcher,
# or on a warm start the core it starts, checks the leaf and its entries, but
# does not claim to make a hostile HOME, TMPDIR or cache parent safe.

portable_die() {
  printf 'cosmic portable: %s\n' "$*" >&2
  exit 126
}

# Select two unused descriptors before opening anything or mutating the cache.
# Each literal candidate is probed in both directions: a readability-only probe
# misses writable descriptors, while the pair also catches inherited sockets.
# `command` keeps a failed redirection on the special builtin `:` from ending
# the shell, so the probe needs no child shell, and its redirections last only
# for the probe. stderr is redirected first, so the failure prints nothing.
# Only the controlled numeric left-hand side of a redirection is evaluated
# below; path strings stay quoted variable references.
cosmic_artifact_fd=
cosmic_core_fd=
for portable_candidate in 3 4 5 6 7 8 9; do
  if ! command : 2>/dev/null <&"$portable_candidate" &&
     ! command : 2>/dev/null >&"$portable_candidate"; then
    if [ -z "$cosmic_artifact_fd" ]; then
      cosmic_artifact_fd=$portable_candidate
    else
      cosmic_core_fd=$portable_candidate
      break
    fi
  fi
done
[ -n "$cosmic_core_fd" ] ||
  portable_die 'fewer than two private descriptors are available in 3 through 9'

case $0 in
  /*) cosmic_artifact=$0 ;;
  *) cosmic_artifact=$PWD/$0 ;;
esac

# The kernel names its OS and machine under /proc/sys/kernel, which the shell's
# own `read` takes with no child process: `uname -sm` costs a fork and an exec,
# about a millisecond of every start. macOS has no /proc, and there bash, its
# /bin/sh unless that is switched, names them in OSTYPE and HOSTTYPE (`darwin26`,
# `arm64`), or keeps the values an environment gives it: a wrong one picks no
# core but another the artifact verifies, or none (`unsupported target`). Where
# neither answers (a shell that is not bash, a Linux with no /proc, or an older
# one with no `arch`), uname does. `arch` is the kernel's own machine, which a
# 32-bit personality (`setarch linux32`) does not change as it changes uname's:
# such a process runs the 64-bit core, as it can.
if { IFS= read -r portable_os < @KERNEL@/ostype &&
     IFS= read -r portable_arch < @KERNEL@/arch; } 2>/dev/null; then
  portable_system="$portable_os $portable_arch"
else
  case ${BASH_VERSION:+bash}/${OSTYPE-}/${HOSTTYPE-} in
    bash/darwin*/arm64) portable_system='Darwin arm64' ;;
    *) portable_system=$(uname -sm) ;;
  esac
fi
case "$portable_system" in
@TARGETS@
  *) portable_die 'unsupported target' ;;
esac
@SELECT_HOOK@

# Keep this open across extraction and exec: startup adopts this descriptor,
# and extraction deliberately reads it rather than reopening the pathname.
eval 'exec '"$cosmic_artifact_fd"'<"$cosmic_artifact"' ||
  portable_die 'cannot open the portable artifact'
@ADOPT_HOOK@

# 1 only for the leaf the launcher names under HOME, whose leaf and parents
# it makes itself; see the warm start below.
cosmic_cache_own=0
if [ "${COSMIC_PORTABLE_CACHE+x}" = x ]; then
  cosmic_cache=${COSMIC_PORTABLE_CACHE-}
  case $cosmic_cache in
    /*) ;;
    *) portable_die 'COSMIC_PORTABLE_CACHE must be an absolute path' ;;
  esac
else
  case ${XDG_CACHE_HOME-} in
    /*)
      cosmic_cache=$XDG_CACHE_HOME/cosmic/cores
      # The default spelled out (cosmic agent's policy sets it so) is the
      # leaf under HOME too.
      case ${HOME-} in
        /*) if [ "$XDG_CACHE_HOME" = "$HOME/.cache" ]; then cosmic_cache_own=1; fi ;;
      esac
      ;;
    *)
      case ${HOME-} in
        /*)
          case $cosmic_os in
            Darwin) cosmic_cache=$HOME/Library/Caches/cosmic/cores ;;
            *) cosmic_cache=$HOME/.cache/cosmic/cores ;;
          esac
          cosmic_cache_own=1
          ;;
        *)
          # No absolute HOME: a leaf of its own directly in the temp
          # directory, named for this user. /tmp is sticky, so no one else
          # can rename the leaf, and one created first by anyone else fails
          # the owner check below rather than being adopted.
          cosmic_temp_uid=$(id -u) || portable_die 'cannot determine cache owner'
          case ${TMPDIR-} in
            /*) cosmic_cache=$TMPDIR/cosmic-cores-$cosmic_temp_uid ;;
            *) cosmic_cache=/tmp/cosmic-cores-$cosmic_temp_uid ;;
          esac
          ;;
      esac
      ;;
  esac
fi

# A trailing slash makes lstat-style commands follow a symlink-to-directory.
# Remove only trailing separators, retaining the root path itself; earlier
# components remain inside the documented trusted-parent boundary.
while [ "$cosmic_cache" != / ] && [ "${cosmic_cache%/}" != "$cosmic_cache" ]; do
  cosmic_cache=${cosmic_cache%/}
done

cosmic_key=core-$cosmic_target_id-$cosmic_configuration_id-$cosmic_length-$cosmic_sha256
cosmic_core=$cosmic_cache/$cosmic_key
cosmic_repair_lock=$cosmic_cache/.repair-$cosmic_key
cosmic_stamp=$cosmic_cache/.verified-$cosmic_key
# Whether the entry to run was hashed by this launcher, just now.
cosmic_core_hashed=0

# Replaces this shell with the core at `cosmic_run`, open on its descriptor,
# handing it the artifact and what the launcher chose.
portable_start() {
  # This is the complete bounded private launcher/startup environment contract.
  COSMIC_PORTABLE_ARTIFACT_FD=$cosmic_artifact_fd
  COSMIC_PORTABLE_CORE_FD=$cosmic_core_fd
  COSMIC_PORTABLE_TARGET_ID=$cosmic_target_id
  COSMIC_PORTABLE_CONFIGURATION_ID=$cosmic_configuration_id
  COSMIC_PORTABLE_CORE_OFFSET=$cosmic_offset
  COSMIC_PORTABLE_CORE_LENGTH=$cosmic_length
  COSMIC_PORTABLE_CORE_SHA256=$cosmic_sha256
  # The entry was hashed here, just now: startup need not hash it again.
  if [ "$cosmic_core_hashed" = 1 ]; then
    COSMIC_PORTABLE_CORE_HASHED=1
    export COSMIC_PORTABLE_CORE_HASHED
  else
    unset COSMIC_PORTABLE_CORE_HASHED
  fi
  export COSMIC_PORTABLE_ARTIFACT_FD COSMIC_PORTABLE_CORE_FD
  export COSMIC_PORTABLE_TARGET_ID COSMIC_PORTABLE_CONFIGURATION_ID
  export COSMIC_PORTABLE_CORE_OFFSET COSMIC_PORTABLE_CORE_LENGTH
  export COSMIC_PORTABLE_CORE_SHA256

  # Where test(1) asks the kernel, `test -x` also reflects a noexec filesystem.
  # Check before the special-builtin exec: a non-interactive shell exits on
  # execve failure and never reaches a diagnostic after it.
  [ -x "$cosmic_run" ] ||
    portable_die 'verified core cannot execute on the cache filesystem'
  trap - HUP INT TERM
  trap 'portable_exec_failed "$?"' EXIT
  exec "$cosmic_run" --artifact "$cosmic_artifact" "$@"
}
# BusyBox test answers `-x` from the mode bits alone, so there a noexec cache
# passes the check above and the exec itself fails. ash, dash and mksh still
# run the EXIT trap as they exit on that failure, and a successful exec
# replaces the shell before any trap can run. The shell has already printed
# the errno. 126 is any core found but refused (E2BIG and an LSM denial too),
# so the hint names noexec only as the reading of a Permission denied there.
portable_exec_failed() {
  trap - EXIT
  case $1 in
    126) portable_die 'verified core was refused execution; Permission denied here usually means a noexec cache filesystem' ;;
    *) portable_die 'cannot execute verified core' ;;
  esac
}

# A warm start, with no child process: a sticky leaf this user owns, an
# entry and the stamp startup leaves beside an entry it has hashed, none a
# symbolic link; the entry is run once the shell's own test has found it a
# regular file this user owns and can run. In a sticky directory only a
# file's owner, the directory's or root may rename or remove it, so whoever
# else could write the leaf cannot replace this user's entry between the test
# and the run, and no one else can write the entry while it keeps the 0500
# the launcher gives it. On Linux what is run is the file opened, through
# /proc/self/fd, which holds even where an ancestor of the leaf is another's
# to rename; macOS refuses execve of /dev/fd/N, so there the entry is run by
# its name, as the path below runs it on both. A sticky bit still lets anyone
# who can write the leaf add a hard link to another file this user owns under
# an absent name, and no builtin reads a mode, so two leaves start here. The
# one under HOME: HOME is this user's own, and the launcher makes the leaf
# private. And one named by COSMIC_PORTABLE_CACHE, by any other
# XDG_CACHE_HOME, or in the temp directory, which may be another's to write,
# only once the path below has read its mode, found that no one else can
# write it, and left a mark in it that says so (`.private`, this user's own
# file, naming the leaf). While no one else could write the leaf, no one
# else could plant a mark. One this user has since opened to others is this
# user's choice, refused by startup only once what it holds has run. A leaf
# with no mark, or one that names another path, takes the path below, on
# every start. The entry is not newer than
# its stamp. Startup stamps an entry only once a second has passed since it
# last changed, so a healthy entry is older than its stamp, and an entry
# written since, such as one damaged in place, is newer and takes the path
# below, which hashes and repairs it before it runs. A write that sets the
# old time back, or one in the stamp's own second where test(1) compares
# whole seconds (BusyBox, and bash 3.2, macOS's /bin/sh), still reaches
# startup. What these builtins cannot
# see -- the leaf's mode, the entry's, and whether the entry answers all its
# stamp records -- startup checks before anything else runs
# (core/startup.c), and it removes an entry it refuses, so the next start
# takes the path below. Anything else takes that path now: it inspects
# everything here, repairs what it can, and hashes an entry no stamp holds.
# So do a leaf with no sticky bit, which that path gives it, a Linux with no
# /proc, and a shell whose test(1) has no -O (status 2). `command` keeps a
# failed open from ending the shell.
case $cosmic_os in
  Darwin) cosmic_run=$cosmic_core ;;
  *) cosmic_run=/proc/self/fd/$cosmic_core_fd ;;
esac
cosmic_mark=$cosmic_cache/.private
cosmic_mark_text="cosmic private cache leaf $cosmic_cache"
portable_marked() {
  portable_mark=
  [ -f "$cosmic_mark" ] && [ ! -L "$cosmic_mark" ] && [ -O "$cosmic_mark" ] &&
    { IFS= read -r portable_mark < "$cosmic_mark"; } 2>/dev/null &&
    [ "$portable_mark" = "$cosmic_mark_text" ]
}
if [ -d "$cosmic_cache" ] && [ ! -L "$cosmic_cache" ] && [ -O "$cosmic_cache" ] &&
   [ -k "$cosmic_cache" ] && { [ "$cosmic_cache_own" = 1 ] || portable_marked; } &&
   [ -f "$cosmic_core" ] && [ ! -L "$cosmic_core" ] &&
   [ -f "$cosmic_stamp" ] && [ ! -L "$cosmic_stamp" ] &&
   { command eval 'exec '"$cosmic_core_fd"'<"$cosmic_core"'; } 2>/dev/null &&
   [ -f "$cosmic_run" ] && [ -O "$cosmic_run" ] && [ -x "$cosmic_run" ] &&
   [ ! "$cosmic_run" -nt "$cosmic_stamp" ]; then
  portable_start "$@"
fi

if [ -L "$cosmic_cache" ]; then
  portable_die "cache leaf is a symbolic link: $cosmic_cache"
fi
# The leaf and any parent made here are private, and the leaf is sticky, as
# the warm start needs (one mkdir, which sets the bit itself). Where a filter
# refuses that bit, the leaf is made without it. Only mkdir needs the umask:
# mktemp makes its file 0600 whatever the umask, and the core is chmod 500.
if [ ! -e "$cosmic_cache" ]; then
  (umask 077 && { mkdir -p -m 1700 "$cosmic_cache" 2>/dev/null || mkdir -p "$cosmic_cache"; }) ||
    portable_die "cannot create cache leaf: $cosmic_cache"
fi

# Sets portable_out to one line per path that exists, in the order named; a
# missing path adds nothing and makes the status nonzero. The functions here
# set variables rather than print, so a command substitution runs only the
# utility itself and not a subshell around it too.
portable_lstat() {
  case $cosmic_os in
    Linux) portable_out=$(LC_ALL=C stat -c '%F|%u|%a|%s|%i|%Y|%Z' -- "$@") ;;
    Darwin) portable_out=$(LC_ALL=C stat -f '%HT|%u|%Lp|%z|%i|%m|%c' "$@") ;;
    *) return 1 ;;
  esac
}

portable_kind=
portable_owner=
portable_mode=
portable_size=
portable_identity=
portable_fields=
portable_stat() {
  portable_lstat "$1" || return 1
  portable_fields=$portable_out
  portable_split
}
portable_split() {
  portable_kind=${portable_fields%%|*}
  portable_fields=${portable_fields#*|}
  portable_owner=${portable_fields%%|*}
  portable_fields=${portable_fields#*|}
  portable_mode=${portable_fields%%|*}
  portable_fields=${portable_fields#*|}
  portable_size=${portable_fields%%|*}
  # Inode, modification and change seconds: what a verified stamp records.
  portable_identity=${portable_fields#*|}
  return 0
}

# Whether this user owns a path, given the owner its stat reported. Every
# shell this runs under answers `test -O` itself; one that does not (status
# 2) falls back to id(1), asked once.
portable_uid=
portable_owned() {
  test -O "$1" 2>/dev/null
  case $? in
    0) return 0 ;;
    1) return 1 ;;
  esac
  if [ -z "$portable_uid" ]; then
    portable_uid=$(id -u) || portable_die 'cannot determine cache owner'
  fi
  [ "$2" = "$portable_uid" ]
}

# One stat answers for both the leaf and the selected entry: on a warm start,
# the only one. The entry's line is kept for its first inspection below. A
# symbolic link is judged before any stat reads through it.
portable_entry_fields=
portable_lstat "$cosmic_cache" "$cosmic_core" 2>/dev/null
portable_both=$portable_out
portable_fields=${portable_both%%
*}
if [ "$portable_fields" != "$portable_both" ] && [ ! -L "$cosmic_core" ]; then
  portable_entry_fields=${portable_both#*
}
fi
[ -n "$portable_fields" ] || portable_die "cannot inspect cache leaf: $cosmic_cache"
portable_split
case $portable_kind in
  directory|'Directory') ;;
  *) portable_die "cache leaf is not a directory: $cosmic_cache" ;;
esac
portable_owned "$cosmic_cache" "$portable_owner" ||
  portable_die "cache leaf has a different owner: $cosmic_cache"
# The leaf is judged by who can write it: with group and others unable to,
# nobody else can plant or replace a core, and each entry is checked below
# whatever the leaf's read bits. Linux's stat reports the setgid bit a
# directory inherits from a setgid parent -- one mkdir above makes 2700, or
# 2750 under a group-sharing umask -- where Darwin's %Lp leaves out every
# special bit; the patterns read only the last three octal digits, so a
# special bit is set aside.
case $portable_mode in
  *[2367]|*[2367]?)
    portable_die "cache leaf is writable by group or others, mode $portable_mode: $cosmic_cache (run chmod go-w '$cosmic_cache', or name a directory only you control in COSMIC_PORTABLE_CACHE)" ;;
  *7??) cosmic_cache_writable=1 ;;
  *5??) cosmic_cache_writable=0 ;;
  *) portable_die "cache leaf owner needs mode 7 or 5, not $portable_mode: $cosmic_cache (run chmod u=rwx '$cosmic_cache', or name a directory only you control in COSMIC_PORTABLE_CACHE)" ;;
esac
# The leaf under HOME takes this path on every start while it has no sticky
# bit, as the warm one above needs the bit: it is given one here, once. Where
# it cannot be given one (a read-only file system), the leaf stays as it is,
# and every start pays this path and the chmod.
if [ "$cosmic_cache_own" = 1 ] && [ ! -k "$cosmic_cache" ]; then
  chmod +t "$cosmic_cache" 2>/dev/null || :
fi
# Any other leaf is marked, now that its mode was read, so that its next
# start is warm: best effort, and made new (noclobber), never written
# through a link. A leaf with no sticky bit is not this launcher's to change,
# and is left unmarked.
if [ "$cosmic_cache_own" = 0 ] && [ "$cosmic_cache_writable" = 1 ] &&
   [ -k "$cosmic_cache" ] && ! portable_marked; then
  if [ -e "$cosmic_mark" ] || [ -L "$cosmic_mark" ]; then
    rm -f "$cosmic_mark" 2>/dev/null || :
  fi
  set -C
  { printf '%s\n' "$cosmic_mark_text" > "$cosmic_mark"; } 2>/dev/null || :
  set +C
fi

# Sets portable_actual to a file's SHA-256, or empty when it cannot.
portable_sha256() {
  portable_actual=
  if command -v sha256sum >/dev/null 2>&1; then
    portable_sum=$(sha256sum < "$1") || return 1
  elif command -v shasum >/dev/null 2>&1; then
    portable_sum=$(shasum -a 256 < "$1") || return 1
  else
    return 1
  fi
  portable_actual=${portable_sum%% *}
}

# The core's staging file and the decoder stub's are two variables: the first
# is also the repair lock's owner file, which sets and clears it, so a stub
# staged in it would be lost to the cleanup or removed by the lock's release.
cosmic_stage=
cosmic_stub_stage=
cosmic_owns_repair_lock=0

portable_cleanup() {
  if [ -n "$cosmic_stage" ]; then rm -f "$cosmic_stage"; fi
  if [ -n "$cosmic_stub_stage" ]; then rm -f "$cosmic_stub_stage"; fi
  if [ "$cosmic_owns_repair_lock" = 1 ]; then rm -f "$cosmic_repair_lock"; fi
}
trap 'portable_cleanup' EXIT
trap 'exit 126' HUP INT TERM

portable_entry_state=
portable_entry_reason=
portable_inspect_entry() {
  cosmic_core_hashed=0
  if [ -L "$cosmic_core" ]; then
    portable_entry_state=invalid
    portable_entry_reason='is a symbolic link'
    return 0
  fi
  if [ ! -e "$cosmic_core" ]; then
    portable_entry_state=missing
    portable_entry_reason='is absent'
    return 0
  fi
  if [ -n "$portable_entry_fields" ]; then
    portable_fields=$portable_entry_fields
    portable_entry_fields=
    portable_split
  elif ! portable_stat "$cosmic_core"; then
    portable_entry_state=invalid
    portable_entry_reason='cannot be inspected'
    return 0
  fi
  case $portable_kind in
    'regular file'|'Regular File') ;;
    *)
      portable_entry_state=invalid
      portable_entry_reason='is not a regular file'
      return 0
      ;;
  esac
  if ! portable_owned "$cosmic_core" "$portable_owner"; then
    portable_entry_state=invalid
    portable_entry_reason='has a different owner'
    return 0
  fi
  if [ "$portable_mode" != 500 ]; then
    portable_entry_state=invalid
    portable_entry_reason='mode is not 0500'
    return 0
  fi
  if [ "$portable_size" != "$cosmic_length" ]; then
    portable_entry_state=invalid
    portable_entry_reason='length differs'
    return 0
  fi
  # Startup, having hashed this entry, records its size, inode, and
  # modification and change seconds in a stamp beside it, once a second has
  # passed since it last changed. While the entry still answers the same,
  # it has not been written since it was hashed: neither this launcher nor
  # startup hashes it again. Anything else is hashed here, before the core
  # runs, so damage is repaired rather than executed.
  portable_stamp=
  if [ ! -L "$cosmic_stamp" ]; then
    IFS= read -r portable_stamp 2>/dev/null < "$cosmic_stamp" || portable_stamp=
  fi
  if [ "$portable_stamp" != "$portable_size|$portable_identity" ]; then
    portable_sha256 "$cosmic_core"
    if [ "$portable_actual" != "$cosmic_sha256" ]; then
      portable_entry_state=invalid
      portable_entry_reason='digest differs'
      return 0
    fi
    cosmic_core_hashed=1
  fi
  portable_entry_state=valid
  portable_entry_reason=
  return 0
}

# Both forms prevent a symlink destination from being followed. GNU -T also
# disables its destination-directory interpretation. BSD -h supplies the
# no-dereference behavior; an existing real directory is removed or rejected
# by the lstat repair path before this is called.
portable_link() {
  case $cosmic_os in
    Linux) ln -T "$1" "$2" || return 1 ;;
    Darwin) ln -h "$1" "$2" || return 1 ;;
    *) return 1 ;;
  esac
  # BSD ln can interpret an existing real directory as the destination even
  # with -h. Refuse that result and remove only the link this call just made.
  if [ -f "$2" ] && [ ! -L "$2" ]; then return 0; fi
  portable_nested=$2/${1##*/}
  rm -f "$portable_nested" 2>/dev/null || :
  return 1
}


portable_release_repair_lock() {
  rm -f "$cosmic_repair_lock" || portable_die 'cannot release cache repair lock'
  cosmic_owns_repair_lock=0
}

portable_acquire_repair_lock() {
  cosmic_stage=$(mktemp "$cosmic_cache/.repair-owner.XXXXXXXX") ||
    portable_die 'cannot create cache repair owner'
  printf '%s\n' "$$" > "$cosmic_stage" || portable_die 'cannot write cache repair owner'
  if ! portable_link "$cosmic_stage" "$cosmic_repair_lock" 2>/dev/null; then
    rm -f "$cosmic_stage"
    cosmic_stage=
    # Never remove a lock observed here: doing so can race a new owner. Normal
    # signal interruption removes the owner's lock through the trap; SIGKILL
    # may leave this private, plainly named file for its owner to remove.
    portable_die "cache repair is already locked: $cosmic_repair_lock"
  fi
  rm -f "$cosmic_stage"
  cosmic_stage=
  cosmic_owns_repair_lock=1
}

portable_remove_invalid_entry() {
  portable_stat "$cosmic_core" || portable_die 'cannot reinspect invalid cache entry'
  case $portable_kind in
    directory|'Directory')
      rmdir "$cosmic_core" || portable_die 'invalid cache entry directory is not empty'
      ;;
    *) rm -f "$cosmic_core" || portable_die 'cannot remove invalid cache entry' ;;
  esac
  rm -f "$cosmic_stamp" 2>/dev/null || :
}

portable_inspect_entry
cosmic_core_verified=0
if [ "$portable_entry_state" = invalid ]; then
  [ "$cosmic_cache_writable" = 1 ] ||
    portable_die "cache entry $portable_entry_reason and cache is read-only"
  printf 'cosmic portable: cache entry %s; repairing\n' "$portable_entry_reason" >&2
  portable_acquire_repair_lock
@REPAIR_HOOK@
  # The lock covers only the lstat/unlink transition. Extraction and hard-link
  # publication remain lock-free, and no repairer can unlink a published winner.
  portable_inspect_entry
  if [ "$portable_entry_state" = invalid ]; then
    portable_remove_invalid_entry
  fi
  portable_release_repair_lock
fi

if [ "$portable_entry_state" = valid ]; then
  cosmic_core_verified=1
fi
if [ "$cosmic_core_verified" != 1 ]; then
@RECHECK_HOOK@
  # Another launcher may have published a winner since the entry was last
  # seen: a valid one here has been hashed, or its stamp still holds, as a
  # valid one above had.
  portable_inspect_entry
  if [ "$portable_entry_state" = valid ]; then
    cosmic_core_verified=1
  fi
fi
if [ "$cosmic_core_verified" != 1 ]; then
  [ "$cosmic_cache_writable" = 1 ] ||
    portable_die 'selected core is absent and cache is read-only'
  # The stub is written fresh and removed on each cold start, not kept in
  # the leaf: on macOS its first exec, signature validation included, cost
  # 5 ms more than a second exec of the same file (17 against 12 ms;
  # launcher_packed_test.tl's
  # `test_the_first_exec_of_a_staged_stub_is_timed_on_macos`, CI run
  # 41277377525), too little on a cold start to pay for the stamp and repair
  # handling a kept stub would need.
  # A compressed core is decoded by the stub the arm names. The stub is cut
  # out first, from the shared descriptor, which nothing has read: `dd skip=`
  # is relative to its offset, and that is 0 only until a first reader. The
  # stub reads its range with pread, and ignores the offset `dd | head` leaves.
  if [ -n "$cosmic_stub_length" ]; then
    cosmic_stub_stage=$(mktemp "$cosmic_cache/.stub.XXXXXXXX") ||
      portable_die 'cannot create decoder staging entry'
    cosmic_blocks=$(( (cosmic_stub_length + 16383) / 16384 ))
    dd bs=16384 skip="$cosmic_stub_block" count="$cosmic_blocks" \
      <&"$cosmic_artifact_fd" 2>/dev/null |
      head -c "$cosmic_stub_length" > "$cosmic_stub_stage"
    # Its digest is checked here, as nothing else checks the stub before it
    # runs; a truncated stub's differs too.
    portable_sha256 "$cosmic_stub_stage"
    [ "$portable_actual" = "$cosmic_stub_sha256" ] ||
      portable_die 'extracted decoder digest differs'
    chmod 500 "$cosmic_stub_stage" || portable_die 'cannot finish extracted decoder mode'
@STUB_HOOK@
  fi
  cosmic_stage=$(mktemp "$cosmic_cache/.core.XXXXXXXX") ||
    portable_die 'cannot create core staging entry'
  if [ -n "$cosmic_stub_length" ]; then
    # The stub is hashed by path and run by path, inside the private leaf the
    # core is. No pipeline here, so $? is the stub's own: a failed decode
    # stops the launch before anything is checked or published. 126 is the
    # shell's for a stub found and refused, such as on a noexec cache.
    [ -x "$cosmic_stub_stage" ] ||
      portable_die 'decoder stub cannot execute on the cache filesystem'
    cosmic_decoded=0
    "$cosmic_stub_stage" "$cosmic_artifact_fd" "$cosmic_offset" "$cosmic_stored" \
      "$cosmic_length" > "$cosmic_stage" || cosmic_decoded=$?
    rm -f "$cosmic_stub_stage"
    cosmic_stub_stage=
    case $cosmic_decoded in
      0) ;;
      126) portable_die 'decoder stub was refused execution; Permission denied here usually means a noexec cache filesystem' ;;
      *) portable_die "decoder stub failed with status $cosmic_decoded" ;;
    esac
  else
    cosmic_blocks=$(( (cosmic_length + 16383) / 16384 ))
    # `head` trims the final aligned block. POSIX sh has no pipefail, so pipeline
    # success cannot prove dd supplied the requested input: the SHA-256 below
    # detects truncation and equal-length corruption alike.
    dd bs=16384 skip="$cosmic_block" count="$cosmic_blocks" \
      <&"$cosmic_artifact_fd" 2>/dev/null |
      head -c "$cosmic_length" > "$cosmic_stage"
  fi
  # Hashed here, before anything runs: a core damaged at its first bytes
  # would be no program to the kernel, which dash then runs as a script. A
  # short one, as a cut-off download leaves, hashes differently too. Startup
  # is told (COSMIC_PORTABLE_CORE_HASHED), so it hashes the core no second time.
  portable_sha256 "$cosmic_stage"
  [ "$portable_actual" = "$cosmic_sha256" ] ||
    portable_die 'extracted core digest differs'
  cosmic_core_hashed=1
  chmod 500 "$cosmic_stage" || portable_die 'cannot finish extracted core mode'
@PUBLISH_HOOK@
  if portable_link "$cosmic_stage" "$cosmic_core" 2>/dev/null; then
    cosmic_core_verified=1
  else
    portable_inspect_entry
    [ "$portable_entry_state" = valid ] || portable_die 'cannot publish or validate core winner'
    cosmic_core_verified=1
  fi
  rm -f "$cosmic_stage"
  cosmic_stage=
fi

# A cold publisher has hashed its stage and linked that same inode; a warm
# entry was hashed above unless its stamp still holds.
[ "$cosmic_core_verified" = 1 ] || portable_die 'selected core was not verified'
eval 'exec '"$cosmic_core_fd"'<"$cosmic_core"' ||
  portable_die 'cannot open verified core descriptor'
cosmic_run=$cosmic_core
portable_start "$@"
exit
]=]

local test_hook_function = [=[portable_test_hook() {
  [ "${COSMIC_PORTABLE_TEST_HOOK-}" = "$1" ] || return 0
  [ -n "${COSMIC_PORTABLE_TEST_READY-}" ] || portable_die 'test hook names no ready FIFO'
  [ -n "${COSMIC_PORTABLE_TEST_GO-}" ] || portable_die 'test hook names no release FIFO'
  printf 'ready\n' > "$COSMIC_PORTABLE_TEST_READY"
  IFS= read -r portable_test_release < "$COSMIC_PORTABLE_TEST_GO" ||
    portable_die 'test hook was not released'
}
]=]

local function substitute(text: string, marker: string, replacement: string): string
  return (text:gsub(marker, function(): string return replacement end))
end

--- The template without its comment lines, which explain it here but
--- would only spend the header's fixed 16 KiB in every artifact. The
--- template has no heredoc and no quoted text spanning lines, so a line
--- whose first non-blank is `#` is always a comment; the first line is
--- the `#!` interpreter line and stays.
local function without_comments(text: string): string
  local kept: mut {string} = {}
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    if #kept == 0 or not line:match("^%s*#") then kept[#kept + 1] = line end
  end
  return table.concat(kept, "\n")
end

local shipped = without_comments(template)

--- Renders a release launcher, or a fixture-only launcher with deterministic
--- FIFO gates. Release bytes contain neither the hooks nor their environment
--- names.
function launcher.render(arms: string, test_hooks: boolean): string
  local rendered = substitute(shipped, "@TARGETS@", arms)
  if test_hooks then
    rendered = substitute(rendered, "@KERNEL@",
      '"${COSMIC_PORTABLE_TEST_KERNEL-/proc/sys/kernel}"')
    rendered = substitute(rendered, "@SELECT_HOOK@",
      "portable_test_hook after_select")
    rendered = substitute(rendered, "@ADOPT_HOOK@",
      "portable_test_hook after_artifact_open")
    rendered = substitute(rendered, "@REPAIR_HOOK@",
      "  portable_test_hook after_repair_lock")
    rendered = substitute(rendered, "@RECHECK_HOOK@",
      "  portable_test_hook before_recheck")
    rendered = substitute(rendered, "@PUBLISH_HOOK@",
      "  portable_test_hook before_publish")
    rendered = substitute(rendered, "@STUB_HOOK@",
      "    portable_test_hook after_stub")
    rendered = rendered:gsub("portable_die%(%) %{", test_hook_function .. "\nportable_die() {")
  else
    rendered = substitute(rendered, "@KERNEL@", "/proc/sys/kernel")
    rendered = substitute(rendered, "@SELECT_HOOK@", "")
    rendered = substitute(rendered, "@ADOPT_HOOK@", "")
    rendered = substitute(rendered, "@REPAIR_HOOK@", "")
    rendered = substitute(rendered, "@RECHECK_HOOK@", "")
    rendered = substitute(rendered, "@PUBLISH_HOOK@", "")
    rendered = substitute(rendered, "@STUB_HOOK@", "")
  end
  return rendered
end

return launcher
