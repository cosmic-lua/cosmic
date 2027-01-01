/* The native host's programs and what they have open: each runs in a thread
 * of its own, in an instance of the core of its own, and what core/wasm/
 * host.mjs does for a page is done here by the system. host.h is what an app
 * calls; the calls that a program makes are in calls.c. */

#include "inside.h"

#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/uio.h>
#include <time.h>
#include <unistd.h>

/* SIGNAL_STAMP_UNIT of core/process.h. */
#define STAMP_UNIT 64
/* The stack of a program: the core's own calls are held to a depth, and its
 * stack in wasm to 8 MB. */
#define STACK_SIZE (16u << 20)

/* The program that this thread runs. */
static _Thread_local program *running;

void *host_checked (void *made) {
  /* As small as what the host asks for is, a system with no room for it runs
   * nothing more. */
  if (made == NULL) abort();
  return made;
}

char *host_copied (const char *text) { return host_checked(strdup(text)); }

int64_t host_now (int clock) {
  struct timespec now;
  clock_gettime(clock == 0 ? CLOCK_REALTIME : CLOCK_MONOTONIC, &now);
  return (int64_t)now.tv_sec * 1000000000 + now.tv_nsec;
}

uint32_t host_errno (int number) {
  static const struct { int system; uint32_t wasi; } all[] = {
    { E2BIG, 1 }, { EACCES, W_ACCES }, { EADDRINUSE, W_ADDRINUSE }, { EADDRNOTAVAIL, W_ADDRNOTAVAIL }, { EAFNOSUPPORT, 5 },
    { EAGAIN, W_AGAIN }, { EBADF, W_BADF }, { EBUSY, W_BUSY }, { ECONNABORTED, 13 }, { ECONNREFUSED, W_CONNREFUSED },
    { ECONNRESET, W_CONNRESET }, { EDEADLK, 16 }, { EDQUOT, 19 }, { EEXIST, W_EXIST }, { EFAULT, W_FAULT }, { EFBIG, 22 },
    { EHOSTUNREACH, 23 }, { EILSEQ, 25 }, { EINPROGRESS, 26 }, { EINTR, W_INTR }, { EINVAL, W_INVAL }, { EIO, W_IO },
    { EISDIR, W_ISDIR }, { ELOOP, W_LOOP }, { EMFILE, 33 }, { EMLINK, 34 }, { EMSGSIZE, 35 }, { ENAMETOOLONG, 37 },
    { ENETDOWN, 38 }, { ENETUNREACH, 40 }, { ENFILE, 41 }, { ENOBUFS, 42 }, { ENODEV, 43 }, { ENOENT, W_NOENT },
    { ENOEXEC, W_NOEXEC }, { ENOLCK, 46 }, { ENOMEM, W_NOMEM }, { ENOSPC, 51 }, { ENOSYS, W_NOSYS }, { ENOTCONN, 53 },
    { ENOTDIR, W_NOTDIR }, { ENOTEMPTY, 55 }, { ENOTSUP, 58 }, { ENOTTY, 59 }, { ENXIO, 60 }, { EOVERFLOW, 61 },
    { EPERM, W_PERM }, { EPIPE, W_PIPE }, { EPROTO, 65 }, { ERANGE, 68 }, { EROFS, 69 }, { ESPIPE, W_SPIPE }, { ESTALE, 72 },
    { ETIMEDOUT, 73 }, { ETXTBSY, 74 }, { EXDEV, W_XDEV },
  };
  if (number == 0) return 0;
  for (size_t i = 0; i < sizeof all / sizeof *all; i++) if (all[i].system == number) return all[i].wasi;
  return W_IO;
}

/* Has `fd` never block, stay out of other processes, and end none. */
int host_owns (int fd) {
  if (fd < 0) return fd;
  fcntl(fd, F_SETFD, FD_CLOEXEC);
  fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
#if defined(F_SETNOSIGPIPE)
  fcntl(fd, F_SETNOSIGPIPE, 1);
#endif
  return fd;
}

int host_pipe (int ends[2]) {
  if (pipe(ends) != 0) return -1;
  host_owns(ends[0]);
  host_owns(ends[1]);
  return 0;
}

struct open *host_opened (enum opened is, int fd, bool ours) {
  struct open *open = host_checked(calloc(1, sizeof *open));
  open->is = is;
  open->fd = fd;
  open->ear = -1;
  open->ours = ours;
  open->rights = RIGHTS_ALL;
  pthread_mutex_init(&open->turn, NULL);
  return open;
}

static struct open *says (const char *text, size_t length) {
  struct open *open = host_opened(IS_SAYS, -1, true);
  open->text = host_checked(malloc(length + 1));
  memcpy(open->text, text, length);
  open->length = length;
  return open;
}

void host_free_open (cosmic_host *host, struct open *open) {
  if (open->is == IS_LISTENER) host_close_listener(host, open);
  if (open->is == IS_WATCHER) host_watch_free(open);
  if (open->is == IS_SOCKET) host_forget_connection(open);
  if (open->is == IS_FOLDER) {
    pthread_mutex_lock(&host->lock);
    if (open->previous_folder != NULL) open->previous_folder->next_folder = open->next_folder;
    else if (host->folders == open) host->folders = open->next_folder;
    if (open->next_folder != NULL) open->next_folder->previous_folder = open->previous_folder;
    pthread_mutex_unlock(&host->lock);
    host_forget_list(open->list);
  }
  /* What leads to a descriptor of the app's shares its lock with the app. */
  if (open->locked != '\0' && open->stream == 0) host_lock_whole(host, open, 'u');
  if (open->fd >= 0) close(open->fd);
  if (open->ear >= 0) close(open->ear);
  free(open->path);
  free(open->text);
  pthread_mutex_destroy(&open->turn);
  free(open);
}

/* Puts a directory in the list of those that a rename may move. */
void host_folder (cosmic_host *host, struct open *open) {
  pthread_mutex_lock(&host->lock);
  open->next_folder = host->folders;
  if (open->next_folder != NULL) open->next_folder->previous_folder = open;
  host->folders = open;
  pthread_mutex_unlock(&host->lock);
}

void host_put (program *p, size_t fd, struct open *open) {
  if (fd >= p->room) {
    size_t room = p->room * 2 > fd + 1 ? p->room * 2 : fd + 1;
    p->fds = host_checked(realloc(p->fds, room * sizeof *p->fds));
    p->passed = host_checked(realloc(p->passed, room * sizeof *p->passed));
    memset(p->fds + p->room, 0, (room - p->room) * sizeof *p->fds);
    memset(p->passed + p->room, 0, (room - p->room) * sizeof *p->passed);
    p->room = room;
  }
  atomic_fetch_add(&open->holders, 1);
  p->fds[fd] = open;
}

/* Names `open` by the lowest descriptor that is free. */
int host_hold (program *p, struct open *open) {
  size_t fd = 0;
  while (fd < p->room && p->fds[fd] != NULL) fd++;
  host_put(p, fd, open);
  return (int)fd;
}

struct open *host_named (program *p, uint32_t fd) { return fd < p->room ? p->fds[fd] : NULL; }

/* Closes `fd`, and what it names with its last descriptor. With `keeps`, the
 * process's locks of the file stay. */
uint32_t host_release (program *p, uint32_t fd, bool keeps) {
  struct open *open = host_named(p, fd);
  if (open == NULL) return W_BADF;
  p->fds[fd] = NULL;
  p->passed[fd] = false;
  if (open->is == IS_SIGNALS) {
    pthread_mutex_lock(&p->host->lock);
    if (p->signals >= 0) close(p->signals);
    p->signals = -1;
    pthread_mutex_unlock(&p->host->lock);
  }
  /* As fcntl(2) has it, a process lets go of its locks of a file with any
   * descriptor of it. */
  if (open->is == IS_FILE && !keeps) host_unlock(p->host, p->pid, open->dev, open->ino);
  if (atomic_fetch_sub(&open->holders, 1) == 1) host_free_open(p->host, open);
  return 0;
}

