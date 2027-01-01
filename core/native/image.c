/* The image of a machine of the native host: what [`cosmic_host_save`] of host.h
 * writes and [`cosmic_host_resume`] takes back, as `Host.save` of core/wasm/
 * host.mjs does for a page. A program that waits has nothing on the stack, so
 * its memory in wasm and one global of the core are all of it. The host adds
 * what it holds for the programs. An image is of one build of the core on one
 * device, so numbers are as this machine has them.
 *
 * The file begins with MAGIC, a salt and the size of what the host holds. That
 * follows, sealed by the app's key (seal.c) as the piece 0, and then each page
 * of the programs' memory, as a piece of its own. */

#include "inside.h"

#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/uio.h>
#include <time.h>
#include <unistd.h>

#define MAGIC "cosmic host image 2"
#define PAGE WASM_DEFAULT_PAGE_SIZE
#define SEALED_PAGE (PAGE + SEAL_TAG)
/* What comes before the first piece. */
#define FRONT (sizeof MAGIC + SEAL_SALT + sizeof(uint64_t))
/* How long a program may compute after the last other one came to a wait. */
#define SAVE_MS 500
/* How long a memory can be: 4 GB. */
#define WASM_PAGES_MOST 65536

void host_puts (struct bytes *to, const void *data, size_t size) {
  if (to->room - to->length < size) {
    to->room = 2 * to->room + size;
    to->data = host_checked(realloc(to->data, to->room));
  }
  if (size > 0) memcpy(to->data + to->length, data, size);
  to->length += size;
}

void host_puts_number (struct bytes *to, int64_t number) { host_puts(to, &number, sizeof number); }

static void puts_bytes (struct bytes *to, const void *data, size_t size) {
  host_puts_number(to, (int64_t)size);
  host_puts(to, data, size);
}

/* Writes `text`, which may be NULL. */
void host_puts_text (struct bytes *to, const char *text) {
  if (text == NULL) host_puts_number(to, -1);
  else puts_bytes(to, text, strlen(text) + 1);
}

/* Returns the next `size` bytes, or NULL, with `cut` set, if fewer are left. */
static const char *takes (struct bytes *from, size_t size) {
  if (from->cut || size > from->length - from->at) {
    from->cut = true;
    return NULL;
  }
  from->at += size;
  return from->data + from->at - size;
}

int64_t host_takes_number (struct bytes *from) {
  int64_t number = 0;
  const char *at = takes(from, sizeof number);
  if (at != NULL) memcpy(&number, at, sizeof number);
  return number;
}

static const char *takes_bytes (struct bytes *from, size_t *size) {
  int64_t length = host_takes_number(from);
  *size = 0;
  if (length < 0) return NULL;
  const char *at = takes(from, (size_t)length);
  if (at != NULL) *size = (size_t)length;
  return at;
}

const char *host_takes_text (struct bytes *from) {
  size_t size;
  const char *at = takes_bytes(from, &size);
  if (at != NULL && (size == 0 || at[size - 1] != '\0')) from->cut = true;
  return from->cut ? NULL : at;
}

static void puts_words (struct bytes *to, char *const *words) {
  for (size_t i = 0; words[i] != NULL; i++) host_puts_text(to, words[i]);
  host_puts_text(to, NULL);
}

static char **takes_words (struct bytes *from) {
  size_t count = 0;
  char **words = host_checked(calloc(1, sizeof *words));
  for (const char *one; (one = host_takes_text(from)) != NULL; count++) {
    words = host_checked(realloc(words, (count + 2) * sizeof *words));
    words[count] = host_copied(one);
    words[count + 1] = NULL;
  }
  return words;
}

/* Adds what can be read of `fd` now, `most` bytes at most. Sets `*ended` if
 * the other end was closed. */
static void unread (struct bytes *to, int fd, size_t most, bool *ended) {
  char room[65536];
  while (fd >= 0 && most > 0) {
    struct pollfd one = { .fd = fd, .events = POLLIN };
    if (poll(&one, 1, 0) != 1) return;
    struct iovec part = { room, most < sizeof room ? most : sizeof room };
    ssize_t got = readv(fd, &part, 1);
    if (got < 0 && errno == EINTR) continue;
    if (got == 0) *ended = true;
    if (got <= 0) return;
    host_puts(to, room, (size_t)got);
    most -= (size_t)got;
  }
}

/* The save: what is open, each once. */
struct saved {
  cosmic_host *host;
  struct open **opens;
  size_t count;
  struct bytes out;
  bool lost;
};

static void counts (struct saved *all, struct open *open) {
  if (open == NULL || open->number > 0) return;
  all->opens = host_checked(realloc(all->opens, (all->count + 1) * sizeof *all->opens));
  all->opens[all->count++] = open;
  open->number = (int)all->count;
}

static bool same_file (const char *real, const struct stat *st) {
  struct stat there;
  return lstat(real, &there) == 0 && there.st_dev == st->st_dev && there.st_ino == st->st_ino;
}

/* Finds the path by which programs reach the file of `open` now, since another
 * program may have moved it. Returns false if there is none. */
static bool finds (const cosmic_host *host, const struct open *open, const struct stat *st, char path[PATH_MOST]) {
  char real[PATH_MOST], name[PATH_MOST];
  strcpy(path, open->path);
  if (same_file(host_real(host, path, real), st)) return true;
#if defined(__linux__)
  char at[40];
  snprintf(at, sizeof at, "/proc/self/fd/%d", open->fd);
  ssize_t length = readlink(at, name, sizeof name - 1);
  if (length < 0) return false;
  name[length] = '\0';
#else
  if (fcntl(open->fd, F_GETPATH, name) != 0) return false;
#endif
  for (size_t i = 0; i < host->mount_count; i++) {
    const struct mount *one = &host->mounts[i];
    size_t above = strcmp(one->real, "/") == 0 ? 0 : strlen(one->real);
    if (strncmp(name, one->real, above) != 0 || (name[above] != '/' && name[above] != '\0')) continue;
    if (snprintf(path, PATH_MOST, "%s%s", one->at, name + above) >= PATH_MOST) continue;
    if (same_file(host_real(host, path, real), st)) return true;
  }
  return false;
}

