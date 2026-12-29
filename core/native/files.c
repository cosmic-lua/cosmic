/* The files that the programs of the native host see: the system's own, by
 * the paths that the host's mounts give them. A path is followed here, link
 * by link, and not by the system: a link leads to what a program sees at its
 * path, and a policy is asked about the path that comes out. */

#include "inside.h"

#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#if defined(__APPLE__)
#include <sys/attr.h>
#endif

#define LINKS_MOST 40

/* Returns the mount that `path` is at or beneath: the longest are first, and
 * `/` is always there. */
static const struct mount *mount_of (const cosmic_host *host, const char *path) {
  for (size_t i = 0; i < host->mount_count; i++) {
    const struct mount *one = &host->mounts[i];
    if (one->length != SIZE_MAX && strncmp(path, one->at, one->length) == 0 && (path[one->length] == '/' || path[one->length] == '\0')) return one;
  }
  return &host->mounts[host->mount_count - 1];
}

/* Returns the system's path of `path`, or an empty text if it is too long. */
const char *host_real (const cosmic_host *host, const char *path, char *to) {
  const struct mount *one = mount_of(host, path);
  const char *rest = path + one->length, *real = strcmp(one->real, "/") == 0 && rest[0] != '\0' ? "" : one->real;
  if (strcmp(rest, "/") == 0) rest = "";
  if (snprintf(to, PATH_MOST, "%s%s", *real == '\0' && *rest == '\0' ? "/" : real, rest) >= PATH_MOST) *to = '\0';
  return to;
}

#if defined(__APPLE__)
/* Puts the name that the file at `real` has in place of the one it was found
 * by, which on macOS may have other letters. */
static void true_name (const char *real, char *name, size_t room) {
  struct attrlist asks = { .bitmapcount = ATTR_BIT_MAP_COUNT, .commonattr = ATTR_CMN_NAME };
  struct { uint32_t length; attrreference_t name; char text[4 * 256]; } __attribute__((aligned(4), packed)) got;
  if (getattrlist(real, &asks, &got, sizeof got, FSOPT_NOFOLLOW) != 0) return;
  const char *text = (const char *)&got.name + got.name.attr_dataoffset;
  if (strlen(text) < room) strcpy(name, text);
}
#endif

uint32_t host_follow (program *p, const char *from, const char *text, size_t length, bool follows, struct place *to) {
  char rest[2 * PATH_MOST], link[PATH_MOST];
  size_t used = 0;
  int links = 0;
  bool known = false;
  if (memchr(text, '\0', length) != NULL) return W_INVAL;
  if (strlen(from) + length + 2 > PATH_MOST) return 37;
  snprintf(rest, sizeof rest, "%s/%.*s", length > 0 && text[0] == '/' ? "" : from, (int)length, text);
  const char *at = rest;
  to->exists = true;
  to->slashed = false;
  for (;;) {
    size_t slashes = strspn(at, "/");
    at += slashes;
    if (slashes > 0) to->slashed = true;
    if (*at == '\0') break;
    size_t size = strcspn(at, "/");
    const char *name = at;
    at += size;
    to->slashed = false;
    if (size == 1 && name[0] == '.') {
      to->slashed = true;
      continue;
    }
    if (!to->exists) {
      /* What is wanted beneath it, for who can do without it. */
      return snprintf(to->path + used, PATH_MOST - used, "/%s", name) < (int)(PATH_MOST - used) ? W_NOENT : 37;
    }
    if (known && !S_ISDIR(to->st.st_mode)) return W_NOTDIR;
    if (size == 2 && name[0] == '.' && name[1] == '.') {
      while (used > 0 && to->path[--used] != '/');
      known = false;
      to->slashed = true;
      continue;
    }
    if (used + size + 2 > PATH_MOST) return 37;
    size_t before = used;
    to->path[used++] = '/';
    memcpy(to->path + used, name, size);
    to->path[used += size] = '\0';
    host_real(p->host, to->path, to->real);
    known = lstat(to->real, &to->st) == 0;
    if (!known) {
      if (errno != ENOENT) return host_errno(errno);
      to->exists = false;
      continue;
    }
#if defined(__APPLE__)
    if (p->policy_count > 0 && mount_of(p->host, to->path)->length != used) {
      true_name(to->real, to->path + before + 1, PATH_MOST - before - 1);
      used = strlen(to->path);
    }
#endif
    if (!S_ISLNK(to->st.st_mode) || (!follows && *at == '\0')) continue;
    if (++links > LINKS_MOST) return W_LOOP;
    ssize_t got = readlink(to->real, link, sizeof link - 1);
    if (got < 0) return host_errno(errno);
    size_t left = strlen(at);
    if ((size_t)got + left + 1 > sizeof rest) return 37;
    memmove(rest + got, at, left + 1);
    memcpy(rest, link, (size_t)got);
    at = rest;
    used = got > 0 && link[0] == '/' ? 0 : before;
    known = false;
    if (got == 0) return W_NOENT;
  }
  to->path[used] = '\0';
  if (used == 0) strcpy(to->path, "/");
  if (known || !to->exists) return 0;
  host_real(p->host, to->path, to->real);
  return lstat(to->real, &to->st) == 0 ? 0 : host_errno(errno);
}

bool host_obeys (const program *p, const char *path, unsigned letters, bool own) {
  for (size_t i = 0; i < p->policy_count; i++) {
    const struct policy *one = p->policies[i];
    if (!host_policy_gives(one, path, letters, false) && !(own && one->program != NULL && strcmp(one->program, path) == 0)) return false;
  }
  return true;
}

/* Returns 0 if the program may change the mode and the times of `path`, or of
 * the file that is open as `open`, and otherwise why not. A held program may
 * do so to a file that it opened itself. */
uint32_t host_attributes (const program *p, const char *path, const struct open *open) {
  for (size_t i = 0; i < p->policy_count; i++) if (!p->policies[i]->fattr || (open != NULL && open->by != p->pid)) return W_PERM;
  for (size_t i = 0; i < p->policy_count; i++)
    if (!host_policy_gives(p->policies[i], path, GIVES_W, false) && !host_policy_gives(p->policies[i], path, GIVES_C, false)) return W_ACCES;
  return 0;
}

uint32_t host_chmod (program *p, struct open *open, mode_t mode) {
  if (open->path == NULL) return 0;
  uint32_t trouble = host_attributes(p, open->path, open);
  if (trouble != 0) return trouble;
  if (open->fd >= 0) return fchmod(open->fd, mode) == 0 ? 0 : host_errno(errno);
  char real[PATH_MOST];
  return chmod(host_real(p->host, open->path, real), mode) == 0 ? 0 : host_errno(errno);
}
