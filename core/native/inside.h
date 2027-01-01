/* What the files of the native host share: a host, its programs, what they
 * have open, and the calls between those files. host.h is what an app sees. */

#ifndef COSMIC_HOST_INSIDE_H
#define COSMIC_HOST_INSIDE_H

#if defined(__APPLE__)
#define _DARWIN_C_SOURCE
#elif !defined(_GNU_SOURCE)
#define _GNU_SOURCE
#endif

#include <errno.h>
#include <limits.h>
#include <pthread.h>
#include <setjmp.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <sys/stat.h>
#include <sys/types.h>

#include "core.h"
#include "host.h"

/* WASI's numbers of the errors that the host itself makes. */
enum {
  W_ACCES = 2, W_ADDRINUSE = 3, W_ADDRNOTAVAIL = 4, W_AGAIN = 6, W_BADF = 8, W_BUSY = 10, W_CHILD = 12,
  W_CONNREFUSED = 14, W_CONNRESET = 15, W_EXIST = 20, W_FAULT = 21, W_INTR = 27, W_INVAL = 28, W_IO = 29,
  W_ISDIR = 31, W_LOOP = 32, W_NOENT = 44, W_NOEXEC = 45, W_NOMEM = 48, W_NOSYS = 52, W_NOTDIR = 54, W_PERM = 63,
  W_PIPE = 64, W_SPIPE = 70, W_SRCH = 71, W_XDEV = 75
};
/* WASI's numbers of what a descriptor is, and its rights to a file. */
enum { K_NONE = 0, K_DEVICE = 2, K_DIRECTORY = 3, K_FILE = 4, K_STREAM = 6, K_LINK = 7 };
#define RIGHT_READ 2ull
#define RIGHT_WRITE 64ull
#define RIGHT_ALLOCATE 256ull
#define RIGHT_SIZE (1ull << 22)
#define RIGHTS_ALL 0x1fffffffull
/* What WASI calls O_APPEND and O_NONBLOCK. */
#define FLAG_APPEND 1u
#define FLAG_NONBLOCK 4u
/* POLLIN and POLLOUT of wasi-libc. */
#define WANTS_IN 1
#define WANTS_OUT 2

#define PATH_MOST 4096
#define DESCRIPTOR_MOST 65535
/* The signal that is a crash's, SIGABRT, and the one no program holds. */
#define CRASHED 6
#define KILLED 9

/* The letters of a policy. `d` is for a database, with what SQLite has beside
 * it. */
enum { GIVES_R = 1, GIVES_W = 2, GIVES_X = 4, GIVES_C = 8, GIVES_D = 16 };

struct granted {
  char *path;
  unsigned letters;
};
/* What may be done by a program and by all that it starts, as `Policy` of
 * host.mjs. It lives as long as its host. */
struct policy {
  struct granted *paths, *caps;
  size_t path_count, cap_count;
  bool fork, fattr;
  char **connect;
  size_t connect_count;
  /* Whether it is for a program under a new root, which may connect to these
   * servers alone, and the servers, each as `mounts` of host.mjs has it. */
  bool rooted;
  char **mounts;
  size_t mount_count;
  /* The program that it was given to, which may read its own file. */
  char *program;
  struct policy *next;
};

/* Bytes that are put together, or read again from `at`. */
struct bytes {
  char *data;
  size_t length, room, at;
  /* More was read than is there. */
  bool cut;
};

/* What a descriptor is. */
enum opened {
  IS_FILE, IS_FOLDER, IS_DEVICE, IS_STREAM, IS_PIPE_READER, IS_PIPE_WRITER, IS_SOCKET, IS_LISTENER, IS_WATCHER, IS_SIGNALS, IS_EXIT,
  IS_SAYS, IS_ASKS
};

struct listed;
struct connecting;
struct iovec;