static int64_t changed (const struct stat *st) {
#if defined(__APPLE__)
  return (int64_t)st->st_mtimespec.tv_sec * 1000000000 + st->st_mtimespec.tv_nsec;
#else
  return (int64_t)st->st_mtim.tv_sec * 1000000000 + st->st_mtim.tv_nsec;
#endif
}

/* Writes where a file is and what it must be then, or, if it has no name any
 * more, its contents. */
static void puts_file (struct saved *all, const struct open *open) {
  struct bytes *out = &all->out;
  struct stat st = {0};
  char path[PATH_MOST];
  if (open->fd < 0 || fstat(open->fd, &st) != 0) {
    all->lost = true;
    return;
  }
  bool named = st.st_nlink > 0;
  if (named && !finds(all->host, open, &st, path)) all->lost = true;
  host_puts_text(out, named ? path : NULL);
  host_puts_number(out, lseek(open->fd, 0, SEEK_CUR));
  host_puts_number(out, (int64_t)st.st_dev);
  host_puts_number(out, (int64_t)st.st_ino);
  host_puts_number(out, st.st_size);
  host_puts_number(out, changed(&st));
  if (named) return;
  struct bytes held = {0};
  char room[65536];
  /* It may be open to be written alone, but then no program reads it again. */
  for (ssize_t got; (got = pread(open->fd, room, sizeof room, (off_t)held.length)) > 0;) host_puts(&held, room, (size_t)got);
  puts_bytes(out, held.data, held.length);
  free(held.data);
}

static const struct listener *listener_of (const cosmic_host *host, int port) {
  const struct listener *one = host->ports;
  while (one->port != port) one = one->next;
  return one;
}

/* Writes which of the host's policies hold something. */
static void puts_held (const cosmic_host *host, struct bytes *out, struct policy *const *policies, size_t count) {
  host_puts_number(out, (int64_t)count);
  for (size_t i = 0; i < count; i++) {
    int64_t number = 0;
    for (const struct policy *one = host->policies; one != policies[i]; one = one->next) number++;
    host_puts_number(out, number);
  }
}

static void puts_open (struct saved *all, struct open *open) {
  cosmic_host *host = all->host;
  struct bytes *out = &all->out, held = {0};
  bool ended = false;
  int number = 0;
  if (open->text != NULL) host_puts(&held, open->text + open->at, open->length - open->at);
  if (open->stream > 0) {
    /* What the app wrote before the save: it may write more without end. */
    if (open->is != IS_FILE && ioctl(open->fd, FIONREAD, &number) == 0 && number > 0) unread(&held, open->fd, (size_t)number, &ended);
  } else if (open->is == IS_PIPE_READER || open->is == IS_SOCKET || open->is == IS_SIGNALS || open->is == IS_STREAM) unread(&held, open->fd, SIZE_MAX, &ended);
  if (open->is == IS_PIPE_READER)
    for (const struct late *late = host->late; late != NULL; late = late->next)
      if (late->open->pair == open->pair) host_puts(&held, late->bytes.data, late->bytes.length);
  int failed = atomic_load(&open->failed);
  /* What leads out of the host is lost, unless all of it came already. */
  if (open->is == IS_SOCKET && open->pair == 0 && failed == 0 && !ended) failed = W_CONNRESET;
  host_puts_number(out, open->is);
  host_puts_number(out, atomic_load(&open->flags));
  host_puts_number(out, (int64_t)open->rights);
  host_puts_number(out, open->by);
  host_puts_number(out, open->stream);
  host_puts_number(out, open->pair);
  host_puts_number(out, open->port);
  host_puts_number(out, open->pid);
  host_puts_number(out, failed);
  host_puts_number(out, open->locked);
  host_puts_number(out, open->asked);
  host_puts_number(out, open->fd >= 0);
  host_puts_text(out, open->path);
  host_puts_text(out, open->asks);
  puts_bytes(out, held.data, held.length);
  free(held.data);
  if (open->is == IS_FILE && open->stream == 0) puts_file(all, open);
  else if (open->is == IS_FOLDER) {
    host_puts_number(out, (int64_t)open->dev);
    host_puts_number(out, (int64_t)open->ino);
  } else if (open->is == IS_WATCHER) host_watch_save(open, out);
  else if (open->is == IS_LISTENER) {
    const struct listener *one = listener_of(host, open->port);
    host_puts_number(out, (int64_t)one->most);
    puts_held(host, out, one->policies, one->policy_count);
    host_puts_number(out, (int64_t)one->count);
    for (size_t i = 0; i < one->count; i++) {
      struct bytes sent = {0};
      unread(&sent, one->waiting[i].fd, SIZE_MAX, &ended);
      host_puts_number(out, one->waiting[i].pair);
      puts_bytes(out, sent.data, sent.length);
      free(sent.data);
    }
  }
}

static void puts_granted (struct bytes *out, const struct granted *list, size_t count) {
  host_puts_number(out, (int64_t)count);
  for (size_t i = 0; i < count; i++) {
    host_puts_text(out, list[i].path);
    host_puts_number(out, list[i].letters);
  }
}

