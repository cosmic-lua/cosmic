/* What a program of the native host watches ([`cosmic.watch`]): a stream of
 * the numbers of the files that changed since it was read, each below 0
 * where the file went from its name, as `Watcher` of core/wasm/host.mjs has
 * it. The system queues the changes as for core/watch.c. On macOS that tells
 * of a directory's own names alone, so each file in it is watched too. */

#include "inside.h"

#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#if defined(__linux__)
#include <sys/inotify.h>
#else
#include <dirent.h>
#include <sys/event.h>
#endif

struct watched {
  /* The numbers that came and were not read. */
  long long *came;
  size_t count, room;
  /* What each number is: the system's own number, which is another one once
   * the host goes on from an image, and the path as programs see it. */
  struct named { long long id; int system; bool whole; char *path; } *names;
  size_t named;
  long long last;
#if !defined(__linux__)
  /* What is watched: a file has a descriptor, `fd`. One of a directory that
   * is watched whole has that one's number as its `of`, else its own. */
  struct eyed { int fd, of; bool folder, whole; dev_t dev; ino_t ino; char *path; } *eyed;
  size_t eyes;
#endif
};

static void came (struct watched *one, long long id) {
  for (size_t i = 0; i < one->count; i++) if (one->came[i] == id) return;
  if (one->count == one->room) one->came = host_checked(realloc(one->came, (one->room = 2 * one->room + 8) * sizeof *one->came));
  one->came[one->count++] = id;
}

/* Says that the file with the number `system` changed, or that it went from
 * its name. */
static void told_of (struct watched *one, int system, bool gone) {
  for (size_t i = 0; i < one->named; i++)
    if (one->names[i].system == system) came(one, gone ? -one->names[i].id : one->names[i].id);
}

#if defined(__linux__)

static int queue (void) { return inotify_init1(IN_CLOEXEC | IN_NONBLOCK); }

static int add (struct open *open, const char *real, bool whole) {
  uint32_t mask = IN_DELETE_SELF | IN_MOVE_SELF | IN_DONT_FOLLOW | IN_MASK_ADD;
  /* IN_ATTRIB of a file is also how it says that a name of it went. */
  if (whole) mask |= IN_MODIFY | IN_ATTRIB | IN_CREATE | IN_DELETE | IN_MOVED_FROM | IN_MOVED_TO;
  return inotify_add_watch(open->fd, real, mask);
}

static int take (struct open *open, int id) { return inotify_rm_watch(open->fd, id); }

static void look (struct open *open) {
  _Alignas(struct inotify_event) char room[4096];
  for (;;) {
    ssize_t got = read(open->fd, room, sizeof room);
    if (got < 0 && errno == EINTR) continue;
    if (got <= 0) return;
    for (char *at = room; at < room + got;) {
      const struct inotify_event *event = (const struct inotify_event *)(void *)at;
      /* An event with a name is of a file in the directory. */
      bool moved = event->len == 0 && (event->mask & (IN_ATTRIB | IN_DELETE_SELF | IN_MOVE_SELF | IN_UNMOUNT | IN_IGNORED)) != 0;
      if (event->mask & IN_Q_OVERFLOW) came(open->watched, 0);
      else told_of(open->watched, event->wd, moved);
      at += sizeof *event + event->len;
    }
  }
}

static void ends (struct watched *one) { (void)one; }

#else

static int queue (void) { return kqueue(); }

static void forget_eye (struct watched *one, size_t i) {
  /* The queue lets go of it as it is closed. */
  close(one->eyed[i].fd);
  free(one->eyed[i].path);
  one->eyed[i] = one->eyed[--one->eyes];
}

/* Watches `path` for the number `of`, or, where that is 0, for its own, which
 * it returns. Returns -1 and an errno if the system does not watch it. */