_Noreturn void host_leave (program *p, enum leaves how) { siglongjmp(p->unwind, (int)how); }

/* Ends the program that trapped. wasm-rt-impl.c calls it for each trap
 * (internal/build/native_host.zig). */
_Noreturn void cosmic_host_trapped (wasm_rt_trap_t code);
void cosmic_host_trapped (wasm_rt_trap_t code) {
  program *p = running;
  if (p == NULL) abort();
  if (atomic_load(&p->stopped)) host_leave(p, STOPS);
  p->crash = wasm_rt_strerror(code);
  host_leave(p, CRASHES);
}

void host_take_byte (int fd) {
  char byte;
  (void)!read(fd, &byte, 1);
}

void host_wake (program *p) {
  char byte = 0;
  /* A pipe that is full wakes it too. */
  (void)!write(p->wake[1], &byte, 1);
}

/* Ends a program by `signal` where it waits, or at its next access of
 * memory. The caller has the lock of the host. */
void host_stop (program *p, int signal) {
  int none = 0;
  atomic_compare_exchange_strong(&p->signal, &none, signal);
  atomic_store(&p->stopped, true);
  __atomic_store_n(&p->core.w2c_memory.size, 0, __ATOMIC_SEQ_CST);
  host_wake(p);
  if (p->still) pthread_cond_broadcast(&p->host->less);
}

/* Returns room of `size` bytes that lasts until the next call for the same
 * `which`, because a program that is stopped leaves its call and frees
 * nothing. */
void *host_room (program *p, int which, size_t size) {
  if (size > p->rooms[which].size) {
    free(p->rooms[which].data);
    p->rooms[which].data = host_checked(malloc(size));
    p->rooms[which].size = size;
  }
  return p->rooms[which].data;
}

/* Returns true if a save found bytes in the stream `open`, read or not: its
 * `text` is then the same for as long as it is open. */
static bool keeps (const struct open *open) { return open->is != IS_SAYS && open->is != IS_ASKS && open->text != NULL; }

/* Returns how many bytes a save found in the stream `open` and are not read. */
static size_t kept (struct open *open) {
  if (!keeps(open)) return 0;
  pthread_mutex_lock(&open->turn);
  size_t left = open->length - open->at;
  pthread_mutex_unlock(&open->turn);
  return left;
}

/* Returns true if `open` is ready whatever poll(2) would say. */
static bool always_ready (const struct open *open) {
  return open->is == IS_FILE || open->is == IS_FOLDER || open->is == IS_SAYS || open->is == IS_ASKS || open->fd < 0;
}

enum waited host_waits (program *p, struct want *wants, size_t count, int64_t until, int breaks, long long stamp) {
  struct pollfd *all = host_room(p, 0, (count + 1) * sizeof *all);
  for (;;) {
    bool ready = false, again = false;
    if (breaks & BREAKS_SAVE && atomic_load(&p->host->saving)) return WAITED_SAVES;
    all[0] = (struct pollfd){ .fd = p->wake[0], .events = POLLIN };
    for (size_t i = 0; i < count; i++) {
      struct want *one = &wants[i];
      one->ready = one->closed = false;
      one->bytes = 0;
      all[i + 1] = (struct pollfd){ .fd = -1 };
      /* The end of a connection that is made still is told by a hangup. */
      if (one->open != NULL && host_connecting(one->open)) {
        all[i + 1].fd = one->open->ear;
        /* macOS tells of a hangup only if something is asked for. */
        all[i + 1].events = POLLHUP;
        one->failed = 0;
        continue;
      }
      if (one->open != NULL && one->wants & WANTS_IN && kept(one->open) > 0) {
        one->failed = 0;
        one->ready = ready = true;
        one->bytes = (uint32_t)kept(one->open);
        continue;
      }
      one->failed = one->open == NULL ? W_BADF : atomic_load(&one->open->failed);
      if (one->failed != 0 || always_ready(one->open)) {
        one->ready = ready = true;
        one->bytes = 1;
        continue;
      }
      all[i + 1].fd = one->open->fd;
      all[i + 1].events = (short)((one->wants & WANTS_IN ? POLLIN : 0) | (one->wants & WANTS_OUT ? POLLOUT : 0));
    }
    int64_t left = ready || until == 0 ? 0 : until < 0 ? -1 : until - host_now(1);
    if (until > 0 && left < 0) left = 0;
#if defined(__linux__)
    struct timespec limit = { left / 1000000000, left % 1000000000 };
    int got = ppoll(all, count + 1, left < 0 ? NULL : &limit, NULL);
#else
    int64_t ms = left < 0 ? -1 : (left + 999999) / 1000000;
    int got = poll(all, (nfds_t)(count + 1), ms > INT_MAX ? INT_MAX : (int)ms);
#endif
    if (all[0].revents != 0) {
      char bytes[64];
      while (read(p->wake[0], bytes, sizeof bytes) == sizeof bytes);
    }
    if (atomic_load(&p->stopped)) host_leave(p, STOPS);
    for (size_t i = 0; got > 0 && i < count; i++) {
      struct want *one = &wants[i];
      short said = all[i + 1].revents;
      if (said == 0 || all[i + 1].fd < 0) continue;
      /* One that was made meanwhile is asked again. */
      if (all[i + 1].events == POLLHUP) {
        again = again || !host_connecting(one->open);
        continue;
      }
      if (said & POLLERR && one->open->is == IS_SOCKET) {
        int number = 0;
        socklen_t size = sizeof number;
        if (getsockopt(one->open->fd, SOL_SOCKET, SO_ERROR, &number, &size) == 0 && number != 0)
          atomic_store(&one->open->failed, one->failed = (int)host_errno(number));
      }
      bool in = said & (POLLIN | POLLHUP | POLLERR | POLLNVAL), out = said & (POLLOUT | POLLHUP | POLLERR | POLLNVAL);
      if (!((one->wants & WANTS_IN && in) || (one->wants & WANTS_OUT && out))) continue;
      one->ready = ready = true;
      int bytes = 0;
      if (said & (POLLIN | POLLHUP) && ioctl(one->open->fd, FIONREAD, &bytes) == 0) one->bytes = (uint32_t)bytes;
      one->closed = bytes == 0 && (said & (POLLHUP | POLLERR) || (said & POLLIN && one->open->is == IS_SOCKET));
    }
    if (again && !ready) continue;
    if (ready) return WAITED_READY;
    if (breaks & BREAKS_SIGNAL && atomic_load(&p->stamp) != stamp) return WAITED_SIGNAL;
    if (until == 0 || (until > 0 && host_now(1) >= until)) return WAITED_LATE;
  }
}

/* Has `p` need its image no more. Until then a save waits for it. */
static void lets_go (program *p) {
  pthread_mutex_lock(&p->host->lock);
  p->image = NULL;
  pthread_mutex_unlock(&p->host->lock);
}