static void puts_policies (cosmic_host *host, struct bytes *out) {
  int64_t count = 0;
  for (const struct policy *one = host->policies; one != NULL; one = one->next) count++;
  host_puts_number(out, count);
  for (const struct policy *one = host->policies; one != NULL; one = one->next) {
    size_t given = 0;
    while (given < host->given_count && host->given[given] != one) given++;
    host_puts_number(out, given < host->given_count ? (int64_t)given : -1);
    puts_granted(out, one->paths, one->path_count);
    puts_granted(out, one->caps, one->cap_count);
    host_puts_number(out, one->fork);
    host_puts_number(out, one->fattr);
    host_puts_text(out, one->program);
    for (size_t i = 0; i < one->connect_count; i++) host_puts_text(out, one->connect[i]);
    host_puts_text(out, NULL);
    host_puts_number(out, one->rooted);
    for (size_t i = 0; i < one->mount_count; i++) host_puts_text(out, one->mounts[i]);
    host_puts_text(out, NULL);
  }
}

/* Returns true if the page at `at` holds only zeros. */
static bool empty (const uint8_t *at) { return at[0] == 0 && memcmp(at, at + 1, PAGE - 1) == 0; }

/* Writes the program but for the pages of its memory, which come at the end
 * of the image, `*pages` of them before its own. */
static void puts_program (cosmic_host *host, struct bytes *out, const program *p, int64_t *pages) {
  host_puts_text(out, p->program);
  puts_words(out, p->args);
  puts_words(out, p->env);
  host_puts_number(out, p->root);
  host_puts_number(out, p->making);
  host_puts_number(out, atomic_load(&p->stamp));
  host_puts_number(out, p->signals < 0 ? 0 : p->signals_pair);
  puts_held(host, out, p->policies, p->policy_count);
  int64_t count = 0;
  for (size_t fd = 0; fd < p->room; fd++) count += p->fds[fd] != NULL;
  host_puts_number(out, count);
  for (size_t fd = 0; fd < p->room; fd++) {
    if (p->fds[fd] == NULL) continue;
    host_puts_number(out, (int64_t)fd);
    host_puts_number(out, p->fds[fd]->number);
    host_puts_number(out, p->passed[fd]);
  }
  const uint8_t *data = p->core.w2c_memory.data;
  int64_t held = 0;
  for (size_t at = 0; at < p->length; at += PAGE) held += !empty(data + at);
  host_puts_number(out, p->core.w2c_g0);
  host_puts_number(out, (int64_t)p->length);
  host_puts_number(out, *pages);
  host_puts_number(out, held);
  for (size_t at = 0; at < p->length; at += PAGE) if (!empty(data + at)) host_puts_number(out, (int64_t)at);
  *pages += held;
}

static bool writes_all (int fd, const void *data, size_t size) {
  for (const char *at = data; size > 0;) {
    ssize_t got = write(fd, at, size);
    if (got < 0 && errno == EINTR) continue;
    if (got <= 0) return false;
    at += got;
    size -= (size_t)got;
  }
  return true;
}

/* Writes the machine, whose programs stand still. The caller has the lock. */
static bool writes_image (cosmic_host *host, const char *file, const uint8_t key[SEAL_KEY]) {
  struct saved all = { .host = host };
  struct bytes *out = &all.out, head = {0};
  int64_t pages = 0, count = 0;
  for (const struct process *one = host->processes; one != NULL; one = one->next) {
    count++;
    for (size_t fd = 0; one->runs != NULL && fd < one->runs->room; fd++) counts(&all, one->runs->fds[fd]);
  }
  int64_t lates = 0;
  for (const struct late *late = host->late; late != NULL; late = late->next) {
    counts(&all, late->open);
    lates += late->open->is != IS_PIPE_WRITER;
  }
  host_puts_number(out, host->next);
  host_puts_number(out, atomic_load(&host->next_pair));
  host_puts_number(out, host_now(1) + host->ahead);
  puts_policies(host, out);
  host_puts_number(out, (int64_t)all.count);
  for (size_t i = 0; i < all.count; i++) puts_open(&all, all.opens[i]);
  host_save_locks(host, out);
  host_puts_number(out, lates);
  for (const struct late *late = host->late; late != NULL; late = late->next) {
    /* What went to a pipe is with what the pipe holds. */
    if (late->open->is == IS_PIPE_WRITER) continue;
    host_puts_number(out, late->open->number);
    puts_bytes(out, late->bytes.data, late->bytes.length);
  }
  host_puts_number(out, count);
  for (const struct process *one = host->processes; one != NULL; one = one->next) {
    host_puts_number(out, one->pid);
    host_puts_number(out, one->group);
    host_puts_number(out, one->parent);
    host_puts_number(out, one->bound);
    host_puts_number(out, one->ended);
    host_puts_number(out, one->code);
    host_puts_number(out, one->signal);
    host_puts_number(out, one->runs != NULL);
    if (one->runs != NULL) puts_program(host, out, one->runs, &pages);
  }
  puts_bytes(&head, cosmic_core_build_id, cosmic_core_build_id_length);
  puts_bytes(&head, host->fits.data, host->fits.length);
  host_puts_number(&head, pages);
  host_puts(&head, out->data, out->length);

  uint8_t front[FRONT] = MAGIC, *salt = front + sizeof MAGIC, own[SEAL_KEY];
  uint64_t size = head.length, number = 0;
  host_random(salt, SEAL_SALT);
  memcpy(salt + SEAL_SALT, &size, sizeof size);
  uint8_t *piece = host_checked(malloc((head.length > PAGE ? head.length : PAGE) + SEAL_TAG));
  char beside[PATH_MOST];
  bool done = !all.lost && snprintf(beside, sizeof beside, "%s.new", file) < (int)sizeof beside;
  int fd = done ? open(beside, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600) : -1;
  host_seal_key(own, key, salt);
  host_seal(own, number, piece, head.data, head.length);
  done = fd >= 0 && writes_all(fd, front, sizeof front) && writes_all(fd, piece, head.length + SEAL_TAG);
  for (const struct process *one = host->processes; one != NULL; one = one->next) {
    if (one->runs == NULL) continue;
    const uint8_t *data = one->runs->core.w2c_memory.data;
    for (size_t at = 0; done && at < one->runs->length; at += PAGE) {
      if (empty(data + at)) continue;
      host_seal(own, ++number, piece, data + at, PAGE);
      done = writes_all(fd, piece, SEALED_PAGE);
    }
  }
  done = done && fsync(fd) == 0;
  if (fd >= 0) close(fd);
  done = done && rename(beside, file) == 0;
  if (fd >= 0 && !done) unlink(beside);
  free(all.opens);
  free(out->data);
  free(head.data);
  free(piece);
  return done;
}