/* One open file, which several descriptors of several programs may name. */
struct open {
  _Atomic int holders;
  /* Held for `text`, `length`, `at`, `asked` and what `watched` leads to, as
   * two programs may read the same. */
  pthread_mutex_t turn;
  enum opened is;
  /* The system's, or -1. One that is `ours` never blocks. */
  int fd;
  bool ours;
  _Atomic uint32_t flags;
  uint64_t rights;
  dev_t dev;
  ino_t ino;
  /* Of a file and a directory: its path as programs see it, which a rename
   * of a directory changes under the lock `files` of the host, and the
   * program that opened it. */
  char *path;
  int by;
  struct open *next_folder, *previous_folder;
  /* What a directory holds, for one reading of it. */
  struct listed *list;
  /* Of a socket: who makes the connection still, the end of a pipe whose
   * other end is closed once that is over, and why it was lost. */
  struct connecting *connecting;
  int ear;
  _Atomic int failed;
  /* Of a listener. */
  int port;
  /* Of what leads to a descriptor of the app's: which of the three, from 1, and
   * whose turn it is with that one. */
  int stream;
  pthread_mutex_t *app;
  /* Of the two ends of a pipe and of a connection within the host: a number
   * that both have. */
  int pair;
  /* Of one that says when a process has ended. */
  int pid;
  /* The lock of the open file, `r` or `w` (flock(2)). */
  char locked;
  /* The place in the image of a machine that is saved, from 1. */
  int number;
  /* Of what is read of the host itself: the text, and of one that is asked
   * (IS_ASKS) what is asked, the words that are written being the text until
   * the first read. Of a stream, what comes before all that its descriptor
   * has: bytes that a save found there. */
  char *text;
  size_t length, at;
  char asks[48];
  bool asked;
  /* Of a watcher (watch.c). */
  struct watched *watched;
};

/* What a program becomes, or a child is. */
struct request {
  char *program;
  char **args, **env;
  int pairs[256][2];
  int pair_count;
};

typedef struct w2c_wasi__snapshot__preview1 program;

/* A running program. All but what is said to be shared is its own thread's. */
struct w2c_wasi__snapshot__preview1 {
  /* First, so that a memory leads to its program (memory.c). */
  w2c_core core;
  cosmic_host *host;
  int pid, group;
  /* How long the memory is, whatever its `size` says: that is 0 once the
   * program is stopped, so that its next access of memory ends it. */
  size_t length, reserved;
  sigjmp_buf unwind;
  const char *crash;
  int code;
  char *program;
  char **args, **env;
  struct open **fds;
  /* Those that stay open as the program becomes another. */
  bool *passed;
  size_t room;
  int root;
  /* The mode of the file that is made next, or -1. */
  int making;
  /* The other end of a pipe, asked for next. */
  int pipe_writer, pipe_pair;
  struct request *becomes;
  /* What holds the program that it becomes too, or NULL. */
  struct policy *confined;
  struct policy **policies;
  size_t policy_count;
  /* What it goes on from, in the image of the host, or NULL. */
  const char *image;
  /* By the lock of the host: it waits, and touches nothing until the host is
   * saved. */
  bool still;
  /* What [`host_room`] gives. */
  struct { void *data; size_t size; } rooms[3];
  /* Shared: `wake[1]` is written to as one of these changes. */
  int wake[2];
  _Atomic bool stopped;
  _Atomic int signal;
  _Atomic long long stamp;
  /* Shared, by the lock of the host: where the signals go that a guard of
   * the program holds, or -1. */
  int signals, signals_pair;
};

/* One line of the table of processes. */
struct process {
  int pid, group, parent;
  bool bound, ended;
  int code, signal;
  program *runs;
  /* The ends of pipes whose other ends say that the process has ended. */
  int *exits;
  size_t exit_count;
  struct process *next;
};

struct listener {
  int port;
  /* No other listener of the host has or had it. */
  uint64_t serial;
  /* What holds the program that listens. */
  struct policy **policies;
  size_t policy_count;
  size_t most, count;
  struct waiting { int fd, pair; } *waiting;
  /* The ends of a pipe with a byte for each that waits. */
  int ear, bell;
  struct listener *next;
};

/* What a program wrote as the host was saved, to a stream with no room. */
struct late {
  struct open *open;
  struct bytes bytes;
  struct late *next;
};

struct mount {
  char *at, *real;
  size_t length;
};

