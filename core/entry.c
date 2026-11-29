#include "startup.h"

#include <stdbool.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#if defined(__linux__)
#include <mimalloc.h>
#endif

#include "executable.h"
#include "portable.h"
#include "process.h"

int main (int argc, char **argv) {
#if defined(__linux__)
  /* mimalloc is a Linux core's malloc (build.zig's vendorLibraries), and
   * this reference is what links it. It hands a freed page back to the
   * kernel at once, where its own default waits 1 s: a delayed purge is
   * only scheduled, and runs when mimalloc next collects (an explicit
   * collect, or one slow-path allocation in 10000), so a program that
   * frees and then allocates little keeps the pages resident. A build
   * forks its compile copies seconds apart, and each copy would hold and
   * copy on write every page its parent had not yet handed back. A cold
   * `fix --check core` peaked at 643 MB at 0 ms and 927 MB at 10 ms, in
   * the same time; the cost is one madvise per freed mimalloc page and
   * the faults that refill it. MIMALLOC_PURGE_DELAY still overrides it. */
  if (getenv("MIMALLOC_PURGE_DELAY") == NULL) mi_option_set(mi_option_purge_delay, 0);
  if (cosmic_sandbox_init_asked(argc, argv)) cosmic_sandbox_init();
#endif
#if defined(__APPLE__)
  if (cosmic_trampoline_asked(argc, argv)) cosmic_trampoline(argc, argv);
#endif
  cosmic_raise_descriptor_limit();
  struct cosmic_startup startup;
  /* The artifact is named `--artifact <path>`, or `--artifact=<path>` in
   * one argument. A `#!` line hands its interpreter one argument at most,
   * so a script can name the core as its interpreter only in the joined
   * form. The joined form's slot is rewritten to the path, so the
   * runtime's argv begins with the path under either form.
   *
   * The joined form is taken only with the private contract in the
   * environment, which every start it serves carries. Without it,
   * portable startup could only refuse, and a host program's own first
   * argument is its own. The kernel cuts a `#!` line short without
   * saying so, so startup holds the joined form's path to name the
   * artifact descriptor's file. */
  static const char joined[] = "--artifact=";
  bool private_environment = cosmic_startup_has_private_environment();
  /* TODO: take `--artifact <path>` only with the private environment too,
   * or look for the host trailer first: a host program handed `--artifact`
   * as its first argument today loses it, and the next, to a portable
   * startup that can only refuse. Every start that means it (the
   * launcher, Proc.relaunch, ci/fixtures' runtime and identity cases)
   * sets the environment; it waits on a change of its own that moves that
   * refusal and runs ci/run-local's fixtures over it. */
  bool artifact_argument = argc >= 2 && strcmp(argv[1], "--artifact") == 0;
  bool artifact_joined = private_environment && argc >= 2 &&
                         strncmp(argv[1], joined, sizeof joined - 1) == 0;
  if (artifact_argument || private_environment) {
    if (artifact_argument && argc >= 3) {
      cosmic_startup_portable(&startup, argv[2]);
      return cosmic_runtime_entry(&startup, argc - 2, argv + 2);
    }
    if (artifact_joined) {
      argv[1] += sizeof joined - 1;
      cosmic_startup_portable(&startup, argv[1]);
      startup.artifact_path_names_descriptor = true;
      return cosmic_runtime_entry(&startup, argc - 1, argv + 1);
    }
    cosmic_startup_portable(&startup, NULL);
    return cosmic_runtime_entry(&startup, argc, argv);
  }
  /* A host program is this core with its database appended: the running
   * executable itself says so, in its trailer. */
  static char self[COSMIC_ARTIFACT_PATH_CAPACITY];
  int fd = cosmic_executable_fd();
  if (fd >= 0 && cosmic_host_trailer(fd) &&
      cosmic_executable_path(self, sizeof self)) {
    cosmic_startup_host(&startup, fd, self);
    return cosmic_runtime_entry(&startup, argc, argv);
  }
  if (fd >= 0) close(fd);
  /* A bare core, which takes no program arguments of its own but `--boot`,
   * runs against a database file of its own when its first argument says
   * so. It comes after the host check, so a host program's own first
   * argument stays its own, and the runtime's argv begins with the path
   * as it does under `--artifact`. */
  if (argc >= 2 && strcmp(argv[1], "--database") == 0) {
    cosmic_startup_database(&startup, argc >= 3 ? argv[2] : NULL);
    int named = argc >= 3 ? 2 : 0;
    return cosmic_runtime_entry(&startup, argc - named, argv + named);
  }
  cosmic_startup_native(&startup);
  return cosmic_runtime_entry(&startup, argc, argv);
}