/* Counts the programs that do not stand still. */
static int moves (const cosmic_host *host) {
  int count = host->running;
  for (const struct process *one = host->processes; one != NULL; one = one->next) count -= one->runs != NULL && one->runs->still;
  return count;
}

bool cosmic_host_save (cosmic_host *host, const char *file, const unsigned char key[32]) {
  pthread_mutex_lock(&host->lock);
  if (host->running == 0 || atomic_load(&host->saving)) {
    pthread_mutex_unlock(&host->lock);
    return false;
  }
  atomic_store(&host->saving, true);
  for (struct process *one = host->processes; one != NULL; one = one->next) if (one->runs != NULL) host_wake(one->runs);
  for (int before; (before = moves(host)) > 0;) {
    struct timespec until;
    clock_gettime(CLOCK_REALTIME, &until);
    int64_t end = until.tv_nsec + (int64_t)SAVE_MS * 1000000;
    until.tv_sec += end / 1000000000;
    until.tv_nsec = end % 1000000000;
    int late = 0;
    while (late == 0 && moves(host) == before) late = pthread_cond_timedwait(&host->less, &host->lock, &until);
    if (moves(host) == before)
      for (struct process *one = host->processes; one != NULL; one = one->next) if (one->runs != NULL && !one->runs->still && one->runs->image == NULL) host_stop(one->runs, KILLED);
  }
  const struct process *first = host->processes;
  while (first != NULL && first->pid != 1) first = first->next;
  bool done = first != NULL && first->runs != NULL && writes_image(host, file, key);
  for (struct process *one = host->processes; one != NULL; one = one->next) if (one->runs != NULL) host_stop(one->runs, KILLED);
  pthread_mutex_unlock(&host->lock);
  return done;
}

/* The two ends that a number of `pair` of an open file names. */
struct ends {
  int pair;
  /* Both, and those of them that nothing has taken. */
  int both[2], fds[2];
};

/* What goes on from an image. */
struct resumed {
  cosmic_host *host;
  struct bytes in;
  struct open **opens;
  /* The file that each was open of, and its name while it has none. */
  struct was { int64_t dev, ino; char *name; } *was;
  size_t count;
  /* How many pages of memory the image has. */
  size_t pages;
  struct ends *ends;
  size_t pairs;
  /* Each policy as the image has it, and the one that programs are held to. */
  struct policy **told, **held;
  size_t policies;
  const char *why;
};

static void refuses (struct resumed *all, const char *why) { if (all->why == NULL) all->why = why; }

/* Reads how many of something follow, each of which takes some bytes. */
static size_t takes_count (struct bytes *from) {
  int64_t count = host_takes_number(from);
  if (count < 0 || (size_t)count > from->length - from->at) from->cut = true;
  return from->cut ? 0 : (size_t)count;
}

/* Takes the end `side` of a pipe or a connection within the host, or the one
 * that is left for a `side` below 0. */
static int takes_end (struct resumed *all, int pair, bool pipe, int side) {
  struct ends *one = NULL;
  for (size_t i = 0; i < all->pairs; i++) if (all->ends[i].pair == pair) one = &all->ends[i];
  if (one == NULL) {
    all->ends = host_checked(realloc(all->ends, (all->pairs + 1) * sizeof *all->ends));
    one = &all->ends[all->pairs++];
    *one = (struct ends){ pair, { -1, -1 }, { -1, -1 } };
    if ((pipe ? host_pipe(one->both) : host_pair(one->both)) != 0) refuses(all, "the system has no room for a pipe");
    memcpy(one->fds, one->both, sizeof one->fds);
  }
  if (side < 0) side = one->fds[0] >= 0 ? 0 : 1;
  int fd = one->fds[side];
  one->fds[side] = -1;
  return fd;
}

static int opens_again (const char *real, bool reads, bool writes, uint32_t flags) {
  int asks = O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK | O_NOCTTY | (flags & FLAG_APPEND ? O_APPEND : 0);
  return open(real, asks | (reads && writes ? O_RDWR : writes ? O_WRONLY : O_RDONLY));
}

/* Makes a file with no name again, of the `size` bytes at `data`. Each other
 * open of the same file opens it by the name that it has until the resume
 * ends. */
static int nameless (struct resumed *all, size_t i, const char *data, size_t size, bool reads, bool writes, uint32_t flags) {
  struct was *was = &all->was[i];
  for (size_t other = 0; other < i && was->name == NULL; other++)
    if (all->was[other].name != NULL && all->was[other].dev == was->dev && all->was[other].ino == was->ino) was->name = host_copied(all->was[other].name);
  if (was->name == NULL) {
    const char *at = getenv("TMPDIR");
    char name[PATH_MOST];
    if (snprintf(name, sizeof name, "%s/cosmic-host-XXXXXX", at == NULL ? "/tmp" : at) >= (int)sizeof name) return -1;
    int made = mkstemp(name);
    if (made < 0) return -1;
    was->name = host_copied(name);
    bool whole = writes_all(made, data, size);
    close(made);
    if (!whole) return -1;
  }
  return opens_again(was->name, reads, writes, flags);
}