struct cosmic_host {
  pthread_mutex_t lock;
  /* Shared by all that follow a path, and held alone as a name or a link
   * changes what a path leads to: so a path that a policy allows is the one
   * that is opened. */
  pthread_rwlock_t files;
  /* By `lock`: the table, the ports, and how many programs run. */
  struct process *processes;
  struct listener *ports;
  uint64_t last_listener;
  int next, running;
  _Atomic int next_pair;
  /* The programs come to stand still, and what is written meanwhile. */
  _Atomic bool saving;
  struct late *late;
  /* How far the programs' clock is before the system's, in nanoseconds. */
  int64_t ahead;
  /* What an image must have been made with. */
  struct bytes fits;
  /* The image that the programs go on from. */
  char *image;
  size_t image_size;
  /* The file of it, whose pages of memory stay sealed until a program takes
   * them, and the key of this one image. */
  uint8_t *sealed;
  size_t sealed_size, sealed_pages;
  uint8_t image_key[32];
  pthread_cond_t less;
  struct open *folders;
  struct policy *policies;
  struct policy **given;
  size_t given_count;
  struct mount *mounts;
  size_t mount_count;
  struct locked_file *locks;
  pthread_mutex_t locks_lock;
  char **args, **env;
  int streams[3];
  /* Whose turn it is with each of them. */
  pthread_mutex_t turns[3];
  int (*open_url)(void *, const char *, bool, bool);
  void *data;
  /* How many connections wait for `open_url` in threads of their own. */
  int asks;
};

/* A path that was followed. */
struct place {
  char path[PATH_MOST];
  char real[PATH_MOST];
  /* Whether something is there, which `st` tells of, and whether a slash
   * ended the path. */
  bool exists, slashed;
  struct stat st;
};

/* host.c */
/* Takes one byte out of a pipe, if one is there. */
void host_take_byte (int fd);
uint32_t host_errno (int number);
/* Fills `to` with random bytes of the system's. */
void host_random (uint8_t *to, size_t size);
/* How a thread leaves the C of its program: the instance ends there, and
 * nothing that a call holds is given back, so none may hold anything. */
enum leaves { ENDS = 1, STOPS, CRASHES, BECOMES };
_Noreturn void host_leave (program *p, enum leaves how);
struct open *host_opened (enum opened is, int fd, bool ours);
void host_put (program *p, size_t fd, struct open *open);
int host_hold (program *p, struct open *open);
uint32_t host_release (program *p, uint32_t fd, bool keeps);
struct open *host_named (program *p, uint32_t fd);
int host_pipe (int ends[2]);
int host_owns (int fd);
void *host_checked (void *made);
void *host_room (program *p, int which, size_t size);
char *host_copied (const char *text);
int64_t host_now (int clock);
uint32_t host_process (program *p, const char *what, struct open **out);
uint32_t host_asked (program *p, struct open *open);
/* One descriptor that a program waits for, and what it waits for there. */
struct want {
  struct open *open;
  short wants;
  /* What came: whether it is ready, whether it has ended, how many bytes are
   * there, and why it failed. */
  bool ready, closed;
  uint32_t bytes;
  int failed;
};
enum waited { WAITED_READY, WAITED_LATE, WAITED_SIGNAL, WAITED_SAVES };
/* What else ends a wait: a signal that a guard holds, and a save. */
enum { BREAKS_SIGNAL = 1, BREAKS_SAVE = 2 };
/* Waits until one of `wants` is ready, `until` (of `host_now(1)`; 0 for no
 * wait, below 0 for no end), or what `breaks` says. It does not return for a
 * program that is stopped. */
enum waited host_waits (program *p, struct want *wants, size_t count, int64_t until, int breaks, long long stamp);
uint32_t host_write (program *p, struct open *open, struct iovec *parts, int count, size_t *done);
/* Writes at most PIPE_BUF bytes to a stream of the app's, or fails with
 * EAGAIN if it has no room. */
ssize_t host_write_app (const struct open *open, const void *data, size_t size);
uint32_t host_read (struct open *open, const struct iovec *parts, int count, size_t *done);

program *host_new_program (cosmic_host *host, int pid, int group);
void host_free_program (program *p);
void host_stop (program *p, int signal);
void host_wake (program *p);
void host_free_open (cosmic_host *host, struct open *open);
void host_forget_process (cosmic_host *host, struct process *gone);
struct open *host_stream_of (cosmic_host *host, int i);
void host_folder (cosmic_host *host, struct open *open);

/* seal.c */
#define SEAL_KEY 32
#define SEAL_SALT 16
#define SEAL_TAG 16
/* Makes the key of the one image that has this salt. */
void host_seal_key (uint8_t own[SEAL_KEY], const uint8_t key[SEAL_KEY], const uint8_t salt[SEAL_SALT]);
/* Seals `size` bytes as the piece `number`. `to` takes SEAL_TAG more. */
void host_seal (const uint8_t own[SEAL_KEY], uint64_t number, uint8_t *to, const void *from, size_t size);
/* Returns whether the `size` bytes at `from`, and the tag after them, are the
 * piece `number` as it was sealed. */