/* Waits as the record says that the core leaves where it parks. */
static void parks (program *p) {
  uint32_t record = p->core.w2c_cosmic_wasm_waiting, fds, count;
  int64_t timeout;
  if ((uint64_t)record + 16 > p->length) wasm_rt_trap(WASM_RT_TRAP_OOB);
  long long stamp = atomic_load(&p->stamp);
  const uint8_t *data = p->core.w2c_memory.data;
  memcpy(&fds, data + record, 4);
  memcpy(&count, data + record + 4, 4);
  memcpy(&timeout, data + record + 8, 8);
  if ((uint64_t)fds + (uint64_t)count * 8 > p->length) wasm_rt_trap(WASM_RT_TRAP_OOB);
  struct want *wants = host_room(p, 1, count * sizeof *wants);
  for (uint32_t i = 0; i < count; i++) {
    uint32_t fd;
    memcpy(&fd, data + fds + 8 * (uint64_t)i, 4);
    memcpy(&wants[i].wants, data + fds + 8 * (uint64_t)i + 4, 2);
    wants[i].open = host_named(p, fd);
  }
  int64_t until = timeout < 0 ? -1 : timeout == 0 ? 0 : host_now(1) + timeout;
  /* A signal that a guard holds ends a wait for descriptors, as poll(2)'s,
   * and no sleep, which has none. */
  if (host_waits(p, wants, count, until, (fds != 0 ? BREAKS_SIGNAL : 0) | BREAKS_SAVE, stamp) != WAITED_SAVES) {
    if (p->image != NULL) lets_go(p);
    return;
  }
  /* Nothing of the program is on the stack here, so its memory is all of it.
   * It waits for what is left of the time as it goes on from the image. */
  timeout = until <= 0 ? until : until - host_now(1);
  if (until > 0 && timeout < 0) timeout = 0;
  memcpy(p->core.w2c_memory.data + record + 8, &timeout, 8);
  pthread_mutex_lock(&p->host->lock);
  p->still = true;
  p->image = NULL;
  pthread_cond_broadcast(&p->host->less);
  while (!atomic_load(&p->stopped)) pthread_cond_wait(&p->host->less, &p->host->lock);
  p->still = false;
  pthread_mutex_unlock(&p->host->lock);
  host_leave(p, STOPS);
}

/* Reads a stream of the app's by its `turn`, which is held from the question if
 * it is ready until it is read or written: another program may use the same
 * one, and a read of one that is no longer ready would block where nothing
 * ends it. */
static ssize_t read_app (const struct open *open, const struct iovec *parts, int count) {
  struct pollfd one = { .fd = open->fd, .events = POLLIN };
  ssize_t got = -1;
  pthread_mutex_lock(open->app);
  if (poll(&one, 1, 0) == 0) errno = EAGAIN;
  else got = readv(open->fd, parts, count);
  int number = errno;
  pthread_mutex_unlock(open->app);
  errno = number;
  return got;
}

ssize_t host_write_app (const struct open *open, const void *data, size_t size) {
  struct pollfd one = { .fd = open->fd, .events = POLLOUT };
  ssize_t got = -1;
  pthread_mutex_lock(open->app);
  /* A pipe that is said to have room takes this much and does not block. A
   * terminal may, until someone reads it. */
  if (poll(&one, 1, 0) == 0) errno = EAGAIN;
  else got = write(open->fd, data, size < PIPE_BUF ? size : PIPE_BUF);
  int number = errno;
  pthread_mutex_unlock(open->app);
  errno = number;
  return got;
}

uint32_t host_read (struct open *open, const struct iovec *parts, int count, size_t *done) {
  *done = 0;
  if (open->is == IS_PIPE_WRITER || !(open->rights & RIGHT_READ)) return W_BADF;
  if (keeps(open)) {
    pthread_mutex_lock(&open->turn);
    size_t left = open->length - open->at;
    for (int i = 0; i < count; i++) {
      size_t size = parts[i].iov_len < left - *done ? parts[i].iov_len : left - *done;
      if (size > 0) memcpy(parts[i].iov_base, open->text + open->at, size);
      open->at += size;
      *done += size;
    }
    pthread_mutex_unlock(&open->turn);
    if (left > 0) return 0;
  }
  if (host_connecting(open)) return W_AGAIN;
  if (atomic_load(&open->failed) != 0) return (uint32_t)atomic_load(&open->failed);
  ssize_t got;
  do got = open->ours ? readv(open->fd, parts, count) : read_app(open, parts, count); while (got < 0 && errno == EINTR);
  if (got >= 0) {
    *done = (size_t)got;
    return 0;
  }
  uint32_t number = host_errno(errno);
  if (open->is == IS_SOCKET && number != W_AGAIN) atomic_store(&open->failed, (int)number);
  return number;
}

/* Keeps what a program writes to a stream with no room, or after such a write,
 * as the host is saved: the program then comes to a wait. Returns false if
 * `any` is false and nothing was kept of that stream. */
static bool keeps_late (cosmic_host *host, struct open *open, const struct iovec *parts, int count, bool any) {
  pthread_mutex_lock(&host->lock);
  struct late **at = &host->late;
  while (*at != NULL && (*at)->open != open) at = &(*at)->next;
  if (*at == NULL && any) {
    *at = host_checked(calloc(1, sizeof **at));
    (*at)->open = open;
    atomic_fetch_add(&open->holders, 1);
  }
  bool found = *at != NULL;
  for (int i = 0; found && i < count; i++) host_puts(&(*at)->bytes, parts[i].iov_base, parts[i].iov_len);
  pthread_mutex_unlock(&host->lock);
  return found;
}

/* Writes to what is no file. A pipe takes all of it, and pauses the program
 * for that, but for one that asked not to wait; so does what is the app's. A
 * socket takes what it has room for. */
uint32_t host_write (program *p, struct open *open, struct iovec *parts, int count, size_t *done) {
  *done = 0;
  if (open->is == IS_PIPE_READER || open->is == IS_LISTENER || open->is == IS_WATCHER || open->is == IS_SIGNALS || open->is == IS_EXIT || !(open->rights & RIGHT_WRITE)) return W_BADF;
  if (host_connecting(open)) return W_AGAIN;
  if (atomic_load(&open->failed) != 0) return (uint32_t)atomic_load(&open->failed);
  bool pauses = open->is != IS_SOCKET && !(open->is == IS_PIPE_WRITER && atomic_load(&open->flags) & FLAG_NONBLOCK);
  long long stamp = atomic_load(&p->stamp);
  size_t all = 0;
  for (int i = 0; i < count; i++) all += parts[i].iov_len;
  if (atomic_load(&p->host->saving) && keeps_late(p->host, open, parts, pauses ? count : 0, false)) {
    if (!pauses) return W_AGAIN;
    *done = all;
    return 0;
  }
  while (count > 0) {
    if (parts->iov_len == 0) {
      parts++;
      count--;
      continue;
    }
    ssize_t got;
    if (open->ours) got = writev(open->fd, parts, count);
    else {
      struct want one = { .open = open, .wants = WANTS_OUT };
      if (host_waits(p, &one, 1, -1, BREAKS_SAVE, 0) == WAITED_SAVES) {
        /* Not all that it writes meanwhile is late. */
        struct pollfd room = { .fd = open->fd, .events = POLLOUT };
        if (poll(&room, 1, 0) != 1) {
          keeps_late(p->host, open, parts, count, true);
          *done = all;
          return 0;
        }
      }
      got = host_write_app(open, parts->iov_base, parts->iov_len);
    }
    if (got < 0 && errno == EINTR) continue;
    if (got < 0 && errno == EAGAIN && pauses) {
      struct want one = { .open = open, .wants = WANTS_OUT };
      enum waited how = host_waits(p, &one, 1, -1, BREAKS_SIGNAL | BREAKS_SAVE, stamp);
      if (how == WAITED_SIGNAL) return *done > 0 ? 0 : W_INTR;
      if (how != WAITED_SAVES) continue;
      keeps_late(p->host, open, parts, count, true);
      *done = all;
      return 0;
    }
    if (got < 0) return *done > 0 ? 0 : host_errno(errno);
    *done += (size_t)got;
    while (count > 0 && (size_t)got >= parts->iov_len) {
      got -= (ssize_t)parts->iov_len;
      parts++;
      count--;
    }
    if (count > 0) {
      parts->iov_base = (char *)parts->iov_base + got;
      parts->iov_len -= (size_t)got;
    }
  }
  return 0;
}

/* Finds a process in the table, or returns NULL. The caller has the lock of
 * the host. */