static int eye (struct open *open, const char *path, int of, bool whole) {
  struct watched *one = open->watched;
  struct stat st;
  struct kevent change;
  int fd = openat(AT_FDCWD, path, O_EVTONLY | O_SYMLINK | O_NONBLOCK | O_CLOEXEC);
  if (fd < 0) return -1;
  unsigned notes = NOTE_DELETE | NOTE_RENAME | NOTE_REVOKE | (whole ? NOTE_WRITE | NOTE_EXTEND | NOTE_ATTRIB : 0);
  EV_SET(&change, (uintptr_t)fd, EVFILT_VNODE, EV_ADD | EV_CLEAR, notes, 0, NULL);
  if (fstat(fd, &st) != 0 || kevent(open->fd, &change, 1, NULL, 0, NULL) != 0) {
    int number = errno;
    close(fd);
    errno = number;
    return -1;
  }
  one->eyed = host_checked(realloc(one->eyed, (one->eyes + 1) * sizeof *one->eyed));
  one->eyed[one->eyes++] = (struct eyed){ fd, of == 0 ? fd : of, of == 0 && whole && S_ISDIR(st.st_mode), whole, st.st_dev, st.st_ino, host_copied(path) };
  return fd;
}

/* Watches the files of the directory `path` that are not watched yet for its
 * number `of`. */
static void eye_files (struct open *open, const char *path, int of) {
  DIR *directory = opendir(path);
  for (struct dirent *entry; directory != NULL && (entry = readdir(directory)) != NULL;) {
    char file[PATH_MOST];
    struct stat st;
    bool known = false;
    if (snprintf(file, sizeof file, "%s/%s", path, entry->d_name) >= (int)sizeof file) continue;
    if (lstat(file, &st) != 0 || S_ISDIR(st.st_mode)) continue;
    for (size_t i = 0; i < open->watched->eyes; i++) {
      const struct eyed *one = &open->watched->eyed[i];
      known = known || (one->of == of && one->dev == st.st_dev && one->ino == st.st_ino);
    }
    if (!known) eye(open, file, of, true);
  }
  if (directory != NULL) closedir(directory);
}

static int add (struct open *open, const char *real, bool whole) {
  struct stat st;
  /* One file has one number, as in a page. */
  for (size_t i = 0; lstat(real, &st) == 0 && i < open->watched->eyes; i++) {
    const struct eyed *one = &open->watched->eyed[i];
    if (one->of == one->fd && one->whole == whole && one->dev == st.st_dev && one->ino == st.st_ino) return one->fd;
  }
  int id = eye(open, real, 0, whole);
  if (id >= 0 && whole && S_ISDIR(st.st_mode)) eye_files(open, real, id);
  return id;
}

static int take (struct open *open, int id) {
  struct watched *one = open->watched;
  bool found = false;
  for (size_t i = one->eyes; i > 0; i--) {
    if (one->eyed[i - 1].of != id) continue;
    found = true;
    forget_eye(one, i - 1);
  }
  if (!found) errno = EINVAL;
  return found ? 0 : -1;
}

static void look (struct open *open) {
  struct watched *one = open->watched;
  struct kevent events[64];
  const struct timespec now = {0, 0};
  for (int got = 64; got == 64;) {
    got = kevent(open->fd, NULL, 0, events, 64, &now);
    if (got < 0 && errno == EINTR) got = 64;
    for (int n = 0; n < got && got > 0; n++) {
      size_t i = 0;
      while (i < one->eyes && one->eyed[i].fd != (int)events[n].ident) i++;
      if (i == one->eyes) continue;
      struct eyed told = one->eyed[i];
      bool gone = (events[n].fflags & (NOTE_DELETE | NOTE_RENAME | NOTE_REVOKE)) != 0;
      if (told.of != told.fd) {
        told_of(one, told.of, false);
        if (gone) forget_eye(one, i);
        continue;
      }
      told_of(one, told.of, gone || (events[n].fflags & NOTE_ATTRIB) != 0);
      if (told.folder && !gone) {
        /* The name that this one is told of may be of a new file. */
        char *path = host_copied(told.path);
        eye_files(open, path, told.of);
        free(path);
      }
    }
  }
}

static void ends (struct watched *one) {
  while (one->eyes > 0) forget_eye(one, one->eyes - 1);
  free(one->eyed);
}

#endif

uint32_t host_watch_open (struct open **out) {
  int fd = queue();
  if (fd < 0) return host_errno(errno);
  *out = host_opened(IS_WATCHER, host_owns(fd), true);
  (*out)->watched = host_checked(calloc(1, sizeof *(*out)->watched));
  return 0;
}

/* Watches the file at `real`, and returns its number: one file has one. Returns
 * -1 and an errno if the system does not watch it. */