/* Opens the file of `open` again, where it was. */
static void takes_file (struct resumed *all, size_t i, struct open *open) {
  struct bytes *in = &all->in;
  const char *path = host_takes_text(in);
  int64_t at = host_takes_number(in);
  struct was *was = &all->was[i];
  was->dev = host_takes_number(in);
  was->ino = host_takes_number(in);
  int64_t size = host_takes_number(in), time = host_takes_number(in);
  bool reads = open->rights & RIGHT_READ, writes = open->rights & (RIGHT_WRITE | RIGHT_ALLOCATE | RIGHT_SIZE);
  uint32_t flags = atomic_load(&open->flags);
  char real[PATH_MOST];
  struct stat st;
  if (path == NULL) {
    size_t length;
    const char *data = takes_bytes(in, &length);
    if (in->cut) return;
    open->fd = nameless(all, i, data, length, reads, writes, flags);
  } else open->fd = opens_again(host_real(all->host, path, real), reads, writes, flags);
  if (open->fd < 0 || fstat(open->fd, &st) != 0 ||
      (path != NULL && ((int64_t)st.st_dev != was->dev || (int64_t)st.st_ino != was->ino || st.st_size != size || changed(&st) != time))) {
    refuses(all, "a file that a program had open has changed");
    return;
  }
  open->dev = st.st_dev;
  open->ino = st.st_ino;
  if (at > 0) lseek(open->fd, (off_t)at, SEEK_SET);
  char locked = open->locked;
  open->locked = '\0';
  if (locked != '\0' && host_lock_whole(all->host, open, locked) != 0) refuses(all, "another process has a lock that a program had");
}