static struct process *process_of (cosmic_host *host, int pid) {
  struct process *one = host->processes;
  while (one != NULL && one->pid != pid) one = one->next;
  return one;
}

/* Finds the next after `after` of `parent`'s children that `pid` names: one
 * child, a group for a number below -1, or any for -1. */
static struct process *child_of (cosmic_host *host, struct process *after, int parent, int pid) {
  struct process *one = after == NULL ? host->processes : after->next;
  while (one != NULL && !(one->parent == parent && (pid == -1 || (pid > 0 ? one->pid == pid : one->group == -pid)))) one = one->next;
  return one;
}

void host_forget_process (cosmic_host *host, struct process *gone) {
  struct process **at = &host->processes;
  while (*at != gone) at = &(*at)->next;
  *at = gone->next;
  free(gone->exits);
  free(gone);
}

static void free_words (char **words) {
  for (size_t i = 0; words != NULL && words[i] != NULL; i++) free(words[i]);
  free(words);
}

static void free_request (struct request *request) {
  if (request == NULL) return;
  free(request->program);
  free_words(request->args);
  free_words(request->env);
  free(request);
}

static char **copied_words (const char *const *words) {
  size_t count = 0;
  while (words != NULL && words[count] != NULL) count++;
  char **all = host_checked(calloc(count + 1, sizeof *all));
  for (size_t i = 0; i < count; i++) all[i] = host_copied(words[i]);
  return all;
}

void host_free_program (program *p) {
  free(p->program);
  free_words(p->args);
  free_words(p->env);
  free_request(p->becomes);
  free(p->fds);
  free(p->passed);
  free(p->policies);
  for (int i = 0; i < 3; i++) free(p->rooms[i].data);
  for (int i = 0; i < 2; i++) if (p->wake[i] >= 0) close(p->wake[i]);
  if (p->pipe_writer >= 0) close(p->pipe_writer);
  if (p->signals >= 0) close(p->signals);
  free(p);
}

program *host_new_program (cosmic_host *host, int pid, int group) {
  program *p = host_checked(calloc(1, sizeof *p));
  p->host = host;
  p->pid = pid;
  p->group = group;
  p->making = p->pipe_writer = p->signals = -1;
  if (host_pipe(p->wake) == 0) return p;
  p->wake[0] = p->wake[1] = -1;
  host_free_program(p);
  return NULL;
}

static void hold_root (program *p) {
  size_t highest = 2;
  for (size_t i = 0; i < p->room; i++) if (p->passed[i] && i > highest) highest = i;
  p->root = (int)highest + 1;
  struct open *root = host_opened(IS_FOLDER, -1, false);
  root->path = host_copied("/");
  host_put(p, (size_t)p->root, root);
}

/* Closes what the program had open, and says how it ended. */
static void over (program *p, struct process *one, int code, int signal) {
  cosmic_host *host = p->host;
  for (uint32_t fd = 0; fd < p->room; fd++) host_release(p, fd, false);
  /* One it kept as it closed the file by another name of it (`chmod`). */
  host_unlock_all(host, p->pid);
  pthread_mutex_lock(&host->lock);
  one->ended = true;
  one->code = code;
  one->signal = signal;
  one->runs = NULL;
  for (size_t i = 0; i < one->exit_count; i++) close(one->exits[i]);
  one->exit_count = 0;
  for (struct process *other = host->processes, *next; other != NULL; other = next) {
    next = other->next;
    if (other->parent != one->pid) continue;
    if (other->runs != NULL && other->bound) host_stop(other->runs, KILLED);
    other->parent = 0;
    if (other->ended) host_forget_process(host, other);
  }
  if (one->parent == 0 && one->pid != 1) host_forget_process(host, one);
  pthread_mutex_unlock(&host->lock);
}

/* Runs the program to its end, in one program after another where it becomes
 * another (`exec`). */
static void *life (void *given) {
  program *p = given;
  cosmic_host *host = p->host;
  const wasm_rt_jmp_buf *outside = wasm_rt_get_unwind_target();
  sigset_t none;
  running = p;
  /* A write to a pipe that nobody reads is refused, and no more. */
  sigemptyset(&none);
  sigaddset(&none, SIGPIPE);
  pthread_sigmask(SIG_BLOCK, &none, NULL);
  int code = -1, signal = -1;
  for (;;) {
    int how = sigsetjmp(p->unwind, 0);
    if (how == 0) {
      if (atomic_load(&p->stopped)) host_leave(p, STOPS);
      wasm2c_core_instantiate(&p->core, p);
      if (p->image != NULL) {
        host_goes_on(p);
        p->code = -1;
      } else p->code = (int)w2c_core_cosmic_wasm_start(&p->core);
      while (p->code == -1) {
        parks(p);
        p->code = (int)w2c_core_cosmic_wasm_resume(&p->core);
      }
      host_leave(p, ENDS);
    }
    wasm_rt_set_unwind_target((wasm_rt_jmp_buf *)outside);
    pthread_mutex_lock(&host->lock);
    wasm2c_core_free(&p->core);
    memset(&p->core, 0, sizeof p->core);
    pthread_mutex_unlock(&host->lock);
    /* A signal may come between the call and this. */
    if (how == BECOMES && !atomic_load(&p->stopped)) {
      struct request *next = p->becomes;
      p->becomes = NULL;
      free(p->program);
      p->program = next->program;
      /* Another program can ask for them (`about`). */
      pthread_mutex_lock(&host->lock);
      free_words(p->args);
      free_words(p->env);
      p->args = next->args;
      p->env = next->env;
      if (p->confined != NULL) {
        p->confined->program = host_copied(p->program);
        p->policies = host_checked(realloc(p->policies, (p->policy_count + 2) * sizeof *p->policies));
        p->policies[p->policy_count++] = p->confined;
        p->confined = NULL;
      }
      pthread_mutex_unlock(&host->lock);
      free(next);
      /* As every descriptor of cosmic's is closed on exec, the standard
       * streams stay, what the process was given, and what `dup2` made. */
      for (uint32_t fd = 3; fd < p->room; fd++) if (!p->passed[fd]) host_release(p, fd, false);
      hold_root(p);
      continue;
    }
    if (how == ENDS) code = p->code;
    else signal = how == CRASHES ? CRASHED : atomic_load(&p->signal);
    if (how == CRASHES) dprintf(host->streams[2], "%s: crashed: %s\n", p->args[0] == NULL ? p->program : p->args[0], p->crash);
    break;
  }
  pthread_mutex_lock(&host->lock);
  struct process *one = process_of(host, p->pid);
  pthread_mutex_unlock(&host->lock);
  over(p, one, code, signal);
  host_free_program(p);
  pthread_mutex_lock(&host->lock);
  host->running--;
  pthread_cond_broadcast(&host->less);
  pthread_mutex_unlock(&host->lock);
  return NULL;
}

/* Starts the thread of `p`. Returns errno's number if the system gives none.
 * The caller has the lock. */
static int runs (program *p) {
  pthread_attr_t attributes;
  pthread_t thread;
  pthread_attr_init(&attributes);
  pthread_attr_setstacksize(&attributes, STACK_SIZE);
  pthread_attr_setdetachstate(&attributes, PTHREAD_CREATE_DETACHED);
  int number = pthread_create(&thread, &attributes, life, p);
  if (number == 0) p->host->running++;
  pthread_attr_destroy(&attributes);
  return number;
}

/* Starts `p`, whose line of the table is `one`. Returns errno's number,
 * having taken the line out again, if the system gives no thread. */
static int start (program *p, struct process *one) {
  cosmic_host *host = p->host;
  pthread_mutex_lock(&host->lock);
  one->runs = p;
  one->next = host->processes;
  host->processes = one;
  int number = runs(p);
  if (number != 0) host_forget_process(host, one);
  pthread_mutex_unlock(&host->lock);
  return number;
}

