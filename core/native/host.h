/* The native host of the wasm core, for an app that may start no process
 * (iOS) or wants its programs in its own: the core as C
 * (internal/build/native_host.zig), each program in a thread and an instance
 * of its own, over the system's files and network. It gives a program what
 * core/wasm/host.mjs gives it in a page, by the same calls, and passes the
 * same cases (core/native/host_check.tl).
 *
 * All functions here may be called from any thread. Each program takes about
 * ten descriptors, so an app that a system gives few raises RLIMIT_NOFILE.
 * As fcntl(2) has it, the app loses its own locks of a file (SQLite's too) when
 * a program closes that file: it keeps out of the disk of a machine that runs. */

#ifndef COSMIC_HOST_H
#define COSMIC_HOST_H

#include <stdbool.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

  typedef struct cosmic_host cosmic_host;

  /* What a program finds at the path `at`: the file or directory `real` of the
   * system. */
  struct cosmic_host_mount {
    const char *at;
    const char *real;
  };

  struct cosmic_host_options {
    /* The first program's words, NULL last: its name, `--database`, the path
     * of its database as it sees it, and what the program itself is told. */
    const char *const *args;
    /* `NAME=value` each, NULL last. PWD names the directory it starts in. */
    const char *const *env;
    /* The descriptors of its input, output and errors, which stay the app's.
     * While the host runs, nothing else may read the first or write to the
     * others. On macOS a write to one that nobody reads gives EPIPE from now
     * on, and no signal (F_SETNOSIGPIPE). */
    int streams[3];
    /* Without one at `/`, a program sees the system's own files at their own
     * paths. A place that is missing beneath another mount is made, as an
     * empty file or a directory. /dev/null and /dev/zero are always there. */
    const struct cosmic_host_mount *mounts;
    size_t mount_count;
    /* What holds every program, each as the JSON that `Policy` of host.mjs
     * takes. */
    const char *const *policies;
    size_t policy_count;
    /* Asked first of each URL that a program opens as `/dev/url/<url>`, but
     * for the host's own loopback: a connected stream's descriptor, which the
     * host then owns, or an errno below 0. After -ENOENT the host connects
     * `tcp:` itself, and has no other scheme. For a program that a policy
     * holds, `held` is true: the stream leads to the host and port that the
     * URL names and to no other. Where `named` is false then, only a `*`
     * grants the host, which gives no address of a private network. A
     * connection to a Unix socket is `unix:<path>`, with links followed, also
     * where the system has nothing at that path. NULL for none. For `tcp:` it
     * is called in a thread of its own, and the program goes on meanwhile. For
     * any other it is called in the program's thread. `cosmic_host_free` waits
     * for the calls that still run, so none may need what its caller holds,
     * and `data` stays valid until it has returned. */
    int (*open_url)(void *data, const char *url, bool held, bool named);
    void *data;
  };

  /* How a program ended: by the exit status `code` where `signal` is -1. */
  struct cosmic_host_end {
    int code;
    int signal;
  };

  /* Makes a host for these options, which it copies. Returns NULL, with `*why`
   * set to a text that stays, if an option is wrong. */
  cosmic_host *cosmic_host_new(const struct cosmic_host_options *options, const char **why);

  /* Runs the first program to its end. What it started and left ends with it.
   * Once for each host. */
  struct cosmic_host_end cosmic_host_run(cosmic_host *host);

  /* Writes the machine to `file`, sealed by `key`, while `cosmic_host_run`
   * runs it, and ends it by signal 9: each program with its memory and what it
   * has open. A program that comes to no wait within 500 ms after the others
   * is ended first: one that computes, or that waits under a call of C. The
   * file holds all that is in the programs' memory, keys too, so the app keeps
   * `key` where nobody else reads it, as in the keychain, and not beside the
   * file. Returns false if nothing runs, or, with the machine ended, if the
   * first program came to no wait or the file could not be written. */
  bool cosmic_host_save(cosmic_host *host, const char *file, const unsigned char key[32]);

  /* Takes back what `cosmic_host_save` wrote to `file` by `key`, for a host
   * made with the same words, paths of mounts and policies, and before
   * `cosmic_host_run`, which then goes on with it. A connection that led out
   * of the host is reset. Once `key` has opened the file, it is removed, also
   * where the host cannot go on with it. Returns false, with `*why` set to a
   * text that stays, and the host then starts anew: if the file is of another
   * cosmic or another key, was changed, cannot be removed or is taken by
   * another host, or if a file that a program had open has changed. It cannot
   * tell an older file of the same key, which somebody put back, from the last
   * one. */
  bool cosmic_host_resume(cosmic_host *host, const char *file, const unsigned char key[32], const char **why);

  /* Sends the first program a signal by its number on Linux, as kill(2) does:
   * a guard of the program takes 1, 2 and 15, and any other ends it. */
  void cosmic_host_signal(cosmic_host *host, int signal);

  /* Connects to the program that listens at `port` of the host's loopback.
   * Returns a descriptor, which the caller closes, or an errno below 0. */
  int cosmic_host_connect(cosmic_host *host, int port);

  /* Grants `target`, a `host:port` as in `connect`, by the policy `index` of
   * the options from now on. */
  void cosmic_host_grant(cosmic_host *host, size_t index, const char *target);

  /* Frees a host that does not run. */
  void cosmic_host_free(cosmic_host *host);

#ifdef __cplusplus
}
#endif

#endif