static long long watches (struct open *open, const char *path, const char *real, bool whole) {
  struct watched *one = open->watched;
  int system = add(open, real, whole);
  if (system < 0) return -1;
  for (size_t i = 0; i < one->named; i++) {
    if (one->names[i].system != system) continue;
    one->names[i].whole = one->names[i].whole || whole;
    return one->names[i].id;
  }
  one->names = host_checked(realloc(one->names, (one->named + 1) * sizeof *one->names));
  one->names[one->named++] = (struct named){ ++one->last, system, whole, host_copied(path) };
  return one->last;
}

uint32_t host_watch_add (program *p, struct open *open, const char *path, bool whole, char *answer, size_t size) {
  struct place found;
  pthread_rwlock_rdlock(&p->host->files);
  uint32_t trouble = host_follow(p, "/", path, strlen(path), false, &found);
  if (trouble == 0 && !found.exists) trouble = W_NOENT;
  /* As a program that is held may learn that a file is there, it may learn
   * that it went. */
  if (trouble == 0 && whole && !host_obeys(p, found.path, GIVES_R, false)) trouble = W_ACCES;
  pthread_mutex_lock(&open->turn);
  long long id = trouble == 0 ? watches(open, found.path, found.real, whole) : 0;
  if (id < 0) trouble = host_errno(errno);
  pthread_mutex_unlock(&open->turn);
  pthread_rwlock_unlock(&p->host->files);
  snprintf(answer, size, "%lld", id);
  return trouble;
}

uint32_t host_watch_remove (struct open *open, long long id) {
  struct watched *one = open->watched;
  uint32_t trouble = W_INVAL;
  size_t i = 0;
  pthread_mutex_lock(&open->turn);
  while (i < one->named && one->names[i].id != id) i++;
  if (i < one->named) {
    trouble = take(open, one->names[i].system) == 0 ? 0 : host_errno(errno);
    free(one->names[i].path);
    one->names[i] = one->names[--one->named];
  }
  pthread_mutex_unlock(&open->turn);
  return trouble;
}

uint32_t host_watch_read (struct open *open, char *to, size_t size, size_t *got) {
  struct watched *one = open->watched;
  size_t told = 0;
  pthread_mutex_lock(&open->turn);
  look(open);
  while (told < one->count) {
    char text[24];
    size_t length = (size_t)snprintf(text, sizeof text, "%lld ", one->came[told]);
    if (*got + length > size) break;
    memcpy(to + *got, text, length);
    *got += length;
    told++;
  }
  memmove(one->came, one->came + told, (one->count - told) * sizeof *one->came);
  one->count -= told;
  pthread_mutex_unlock(&open->turn);
  return told == 0 ? W_AGAIN : 0;
}

void host_watch_free (struct open *open) {
  ends(open->watched);
  for (size_t i = 0; i < open->watched->named; i++) free(open->watched->names[i].path);
  free(open->watched->names);
  free(open->watched->came);
  free(open->watched);
}

void host_watch_save (struct open *open, struct bytes *to) {
  struct watched *one = open->watched;
  look(open);
  host_puts_number(to, one->last);
  host_puts_number(to, (int64_t)one->named);
  for (size_t i = 0; i < one->named; i++) {
    host_puts_number(to, one->names[i].id);
    host_puts_number(to, one->names[i].whole);
    host_puts_text(to, one->names[i].path);
  }
  host_puts_number(to, (int64_t)one->count);
  for (size_t i = 0; i < one->count; i++) host_puts_number(to, one->came[i]);
}

/* Watches again what [`host_watch_save`] wrote. A file that is no longer there
 * went from its name. */
void host_watch_resume (cosmic_host *host, struct open *open, struct bytes *from) {
  struct watched *one = open->watched;
  long long last = host_takes_number(from);
  for (int64_t left = host_takes_number(from); left > 0 && !from->cut; left--) {
    long long id = host_takes_number(from);
    bool whole = host_takes_number(from) != 0;
    const char *path = host_takes_text(from);
    char real[PATH_MOST];
    if (path == NULL) continue;
    one->last = id - 1;
    if (watches(open, path, host_real(host, path, real), whole) < 0) came(one, -id);
  }
  one->last = last;
  for (int64_t left = host_takes_number(from); left > 0 && !from->cut; left--) came(one, host_takes_number(from));
}