/* Sends `signal` to a program that runs. The caller has the lock. */
static void send_signal (program *p, int signal) {
  if (p->signals >= 0 && (signal == 1 || signal == 2 || signal == 15)) {
    char byte = (char)signal;
    atomic_store(&p->stamp, (atomic_load(&p->stamp) / STAMP_UNIT + 1) * STAMP_UNIT + signal);
    (void)!write(p->signals, &byte, 1);
    host_wake(p);
  } else host_stop(p, signal);
}

/* Reads the `length` bytes in which core/wasm/process.c asks to run a program:
 * the path, the directory it is asked from, that of the program, its
 * descriptors, the count of its words, and then these and its environment. */
static uint32_t read_request (program *p, const char *bytes, size_t length, struct request **out) {
  const char *fields[5], *at = bytes, *end = bytes + length;
  for (int i = 0; i < 5; i++) {
    const char *stop = at < end ? memchr(at, '\0', (size_t)(end - at)) : NULL;
    if (stop == NULL) return W_INVAL;
    fields[i] = at;
    at = stop + 1;
  }
  struct place here, found;
  size_t words = strtoul(fields[4], NULL, 10), rest = 0;
  pthread_rwlock_rdlock(&p->host->files);
  uint32_t number = host_follow(p, fields[1], fields[2], strlen(fields[2]), true, &here);
  if (number == 0 && !here.exists) number = W_NOENT;
  if (number == 0) number = host_follow(p, here.path, fields[0], strlen(fields[0]), true, &found);
  if (number == 0 && !found.exists) number = W_NOENT;
  if (number == 0 && !S_ISDIR(here.st.st_mode)) number = W_NOTDIR;
  /* The program that runs may start itself, whatever mode its file has. */
  bool own = number == 0 && strcmp(p->program, found.path) == 0;
  if (number == 0 && (!host_obeys(p, found.path, GIVES_R | GIVES_X, false) || !S_ISREG(found.st.st_mode) ||
                      (!own && !(found.st.st_mode & 0111)))) number = W_ACCES;
  char head[16] = "";
  int fd = number == 0 ? open(found.real, O_RDONLY | O_CLOEXEC | O_NOFOLLOW) : -1;
  if (number == 0 && fd < 0) number = host_errno(errno);
  pthread_rwlock_unlock(&p->host->files);
  if (number != 0) return number;
  ssize_t got = read(fd, head, sizeof head);
  close(fd);
  if (got != sizeof head || memcmp(head, "SQLite format 3", 16) != 0) return W_NOEXEC;
  for (const char *one = at; one < end; one++) rest += *one == '\0';
  if (words == 0 || words > rest || (length > 0 && end[-1] != '\0')) return W_INVAL;

  struct request *request = host_checked(calloc(1, sizeof *request));
  request->program = host_copied(found.path);
  for (const char *pair = fields[3]; *pair != '\0' && request->pair_count < 256;) {
    char *after;
    long child = strtol(pair, &after, 10), ours = *after == '=' ? strtol(after + 1, &after, 10) : -1;
    if (child < 0 || child > 255 || ours < 0 || ours > DESCRIPTOR_MOST) break;
    request->pairs[request->pair_count][0] = (int)child;
    request->pairs[request->pair_count++][1] = (int)ours;
    pair = *after == ',' ? after + 1 : after;
  }
  request->args = host_checked(calloc(words + 3, sizeof(char *)));
  request->env = host_checked(calloc(rest - words + 2, sizeof(char *)));
  size_t args = 0, env = 0;
  for (size_t i = 0; i < rest; i++, at += strlen(at) + 1) {
    if (i >= words) {
      if (strncmp(at, "PWD=", 4) != 0) request->env[env++] = host_copied(at);
      continue;
    }
    request->args[args++] = host_copied(at);
    if (i > 0) continue;
    request->args[args++] = host_copied("--database");
    request->args[args++] = host_copied(found.path);
  }
  char *directory = request->env[env] = host_checked(malloc(strlen(here.path) + 5));
  strcpy(directory, "PWD=");
  strcat(directory, here.path);
  *out = request;
  return 0;
}

/* Starts what `request` says as a child, held to `policy` too where one is
 * given, and gives its number. */
static uint32_t spawn (program *p, struct request *request, bool grouped, bool bound, struct policy *policy, int *pid) {
  cosmic_host *host = p->host;
  int given[256];
  for (int i = 0; i < 256; i++) given[i] = i < 3 ? i : -1;
  for (int i = 0; i < request->pair_count; i++) given[request->pairs[i][0]] = request->pairs[i][1];
  for (int i = 0; i < 256; i++) if (given[i] >= 0 && host_named(p, (uint32_t)given[i]) == NULL) return W_BADF;
  pthread_mutex_lock(&host->lock);
  *pid = host->next++;
  pthread_mutex_unlock(&host->lock);
  program *child = host_new_program(host, *pid, grouped ? *pid : p->group);
  if (child == NULL) return host_errno(errno);
  child->program = request->program;
  child->args = request->args;
  child->env = request->env;
  request->program = NULL;
  request->args = request->env = NULL;
  child->policy_count = p->policy_count + (policy != NULL);
  child->policies = host_checked(calloc(child->policy_count + 1, sizeof(struct policy *)));
  if (p->policy_count > 0) memcpy(child->policies, p->policies, p->policy_count * sizeof(struct policy *));
  if (policy != NULL) child->policies[p->policy_count] = policy;
  for (int i = 0; i < 256; i++) {
    if (given[i] < 0) continue;
    host_put(child, (size_t)i, host_named(p, (uint32_t)given[i]));
    child->passed[i] = i > 2;
  }
  hold_root(child);
  struct process *one = host_checked(calloc(1, sizeof *one));
  *one = (struct process){ .pid = *pid, .group = child->group, .parent = p->pid, .bound = bound, .signal = -1 };
  int number = start(child, one);
  if (number == 0) return 0;
  for (uint32_t fd = 0; fd < child->room; fd++) host_release(child, fd, true);
  host_free_program(child);
  return host_errno(number);
}

/* Has the paths of `policy` in the letters of the names that the files have:
 * a system may find a file by others too. */
static void in_true_names (program *p, struct granted *list, size_t count) {
#if defined(__APPLE__)
  pthread_rwlock_rdlock(&p->host->files);
  for (size_t i = 0; i < count; i++) {
    struct place found;
    if (host_follow(p, "/", list[i].path, strlen(list[i].path), false, &found) != 0 || !found.exists) continue;
    free(list[i].path);
    list[i].path = host_copied(found.path);
  }
  pthread_rwlock_unlock(&p->host->files);
#else
  (void)p;
  (void)list;
  (void)count;
#endif
}

/* Frees `policy`, which holds no program; NULL is none. */
static void forgets (cosmic_host *host, struct policy *policy) {
  if (policy == NULL) return;
  pthread_mutex_lock(&host->lock);
  struct policy **at = &host->policies;
  while (*at != policy) at = &(*at)->next;
  *at = policy->next;
  pthread_mutex_unlock(&host->lock);
  host_policy_free(policy);
}

/* Reads a policy for a program that `p` starts or becomes. */
static uint32_t holds (program *p, const char *text, size_t length, struct policy **out) {
  struct policy *policy = host_policy_read(text, length);
  if (policy == NULL) return W_INVAL;
  pthread_mutex_lock(&p->host->lock);
  policy->next = p->host->policies;
  p->host->policies = policy;
  pthread_mutex_unlock(&p->host->lock);
  in_true_names(p, policy->paths, policy->path_count);
  in_true_names(p, policy->caps, policy->cap_count);
  *out = policy;
  return 0;
}

/* Does what a file was asked for that takes a request (`spawn`, `hold`,
 * `exec`, `confine`, `watch-add`), once its answer is read, and puts that in place of
 * the request. It does not return for a program that becomes another. */