bool host_sealed (const uint8_t own[SEAL_KEY], uint64_t number, const uint8_t *from, size_t size);
/* Opens the piece `number`, or returns false, with no
 * more than sealed bytes at `to`, if it is not as it was sealed. */
bool host_unseal (const uint8_t own[SEAL_KEY], uint64_t number, void *to, const uint8_t *from, size_t size);

/* image.c */
void host_puts (struct bytes *to, const void *data, size_t size);
void host_puts_number (struct bytes *to, int64_t number);
void host_puts_text (struct bytes *to, const char *text);
int64_t host_takes_number (struct bytes *from);
const char *host_takes_text (struct bytes *from);
void host_goes_on (program *p);
void host_writes_late (cosmic_host *host);
void host_forget_image (cosmic_host *host);
void host_forget_late (cosmic_host *host);

/* The linker's name of the core that this is, of core_id.h. */
extern const char cosmic_core_build_id[];
extern const size_t cosmic_core_build_id_length;

/* files.c */
/* Follows `text` from the directory `from`, with a link at its end only where
 * `follows` or a slash after it says so. What `to` says holds while the
 * caller has the lock `files`. */
uint32_t host_follow (program *p, const char *from, const char *text, size_t length, bool follows, struct place *to);
const char *host_real (const cosmic_host *host, const char *path, char *to);
/* Returns true if each policy of the program gives `letters` at `path`, or,
 * with `own`, reading of the file that it runs. */
bool host_obeys (const program *p, const char *path, unsigned letters, bool own);
void host_forget_list (struct listed *list);
uint32_t host_attributes (const program *p, const char *path, const struct open *open);
uint32_t host_chmod (program *p, struct open *open, mode_t mode);

/* locks.c */
uint32_t host_lock (program *p, struct open *open, char kind, long long start, long long length, bool file);
uint32_t host_lock_whole (cosmic_host *host, struct open *open, char kind);
void host_unlock (cosmic_host *host, int pid, dev_t dev, ino_t ino);
void host_unlock_all (cosmic_host *host, int pid);
void host_save_locks (cosmic_host *host, struct bytes *to);
bool host_resume_locks (cosmic_host *host, struct bytes *from, struct open **opens, size_t count);

/* policy.c */
struct policy *host_policy_read (const char *text, size_t length);
bool host_policy_gives (const struct policy *policy, const char *path, unsigned letters, bool strictly);
bool host_policy_changes (const struct policy *policy, const char *path, bool renamed);
bool host_policy_reaches (const struct policy *policy, const char *host, int port, bool named);
/* Adds the directories that `mounts` gives of the server at `url` to `parts`,
 * with a zero after each. Returns true if that is all that the server has. */
bool host_policy_parts (const struct policy *policy, const char *url, struct bytes *parts);
void host_policy_grant (struct policy *policy, const char *target);
void host_policy_free (struct policy *policy);
/* Reads the host and the port of `url` as a browser does, so that the host
 * that is checked is the host that is reached. Returns false if they are not
 * plain. `sent` is the URL as its handler is to have it. */
bool host_reached (const char *url, char host[256], int *port, char sent[PATH_MOST]);

/* network.c */
uint32_t host_open_url (program *p, const char *url, struct open **out);
void host_close_listener (cosmic_host *host, struct open *open);
void host_forget_connection (struct open *open);
bool host_connecting (struct open *open);
int host_pair (int ends[2]);
/* Opens a listener at `port` for `most` connections that wait. */
uint32_t host_listens (cosmic_host *host, int port, size_t most, struct policy *const *policies, size_t policy_count, struct open **out);
bool host_awaits (cosmic_host *host, int port, uint64_t serial, int fd, int pair);

/* watch.c */
uint32_t host_watch_open (struct open **out);
uint32_t host_watch_add (program *p, struct open *open, const char *path, bool whole, char *answer, size_t size);
uint32_t host_watch_remove (struct open *open, long long id);
uint32_t host_watch_read (struct open *open, char *to, size_t size, size_t *got);
void host_watch_free (struct open *open);
void host_watch_save (struct open *open, struct bytes *to);
void host_watch_resume (cosmic_host *host, struct open *open, struct bytes *from);

#endif