static void takes_folder (struct resumed *all, struct open *open, bool there) {
  dev_t dev = (dev_t)host_takes_number(&all->in);
  ino_t ino = (ino_t)host_takes_number(&all->in);
  char real[PATH_MOST];
  struct stat st;
  /* One that was removed, or has moved, has no names under it still. */
  if (there) open->fd = openat(AT_FDCWD, host_real(all->host, open->path, real), O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
  if (there && (open->fd < 0 || fstat(open->fd, &st) != 0 || st.st_dev != dev || st.st_ino != ino)) {
    if (open->fd < 0) open->fd = openat(AT_FDCWD, "/", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
  }
  open->dev = dev;
  open->ino = ino;
  host_folder(all->host, open);
}

/* Reads what [`puts_held`] wrote: a list that the caller frees. */
static struct policy **takes_held (struct resumed *all, size_t *count) {
  *count = takes_count(&all->in);
  struct policy **policies = host_checked(calloc(*count + 1, sizeof *policies));
  for (size_t i = 0; i < *count; i++) {
    int64_t number = host_takes_number(&all->in);
    if (number < 0 || number >= (int64_t)all->policies) all->in.cut = true;
    else policies[i] = all->held[number];
  }
  return policies;
}

/* Has the listener wait at its port again, with the connections that nobody
 * had taken. Those of the app's are gone. */
static struct open *takes_listener (struct resumed *all, int port) {
  struct bytes *in = &all->in;
  size_t most = (size_t)host_takes_number(in);
  size_t held;
  struct policy **policies = takes_held(all, &held);
  struct open *open = NULL;
  uint32_t trouble = in->cut ? W_INVAL : host_listens(all->host, port, most, policies, held, &open);
  free(policies);
  if (trouble != 0) {
    refuses(all, "the system has no room for a pipe");
    return host_opened(IS_STREAM, -1, true);
  }
  for (size_t left = takes_count(in); left > 0 && !in->cut; left--) {
    int pair = (int)host_takes_number(in);
    size_t size;
    const char *sent = takes_bytes(in, &size);
    if (pair == 0) continue;
    int fd = takes_end(all, pair, false, -1), other = -1;
    for (size_t i = 0; i < all->pairs; i++) if (all->ends[i].pair == pair) other = all->ends[i].both[all->ends[i].both[0] == fd];
    /* It held as much before. */
    if (fd < 0 || other < 0 || !writes_all(other, sent, size) || !host_awaits(all->host, port, 0, fd, pair)) refuses(all, "the system has no room for a connection");
  }
  return open;
}

static struct open *takes_open (struct resumed *all, size_t i) {
  struct bytes *in = &all->in;
  enum opened is = (enum opened)host_takes_number(in);
  uint32_t flags = (uint32_t)host_takes_number(in);
  uint64_t rights = (uint64_t)host_takes_number(in);
  int by = (int)host_takes_number(in), stream = (int)host_takes_number(in), pair = (int)host_takes_number(in), port = (int)host_takes_number(in);
  int pid = (int)host_takes_number(in), failed = (int)host_takes_number(in);
  char locked = (char)host_takes_number(in);
  bool asked = host_takes_number(in) != 0, there = host_takes_number(in) != 0;
  const char *path = host_takes_text(in), *asks = host_takes_text(in);
  size_t size;
  const char *kept = takes_bytes(in, &size);
  if (is < IS_FILE || is > IS_ASKS || stream < 0 || stream > 3 || (path == NULL && is == IS_FOLDER) || (is == IS_LISTENER && (port < 1))) in->cut = true;
  if (in->cut) return host_opened(IS_STREAM, -1, true);
  struct open *open = NULL;
  uint32_t trouble = 0;
  if (stream > 0) open = host_stream_of(all->host, stream - 1);
  else if (is == IS_LISTENER) open = takes_listener(all, port);
  else if (is == IS_WATCHER) trouble = host_watch_open(&open);
  if (trouble != 0) {
    refuses(all, "the system watches no files");
    return host_opened(IS_STREAM, -1, true);
  }
  if (open == NULL) open = host_opened(is, -1, true);
  if (path != NULL) open->path = host_copied(path);
  if (asks != NULL) snprintf(open->asks, sizeof open->asks, "%s", asks);
  if (kept != NULL && (size > 0 || is == IS_SAYS || is == IS_ASKS)) {
    open->text = host_checked(malloc(size + 1));
    memcpy(open->text, kept, size);
    open->length = size;
  }
  atomic_store(&open->flags, flags);
  atomic_store(&open->failed, failed);
  open->rights = rights;
  open->by = by;
  open->pair = pair;
  open->port = port;
  open->pid = pid;
  open->locked = locked;
  open->asked = asked;
  if (stream > 0) return open;
  char real[PATH_MOST];
  if (is == IS_FILE) takes_file(all, i, open);
  else if (is == IS_FOLDER) takes_folder(all, open, there);
  else if (is == IS_WATCHER) host_watch_resume(all->host, open, in);
  else if (is == IS_PIPE_READER || is == IS_PIPE_WRITER) open->fd = takes_end(all, pair, true, is == IS_PIPE_WRITER);
  else if (is == IS_SIGNALS) open->fd = takes_end(all, pair, true, 0);
  /* One that had ended has an other end that nobody has. */
  else if (is == IS_SOCKET && failed == 0) open->fd = takes_end(all, pair != 0 ? pair : -(int)i - 1, false, -1);
  else if ((is == IS_DEVICE || is == IS_STREAM) && open->path != NULL) {
    host_real(all->host, open->path, real);
    open->fd = opens_again(real, true, true, 0);
    if (open->fd < 0) open->fd = opens_again(real, true, false, 0);
    if (open->fd < 0) open->fd = opens_again(real, false, true, 0);
#if defined(F_SETNOSIGPIPE)
    if (open->fd >= 0) fcntl(open->fd, F_SETNOSIGPIPE, 1);
#endif
  }
  return open;
}

static struct granted *takes_granted (struct bytes *in, size_t *count) {
  size_t all = takes_count(in);
  struct granted *list = host_checked(calloc(all + 1, sizeof *list));
  for (*count = 0; *count < all; ) {
    const char *path = host_takes_text(in);
    unsigned letters = (unsigned)host_takes_number(in);
    if (path == NULL) {
      in->cut = true;
      break;
    }
    list[(*count)++] = (struct granted){ host_copied(path), letters };
  }
  return list;
}

/* Reads the policies. Programs are held to the app's own where one is, for the
 * app may grant more by that. */
static void takes_policies (struct resumed *all) {
  cosmic_host *host = all->host;
  struct bytes *in = &all->in;
  size_t count = takes_count(in);
  all->told = host_checked(calloc(count + 1, sizeof *all->told));
  all->held = host_checked(calloc(count + 1, sizeof *all->held));
  while (all->policies < count && !in->cut) {
    struct policy *one = host_checked(calloc(1, sizeof *one));
    int64_t given = host_takes_number(in);
    one->paths = takes_granted(in, &one->path_count);
    one->caps = takes_granted(in, &one->cap_count);
    one->fork = host_takes_number(in) != 0;
    one->fattr = host_takes_number(in) != 0;
    const char *program = host_takes_text(in);
    if (program != NULL) one->program = host_copied(program);
    for (const char *target; (target = host_takes_text(in)) != NULL;) host_policy_grant(one, target);
    one->rooted = host_takes_number(in) != 0;
    for (const char *mount; (mount = host_takes_text(in)) != NULL;) {
      one->mounts = host_checked(realloc(one->mounts, (one->mount_count + 1) * sizeof *one->mounts));
      one->mounts[one->mount_count++] = host_copied(mount);
    }
    all->told[all->policies] = one;
    if (given >= (int64_t)host->given_count) in->cut = true;
    all->held[all->policies++] = given < 0 || in->cut ? one : host->given[given];
  }
}

/* Ends the reading of the policies: those of the app's then hold what they did,
 * with what the app granted since. */
static void settles_policies (struct resumed *all) {
  cosmic_host *host = all->host;
  for (size_t i = 0; i < all->policies; i++) {
    struct policy *told = all->told[i], *held = all->held[i];
    if (all->why != NULL) host_policy_free(told);
    else if (held == told) {
      told->next = host->policies;
      host->policies = told;
    } else {
      for (size_t n = 0; n < held->connect_count; n++) {
        bool known = false;
        for (size_t m = 0; m < told->connect_count; m++) known = known || strcmp(told->connect[m], held->connect[n]) == 0;
        if (!known) host_policy_grant(told, held->connect[n]);
      }
      struct policy before = *held;
      *held = *told;
      held->next = before.next;
      *told = before;
      host_policy_free(told);
    }
  }
  free(all->told);
  free(all->held);
}

static void takes_program (struct resumed *all, struct process *one) {
  struct bytes *in = &all->in;
  program *p = one->runs = host_new_program(all->host, one->pid, one->group);
  if (p == NULL) {
    refuses(all, "the system has no room for a pipe");
    return;
  }
  const char *name = host_takes_text(in);
  p->program = host_copied(name == NULL ? "" : name);
  p->args = takes_words(in);
  p->env = takes_words(in);
  p->root = (int)host_takes_number(in);
  p->making = (int)host_takes_number(in);
  atomic_store(&p->stamp, host_takes_number(in));
  p->signals_pair = (int)host_takes_number(in);
  if (p->signals_pair != 0) p->signals = takes_end(all, p->signals_pair, true, 1);
  p->policies = takes_held(all, &p->policy_count);
  for (size_t left = takes_count(in); left > 0 && !in->cut; left--) {
    int64_t fd = host_takes_number(in), number = host_takes_number(in);
    bool passed = host_takes_number(in) != 0;
    if (fd < 0 || fd > DESCRIPTOR_MOST || number < 1 || number > (int64_t)all->count || host_named(p, (uint32_t)fd) != NULL) {
      in->cut = true;
      break;
    }
    host_put(p, (size_t)fd, all->opens[number - 1]);
    p->passed[fd] = passed;
  }
  p->image = in->data + in->at;
  host_takes_number(in);
  size_t length = (size_t)host_takes_number(in), before = (size_t)host_takes_number(in), own = takes_count(in);
  if (length % PAGE != 0 || length > (size_t)WASM_PAGES_MOST * PAGE || before > all->pages || own > all->pages - before) in->cut = true;
  for (size_t left = own; left > 0 && !in->cut; left--) {
    size_t at = (size_t)host_takes_number(in);
    if (at % PAGE != 0 || at >= length) in->cut = true;
  }
}

static void takes_processes (struct resumed *all) {
  cosmic_host *host = all->host;
  struct bytes *in = &all->in;
  struct process **last = &host->processes;
  for (size_t left = takes_count(in); left > 0 && !in->cut; left--) {
    struct process *one = *last = host_checked(calloc(1, sizeof *one));
    last = &one->next;
    one->pid = (int)host_takes_number(in);
    one->group = (int)host_takes_number(in);
    one->parent = (int)host_takes_number(in);
    one->bound = host_takes_number(in) != 0;
    one->ended = host_takes_number(in) != 0;
    one->code = (int)host_takes_number(in);
    one->signal = (int)host_takes_number(in);
    bool runs = host_takes_number(in) != 0;
    /* Each has an own number, and one that ended runs no more. */
    for (const struct process *other = host->processes; other != one; other = other->next) if (other->pid == one->pid) in->cut = true;
    if (runs && one->ended) in->cut = true;
    if (runs && !in->cut) takes_program(all, one);
  }
  bool first = false;
  for (const struct process *one = host->processes; one != NULL; one = one->next) first = first || one->pid == 1;
  if (!first) in->cut = true;
  for (size_t i = 0; i < all->count; i++) {
    struct open *open = all->opens[i];
    int ends[2];
    if (open->is != IS_EXIT) continue;
    if (host_pipe(ends) != 0) {
      refuses(all, "the system has no room for a pipe");
      return;
    }
    open->fd = ends[0];
    struct process *one = host->processes;
    while (one != NULL && (one->pid != open->pid || one->ended)) one = one->next;
    if (one == NULL) close(ends[1]);
    else {
      one->exits = host_checked(realloc(one->exits, (one->exit_count + 1) * sizeof *one->exits));
      one->exits[one->exit_count++] = ends[1];
    }
  }
}

static void takes_late (struct resumed *all) {
  struct bytes *in = &all->in;
  struct late **last = &all->host->late;
  for (size_t left = takes_count(in); left > 0 && !in->cut; left--) {
    int64_t number = host_takes_number(in);
    size_t size;
    const char *data = takes_bytes(in, &size);
    if (in->cut || number < 1 || number > (int64_t)all->count) {
      in->cut = true;
      return;
    }
    struct late *one = *last = host_checked(calloc(1, sizeof *one));
    last = &one->next;
    one->open = all->opens[number - 1];
    atomic_fetch_add(&one->open->holders, 1);
    host_puts(&one->bytes, data, size);
  }
}

void host_forget_late (cosmic_host *host) {
  while (host->late != NULL) {
    struct late *one = host->late;
    host->late = one->next;
    if (atomic_fetch_sub(&one->open->holders, 1) == 1) host_free_open(host, one->open);
    free(one->bytes.data);
    free(one);
  }
}

/* Writes to the app's streams what programs wrote there as the host was saved,
 * before any of them goes on. */
void host_writes_late (cosmic_host *host) {
  /* The thread is the app's, which a pipe that nobody reads must not end. */
  sigset_t pipe, before, waits;
  sigemptyset(&pipe);
  sigaddset(&pipe, SIGPIPE);
  sigpending(&waits);
  bool waited = sigismember(&waits, SIGPIPE) == 1;
  pthread_sigmask(SIG_BLOCK, &pipe, &before);
  for (const struct late *one = host->late; one != NULL; one = one->next) {
    for (size_t at = 0; at < one->bytes.length;) {
      size_t size = one->bytes.length - at;
      struct pollfd to = { .fd = one->open->fd, .events = POLLOUT };
      if (poll(&to, 1, -1) < 0 && errno == EINTR) continue;
      ssize_t got = host_write_app(one->open, one->bytes.data + at, size);
      if (got < 0 && (errno == EINTR || errno == EAGAIN)) continue;
      if (got <= 0) break;
      at += (size_t)got;
    }
  }
  host_forget_late(host);
  int number;
  sigpending(&waits);
  if (!waited && sigismember(&waits, SIGPIPE) == 1) sigwait(&pipe, &number);
  pthread_sigmask(SIG_SETMASK, &before, NULL);
}

void host_forget_image (cosmic_host *host) {
  if (host->sealed != NULL) munmap(host->sealed, host->sealed_size);
  free(host->image);
  host->sealed = NULL;
  host->image = NULL;
}

/* Gives the memory that `p` had to its new instance of the core. */
void host_goes_on (program *p) {
  const cosmic_host *host = p->host;
  struct bytes in = { .data = host->image, .length = host->image_size, .at = (size_t)(p->image - host->image) };
  uint32_t global = (uint32_t)host_takes_number(&in);
  size_t length = (size_t)host_takes_number(&in);
  uint64_t before = (uint64_t)host_takes_number(&in);
  size_t count = (size_t)host_takes_number(&in), first = p->length;
  wasm_rt_memory_t *memory = &p->core.w2c_memory;
  if (length > first && wasm_rt_grow_memory(memory, (length - first) / PAGE) == UINT64_MAX) wasm_rt_trap(WASM_RT_TRAP_OOB);
  memset(memory->data, 0, first);
  for (size_t i = 0; i < count; i++) {
    uint64_t page = before + i;
    uint8_t *to = memory->data + (size_t)host_takes_number(&in);
    /* Whoever can write to the file may have changed it since. */
    if (!host_unseal(host->image_key, page + 1, to, host->sealed + host->sealed_pages + page * SEALED_PAGE, PAGE)) wasm_rt_trap(WASM_RT_TRAP_OOB);
  }
  p->core.w2c_g0 = global;
}

/* Opens the first piece of the image in `host->sealed`, and finds each page
 * whole. Returns false, with `all->why` set, if the image is not as this key
 * sealed it. */
static bool opens_image (struct resumed *all, const uint8_t key[SEAL_KEY]) {
  cosmic_host *host = all->host;
  const uint8_t *front = host->sealed;
  uint64_t size;
  if (host->sealed_size < FRONT + SEAL_TAG || memcmp(front, MAGIC, sizeof MAGIC) != 0) {
    refuses(all, "the image is of another cosmic, or not whole");
    return false;
  }
  memcpy(&size, front + FRONT - sizeof size, sizeof size);
  size_t left = host->sealed_size - FRONT - SEAL_TAG;
  bool whole = size <= left && (left - size) % SEALED_PAGE == 0;
  host_seal_key(host->image_key, key, front + sizeof MAGIC);
  if (whole) {
    host->image = host_checked(malloc(size + 1));
    whole = host_unseal(host->image_key, 0, host->image, front + FRONT, size);
    all->pages = (left - size) / SEALED_PAGE;
    host->sealed_pages = FRONT + size + SEAL_TAG;
  }
  for (size_t i = 0; whole && i < all->pages; i++) whole = host_sealed(host->image_key, i + 1, front + host->sealed_pages + i * SEALED_PAGE, PAGE);
  if (!whole) {
    refuses(all, "the image is of another key, or not whole");
    return false;
  }
  host->image_size = size;
  all->in = (struct bytes){ .data = host->image, .length = size };
  return true;
}

/* Reads the image in `all->in`, and says in `all->why` what is wrong. */
static void takes_image (struct resumed *all) {
  cosmic_host *host = all->host;
  struct bytes *in = &all->in;
  size_t size;
  const char *id = takes_bytes(in, &size);
  if (id == NULL || size != cosmic_core_build_id_length || memcmp(id, cosmic_core_build_id, size) != 0) {
    refuses(all, "the image is of another cosmic");
    return;
  }
  const char *fits = takes_bytes(in, &size);
  if (fits == NULL || size != host->fits.length || memcmp(fits, host->fits.data, size) != 0) {
    refuses(all, "the image is of a host with other words, mounts or policies");
    return;
  }
  if (host_takes_number(in) != (int64_t)all->pages) {
    refuses(all, "the image is not whole");
    return;
  }
  host->next = (int)host_takes_number(in);
  atomic_store(&host->next_pair, (int)host_takes_number(in));
  host->ahead = host_takes_number(in) - host_now(1);
  takes_policies(all);
  size_t count = takes_count(in);
  all->opens = host_checked(calloc(count + 1, sizeof *all->opens));
  all->was = host_checked(calloc(count + 1, sizeof *all->was));
  while (all->count < count && !in->cut) {
    struct open *open = takes_open(all, all->count);
    /* This holds it until all that is read has it. */
    atomic_fetch_add(&open->holders, 1);
    all->opens[all->count++] = open;
  }
  if (!host_resume_locks(host, in, all->opens, all->count)) refuses(all, "another process has a lock that a program had");
  takes_late(all);
  takes_processes(all);
  if (in->cut) refuses(all, "the image is not whole");
}

bool cosmic_host_resume (cosmic_host *host, const char *file, const unsigned char key[32], const char **why) {
  struct resumed all = { .host = host };
  struct stat st;
  int fd = open(file, O_RDONLY | O_CLOEXEC);
  *why = host->processes != NULL ? "the host has its programs" : "there is no image";
  if (fd < 0 || host->processes != NULL || fstat(fd, &st) != 0) {
    if (fd >= 0) close(fd);
    return false;
  }
  void *image = st.st_size == 0 ? MAP_FAILED : mmap(NULL, (size_t)st.st_size, PROT_READ, MAP_PRIVATE, fd, 0);
  if (image == MAP_FAILED) {
    close(fd);
    *why = "the image is not whole";
    return false;
  }
  host->sealed = image;
  host->sealed_size = (size_t)st.st_size;
  /* A machine that went on twice would do again what it did, and repeat its
   * random numbers: of two hosts, the one with the lock removes the file, and
   * goes on. One that another key sealed stays for that key. */
  if (flock(fd, LOCK_EX | LOCK_NB) != 0 || fstat(fd, &st) != 0 || st.st_nlink == 0) refuses(&all, "another host takes the image");
  else if (opens_image(&all, key)) {
    if (unlink(file) == 0) takes_image(&all);
    else refuses(&all, "the image could not be removed");
  }
  close(fd);

  for (size_t i = 0; i < all.pairs; i++) for (int side = 0; side < 2; side++) if (all.ends[i].fds[side] >= 0) close(all.ends[i].fds[side]);
  free(all.ends);
  settles_policies(&all);
  if (all.why != NULL) {
    host_forget_late(host);
    while (host->processes != NULL) {
      program *p = host->processes->runs;
      for (uint32_t n = 0; p != NULL && n < p->room; n++) host_release(p, n, false);
      if (p != NULL) host_free_program(p);
      host_unlock_all(host, host->processes->pid);
      for (size_t i = 0; i < host->processes->exit_count; i++) close(host->processes->exits[i]);
      host_forget_process(host, host->processes);
    }
    host->next = 2;
    host->ahead = 0;
    host_forget_image(host);
  }
  for (size_t i = 0; i < all.count; i++) {
    if (atomic_fetch_sub(&all.opens[i]->holders, 1) == 1) host_free_open(host, all.opens[i]);
    if (all.was[i].name != NULL) unlink(all.was[i].name);
    free(all.was[i].name);
  }
  free(all.opens);
  free(all.was);
  *why = all.why;
  return all.why == NULL;
}