uint32_t host_asked (program *p, struct open *open) {
  pthread_mutex_lock(&open->turn);
  bool answered = open->asked;
  char *bytes = open->text;
  size_t length = open->length;
  uint32_t number = 0;
  char answer[32] = "";
  int one = 0, two = 0, pid = 0;
  if (!answered) {
    open->asked = true;
    open->text = NULL;
    open->length = open->at = 0;
  }
  pthread_mutex_unlock(&open->turn);
  if (answered) return 0;
  const char *colon = strchr(open->asks, ':');
  if (colon != NULL) sscanf(colon, ":%d:%d", &one, &two);
  if (strncmp(open->asks, "watch-add", 9) == 0) {
    struct open *watcher = host_named(p, (uint32_t)one);
    bytes = host_checked(realloc(bytes, length + 1));
    bytes[length] = '\0';
    number = watcher == NULL || watcher->is != IS_WATCHER ? W_INVAL : host_watch_add(p, watcher, bytes, two == 1, answer, sizeof answer);
  } else if (strcmp(open->asks, "confine") == 0) {
    /* No text takes the one that was given before. */
    forgets(p->host, p->confined);
    p->confined = NULL;
    if (length > 0) number = holds(p, bytes, length, &p->confined);
  } else {
    struct request *request = NULL;
    struct policy *policy = NULL;
    const char *from = bytes;
    size_t left = length;
    if (strncmp(open->asks, "hold", 4) == 0) {
      const char *end = length > 0 ? memchr(bytes, '\0', length) : NULL;
      number = end == NULL ? W_INVAL : holds(p, bytes, (size_t)(end - bytes), &policy);
      if (number == 0) {
        from = end + 1;
        left = length - (size_t)(from - bytes);
      }
    }
    if (number == 0) number = read_request(p, from, left, &request);
    if (number == 0 && strcmp(open->asks, "exec") == 0) {
      /* The program that asks goes on where a guard of it holds a signal. */
      int unread = 0;
      for (size_t i = 0; i < p->room && unread == 0; i++)
        if (p->fds[i] != NULL && p->fds[i]->is == IS_SIGNALS && kept(p->fds[i]) == 0) ioctl(p->fds[i]->fd, FIONREAD, &unread);
      else if (p->fds[i] != NULL && p->fds[i]->is == IS_SIGNALS) unread = 1;
      if (unread > 0) number = W_INTR;
      else {
        free(bytes);
        p->becomes = request;
        host_leave(p, BECOMES);
      }
    } else if (number == 0) {
      for (size_t i = 0; i < p->policy_count; i++) if (!p->policies[i]->fork) number = W_PERM;
      if (policy != NULL) policy->program = host_copied(request->program);
      if (number == 0) number = spawn(p, request, one == 1, two == 1, policy, &pid);
      snprintf(answer, sizeof answer, "%d", pid);
    }
    free_request(request);
  }
  free(bytes);
  if (number != 0) return number;
  pthread_mutex_lock(&open->turn);
  open->text = host_copied(answer);
  open->length = strlen(answer);
  pthread_mutex_unlock(&open->turn);
  return 0;
}

static struct open *says_number (long long number) {
  char text[32];
  int length = snprintf(text, sizeof text, "%lld", number);
  return says(text, (size_t)length);
}

static uint32_t says_status (program *p, int pid, struct open **out) {
  cosmic_host *host = p->host;
  char text[64] = "0 -1 -1";
  pthread_mutex_lock(&host->lock);
  struct process *one = child_of(host, NULL, p->pid, pid);
  bool any = one != NULL;
  while (one != NULL && !one->ended) one = child_of(host, one, p->pid, pid);
  if (one != NULL) {
    snprintf(text, sizeof text, "%d %d %d", one->pid, one->code, one->signal);
    host_forget_process(host, one);
  }
  pthread_mutex_unlock(&host->lock);
  if (!any) return W_CHILD;
  *out = says(text, strlen(text));
  return 0;
}

/* Opens what is ready to be read once the child `pid` has ended. */
static uint32_t watches_exit (program *p, int pid, struct open **out) {
  cosmic_host *host = p->host;
  int ends[2];
  if (host_pipe(ends) != 0) return host_errno(errno);
  pthread_mutex_lock(&host->lock);
  struct process *one = child_of(host, NULL, p->pid, pid);
  bool keeps = one != NULL && !one->ended;
  int ends_last = keeps ? one->pid : 0;
  if (keeps) {
    one->exits = host_checked(realloc(one->exits, (one->exit_count + 1) * sizeof *one->exits));
    one->exits[one->exit_count++] = ends[1];
  }
  bool found = one != NULL;
  pthread_mutex_unlock(&host->lock);
  if (!keeps) close(ends[1]);
  if (found) {
    *out = host_opened(IS_EXIT, ends[0], true);
    (*out)->pid = ends_last;
  } else close(ends[0]);
  return found ? 0 : W_SRCH;
}

/* Returns true if `p` may signal `one`. A held program may signal itself and
 * what it started. */
static bool may_signal (const program *p, const struct process *one) {
  if (one->runs == NULL) return p->policy_count == 0 || one->parent == p->pid;
  for (size_t i = 0; i < p->policy_count; i++)
    if (one->runs->policy_count <= i || one->runs->policies[i] != p->policies[i]) return false;
  return true;
}

static uint32_t kills (program *p, int pid, int signal) {
  cosmic_host *host = p->host;
  bool found = false, allowed = false;
  pthread_mutex_lock(&host->lock);
  for (struct process *one = host->processes; one != NULL; one = one->next) {
    if (pid > 0 ? one->pid != pid : one->group != -pid) continue;
    found = true;
    if (!may_signal(p, one)) continue;
    allowed = true;
    /* Those a program ignores unless it asks for them: SIGCHLD, SIGCONT,
     * SIGURG and SIGWINCH. */
    if (signal != 0 && signal != 17 && signal != 18 && signal != 23 && signal != 28 && one->runs != NULL) send_signal(one->runs, signal);
  }
  pthread_mutex_unlock(&host->lock);
  if (atomic_load(&p->stopped)) host_leave(p, STOPS);
  return !found ? W_SRCH : !allowed ? W_PERM : 0;
}

/* The numbers of the programs that this one may signal. */
static struct open *says_programs (program *p) {
  struct bytes text = {0};
  char number[16];
  pthread_mutex_lock(&p->host->lock);
  for (const struct process *one = p->host->processes; one != NULL; one = one->next)
    if (may_signal(p, one)) host_puts(&text, number, (size_t)snprintf(number, sizeof number, "%d ", one->pid));
  pthread_mutex_unlock(&p->host->lock);
  struct open *open = says(text.length == 0 ? "" : text.data, text.length);
  free(text.data);
  return open;
}

/* What the program `pid` is: its parent, its group, whether it has ended, how
 * many words it has, then these and its environment, with a zero after each. */
static uint32_t says_program (program *p, int pid, struct open **out) {
  struct bytes text = {0};
  char numbers[64];
  pthread_mutex_lock(&p->host->lock);
  const struct process *one = p->host->processes;
  while (one != NULL && one->pid != pid) one = one->next;
  if (one != NULL && !may_signal(p, one)) one = NULL;
  if (one != NULL) {
    char *none = NULL, **args = one->runs != NULL ? one->runs->args : &none, **env = one->runs != NULL ? one->runs->env : &none;
    int count = 0;
    while (args[count] != NULL) count++;
    host_puts(&text, numbers, (size_t)snprintf(numbers, sizeof numbers, "%d%c%d%c%d%c%d", one->parent, 0, one->group, 0, one->ended, 0, count) + 1);
    for (; *args != NULL; args++) host_puts(&text, *args, strlen(*args) + 1);
    for (; *env != NULL; env++) host_puts(&text, *env, strlen(*env) + 1);
  }
  pthread_mutex_unlock(&p->host->lock);
  if (one == NULL) return W_SRCH;
  *out = says(text.data, text.length);
  free(text.data);
  return 0;
}

/* Opens a file of /dev/process/, by which core/wasm/process.c asks for
 * processes. The host does what is asked when the file is opened, or, if the
 * program hands something over, when it reads the answer ([`host_asked`]). */
uint32_t host_process (program *p, const char *what, struct open **out) {
  cosmic_host *host = p->host;
  size_t named = strcspn(what, ":");
  const char *rest = what[named] == ':' ? what + named + 1 : "";
  char *after;
  long long first = strtoll(rest, &after, 10);
  bool number = after != rest;
#define IS(name) (named == sizeof name - 1 && memcmp(what, name, named) == 0)
  *out = NULL;
  if (IS("self")) *out = says_number(p->pid);
  else if (IS("making")) p->making = (int)(first & 07777);
  else if (IS("stamp")) *out = says_number(atomic_load(&p->stamp));
  else if (IS("parent")) {
    pthread_mutex_lock(&host->lock);
    int parent = process_of(host, p->pid)->parent;
    pthread_mutex_unlock(&host->lock);
    *out = says_number(parent);
  } else if (IS("program")) *out = says(p->program, strlen(p->program) + 1);
  else if (IS("core")) *out = says(cosmic_core_build_id, cosmic_core_build_id_length);
  else if (IS("children")) {
    size_t length = 0, room = 0;
    char *text = NULL;
    pthread_mutex_lock(&host->lock);
    for (struct process *one = NULL; (one = child_of(host, one, p->pid, -1)) != NULL;) {
      if (room < length + 16) text = host_checked(realloc(text, room = 2 * room + 64));
      length += (size_t)snprintf(text + length, room - length, length == 0 ? "%d" : " %d", one->pid);
    }
    pthread_mutex_unlock(&host->lock);
    *out = says(length == 0 ? "" : text, length);
    free(text);
  } else if (IS("chmod")) {
    struct open *open = host_named(p, (uint32_t)first);
    if (open == NULL) return W_BADF;
    long long mode = strtoll(*after == ':' ? after + 1 : after, &after, 10);
    pthread_rwlock_rdlock(&host->files);
    uint32_t trouble = host_chmod(p, open, (mode_t)(mode & 07777));
    pthread_rwlock_unlock(&host->files);
    if (trouble != 0) return trouble;
    /* One opened for this alone is closed here: a chmod(2) lets go of no
     * lock, as a close does. */
    if (strcmp(after, ":close") == 0) host_release(p, (uint32_t)first, true);
  } else if (IS("dup")) return (*out = host_named(p, (uint32_t)first)) == NULL ? W_BADF : 0;
  else if (IS("spawn") || IS("hold") || IS("exec") || IS("confine") || IS("watch-add")) {
    if (strlen(what) >= sizeof (*out)->asks) return W_INVAL;
    *out = host_opened(IS_ASKS, -1, true);
    strcpy((*out)->asks, what);
  } else if (IS("status")) return says_status(p, (int)first, out);
  else if (IS("exit")) return watches_exit(p, (int)first, out);
  else if (IS("list")) *out = says_programs(p);
  else if (IS("about")) return says_program(p, (int)first, out);
  else if (IS("kill")) {
    char *end;
    long long signal = *after == ':' ? strtoll(after + 1, &end, 10) : -1;
    if (!number || *after != ':' || end == after + 1 || signal < 0 || signal > 64) return W_INVAL;
    uint32_t trouble = kills(p, (int)first, (int)signal);
    if (trouble != 0) return trouble;
  } else if (IS("watch")) return host_watch_open(out);
  else if (IS("watch-remove")) {
    struct open *watcher = host_named(p, (uint32_t)first);
    if (watcher == NULL || watcher->is != IS_WATCHER) return W_INVAL;
    uint32_t trouble = host_watch_remove(watcher, *after == ':' ? strtoll(after + 1, NULL, 10) : 0);
    if (trouble != 0) return trouble;
  } else if (IS("signals")) {
    /* The signals that a guard of the program holds, while this is open: a
     * byte wakes who waits, and `stamp` says what came. */
    int ends[2];
    if (host_pipe(ends) != 0) return host_errno(errno);
    pthread_mutex_lock(&host->lock);
    if (p->signals >= 0) close(p->signals);
    p->signals = ends[1];
    p->signals_pair = atomic_fetch_add(&host->next_pair, 1);
    pthread_mutex_unlock(&host->lock);
    *out = host_opened(IS_SIGNALS, ends[0], true);
    (*out)->pair = p->signals_pair;
  } else if (IS("pipe")) {
    if (strcmp(rest, "writer") == 0) {
      if (p->pipe_writer < 0) return W_INVAL;
      *out = host_opened(IS_PIPE_WRITER, p->pipe_writer, true);
      (*out)->pair = p->pipe_pair;
      p->pipe_writer = -1;
      return 0;
    }
    int ends[2];
    if (host_pipe(ends) != 0) return host_errno(errno);
    if (p->pipe_writer >= 0) close(p->pipe_writer);
    p->pipe_writer = ends[1];
    p->pipe_pair = atomic_fetch_add(&host->next_pair, 1);
    *out = host_opened(IS_PIPE_READER, ends[0], true);
    (*out)->pair = p->pipe_pair;
  } else if (IS("lock") || IS("flock")) {
    struct open *open = host_named(p, (uint32_t)first);
    char kind = 0;
    long long start = 0, length = 0;
    if (open == NULL) return W_BADF;
    if (sscanf(after, ":%c:%lld:%lld", &kind, &start, &length) != 3 || strchr("rwuq", kind) == NULL) return W_INVAL;
    pthread_rwlock_rdlock(&host->files);
    uint32_t trouble = host_lock(p, open, kind, start, length, IS("flock"));
    pthread_rwlock_unlock(&host->files);
    if (trouble != 0) return trouble;
  } else return W_NOENT;
#undef IS
  if (*out == NULL) *out = says("", 0);
  return 0;
}

static bool mounted (cosmic_host *host, const char *at, const char *real) {
  /* A path that a program sees has no slash last, but `/` itself. */
  size_t length = strlen(at);
  while (length > 0 && at[length - 1] == '/') length--;
  char *whole = realpath(real, NULL);
  if (whole == NULL || at[0] != '/') {
    free(whole);
    return false;
  }
  host->mounts = host_checked(realloc(host->mounts, (host->mount_count + 1) * sizeof *host->mounts));
  host->mounts[host->mount_count++] = (struct mount){ host_checked(strndup(at, length)), whole, length };
  return true;
}

static int longer (const void *one, const void *two) {
  const struct mount *a = one, *b = two;
  return a->length < b->length ? 1 : a->length > b->length ? -1 : 0;
}

/* Makes the place of each mount in the one above it, where it is missing, so
 * that it is in the list of its directory. */
static void make_places (cosmic_host *host) {
  for (size_t i = 0; i < host->mount_count; i++) {
    struct mount *one = &host->mounts[i];
    char path[PATH_MOST], real[PATH_MOST];
    if (one->length == 0 || one->length >= sizeof path) continue;
    struct stat st;
    bool folder = stat(one->real, &st) == 0 && S_ISDIR(st.st_mode);
    for (size_t at = 1; at <= one->length; at++) {
      if (one->at[at] != '/' && one->at[at] != '\0') continue;
      memcpy(path, one->at, at);
      path[at] = '\0';
      /* The place itself, not what is mounted there. */
      size_t length = one->length;
      if (at == length) one->length = SIZE_MAX;
      host_real(host, path, real);
      one->length = length;
      if (lstat(real, &st) == 0) {
        if (at == length || S_ISDIR(st.st_mode)) continue;
        /* A link of a program would lead out of the mounts. */
        break;
      }
      if (at < length || folder) mkdir(real, 0755);
      else close(open(real, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0644));
    }
  }
}

cosmic_host *cosmic_host_new (const struct cosmic_host_options *options, const char **why) {
  cosmic_host *host = host_checked(calloc(1, sizeof *host));
  static pthread_once_t once = PTHREAD_ONCE_INIT;
  pthread_once(&once, wasm_rt_init);
  pthread_mutex_init(&host->lock, NULL);
  pthread_mutex_init(&host->locks_lock, NULL);
  pthread_rwlock_init(&host->files, NULL);
  pthread_cond_init(&host->less, NULL);
  host->next = 2;
  host->next_pair = 1;
  host->args = copied_words(options->args);
  host->env = copied_words(options->env);
  host->open_url = options->open_url;
  host->data = options->data;
  for (int i = 0; i < 3; i++) {
    host->streams[i] = options->streams[i];
    pthread_mutex_init(&host->turns[i], NULL);
  }
  /* A mount leads elsewhere in an app that was moved, and is the same one. */
  for (size_t i = 0; host->args[i] != NULL; i++) host_puts_text(&host->fits, host->args[i]);
  host_puts_text(&host->fits, NULL);
  for (size_t i = 0; i < options->mount_count; i++) host_puts_text(&host->fits, options->mounts[i].at);
  host_puts_text(&host->fits, NULL);
  for (size_t i = 0; i < options->policy_count; i++) host_puts_text(&host->fits, options->policies[i]);
  *why = NULL;
  if (host->args[0] == NULL || host->args[1] == NULL || host->args[2] == NULL || strcmp(host->args[1], "--database") != 0)
    *why = "the program's words are its name, --database and a path";
  bool root = false;
  for (size_t i = 0; i < options->mount_count; i++) {
    if (!mounted(host, options->mounts[i].at, options->mounts[i].real)) *why = "a mount leads to nothing, or its path is no absolute one";
    root = root || (options->mounts[i].at[0] == '/' && strspn(options->mounts[i].at, "/") == strlen(options->mounts[i].at));
  }
  if (root) {
    mounted(host, "/dev/null", "/dev/null");
    mounted(host, "/dev/zero", "/dev/zero");
  } else mounted(host, "/", "/");
  qsort(host->mounts, host->mount_count, sizeof *host->mounts, longer);
  make_places(host);
  host->given = host_checked(calloc(options->policy_count + 1, sizeof *host->given));
  for (size_t i = 0; i < options->policy_count; i++) {
    struct policy *policy = host_policy_read(options->policies[i], strlen(options->policies[i]));
    if (policy == NULL) {
      *why = "a policy is none that this host holds";
      continue;
    }
    policy->next = host->policies;
    host->policies = policy;
    host->given[host->given_count++] = policy;
  }
  if (*why == NULL) return host;
  cosmic_host_free(host);
  return NULL;
}

/* Opens the descriptor `i` of the first program, which leads to one of the
 * app's. */
struct open *host_stream_of (cosmic_host *host, int i) {
  int fd = fcntl(host->streams[i], F_DUPFD_CLOEXEC, 3);
#if defined(F_SETNOSIGPIPE)
  /* macOS sends the signal of a pipe that nobody reads to the whole process. */
  if (fd >= 0) fcntl(fd, F_SETNOSIGPIPE, 1);
#endif
  struct stat st;
  bool known = fd >= 0 && fstat(fd, &st) == 0;
  struct open *open = host_opened(known && S_ISREG(st.st_mode) ? IS_FILE : known && S_ISCHR(st.st_mode) ? IS_DEVICE : IS_STREAM, fd, false);
  open->stream = i + 1;
  open->app = &host->turns[i];
  if (known) {
    open->dev = st.st_dev;
    open->ino = st.st_ino;
  }
  return open;
}

/* Starts the first program. Returns false if the system gives no thread or no
 * descriptors for it. */
static bool begins (cosmic_host *host) {
  program *p = host_new_program(host, 1, 1);
  if (p == NULL) return false;
  p->args = copied_words((const char *const *)host->args);
  p->env = copied_words((const char *const *)host->env);
  p->policy_count = host->given_count;
  p->policies = host_checked(calloc(host->given_count + 1, sizeof(struct policy *)));
  memcpy(p->policies, host->given, host->given_count * sizeof(struct policy *));
  for (int i = 0; i < 3; i++) host_put(p, (size_t)i, host_stream_of(host, i));
  hold_root(p);
  struct place found;
  const char *name = host->args[2];
  p->program = host_copied(host_follow(p, "/", name, strlen(name), true, &found) == 0 ? found.path : name);
  for (size_t i = 0; i < host->given_count; i++) {
    in_true_names(p, host->given[i]->paths, host->given[i]->path_count);
    in_true_names(p, host->given[i]->caps, host->given[i]->cap_count);
    host->given[i]->program = host_copied(p->program);
  }
  struct process *one = host_checked(calloc(1, sizeof *one));
  *one = (struct process){ .pid = 1, .group = 1, .signal = -1 };
  if (start(p, one) == 0) return true;
  for (uint32_t fd = 0; fd < p->room; fd++) host_release(p, fd, true);
  host_free_program(p);
  return false;
}

struct cosmic_host_end cosmic_host_run (cosmic_host *host) {
  struct cosmic_host_end end = { -1, CRASHED };
  if (host->processes == NULL && !begins(host)) return end;
  if (host->image != NULL) host_writes_late(host);
  pthread_mutex_lock(&host->lock);
  for (struct process *other = host->processes; other != NULL; other = other->next)
    /* A system that gives no thread now runs nothing more. */
    if (other->runs != NULL && other->runs->image != NULL && runs(other->runs) != 0) abort();
  struct process *one = process_of(host, 1);
  while (!one->ended) pthread_cond_wait(&host->less, &host->lock);
  end = (struct cosmic_host_end){ one->code, one->signal };
  /* Each closes what it has open before the app may take its files away.
   * One that was starting another has that in the table by now or soon. */
  while (host->running > 0) {
    for (struct process *other = host->processes; other != NULL; other = other->next) if (other->runs != NULL) host_stop(other->runs, KILLED);
    pthread_cond_wait(&host->less, &host->lock);
  }
  while (host->processes != NULL) host_forget_process(host, host->processes);
  pthread_mutex_unlock(&host->lock);
  return end;
}

void cosmic_host_signal (cosmic_host *host, int signal) {
  pthread_mutex_lock(&host->lock);
  struct process *one = process_of(host, 1);
  if (one != NULL && one->runs != NULL) send_signal(one->runs, signal);
  pthread_mutex_unlock(&host->lock);
}

void cosmic_host_grant (cosmic_host *host, size_t index, const char *target) {
  pthread_mutex_lock(&host->lock);
  if (index < host->given_count) host_policy_grant(host->given[index], target);
  pthread_mutex_unlock(&host->lock);
}

void cosmic_host_free (cosmic_host *host) {
  pthread_mutex_lock(&host->lock);
  while (host->asks > 0) pthread_cond_wait(&host->less, &host->lock);
  pthread_mutex_unlock(&host->lock);
  host_forget_late(host);
  host_forget_image(host);
  free(host->fits.data);
  while (host->policies != NULL) {
    struct policy *next = host->policies->next;
    host_policy_free(host->policies);
    host->policies = next;
  }
  for (size_t i = 0; i < host->mount_count; i++) {
    free(host->mounts[i].at);
    free(host->mounts[i].real);
  }
  free(host->mounts);
  free(host->given);
  free_words(host->args);
  free_words(host->env);
  pthread_cond_destroy(&host->less);
  pthread_rwlock_destroy(&host->files);
  for (int i = 0; i < 3; i++) pthread_mutex_destroy(&host->turns[i]);
  pthread_mutex_destroy(&host->locks_lock);
  pthread_mutex_destroy(&host->lock);
  free(host);
}
