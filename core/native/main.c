/* Runs one program of cosmic's core in the native host, from a shell:
 *
 *   cosmic-host [OPTION...] [--] WORD...
 *
 * WORD... are the program's own from its name on, as `args` of host.h, such
 * as `cosmic --database /bin/cosmic.db help`. It is what host_check.tl tests
 * the host by; an app calls host.h itself. */

#if defined(__APPLE__)
#define _DARWIN_C_SOURCE
#elif !defined(_GNU_SOURCE)
#define _GNU_SOURCE
#endif

#include <arpa/inet.h>
#include <errno.h>
#include <limits.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <unistd.h>

#include "host.h"

static const char usage[] =
  "usage: cosmic-host [OPTION...] [--] WORD...\n"
  "  --mount AT=REAL       what the program finds at the path AT; at / for its whole root\n"
  "  --env NAME=VALUE      of its environment, which has nothing else\n"
  "  --policy JSON         what holds it, as Policy of core/wasm/host.mjs\n"
  "  --url URL=HOST:PORT   where a stream to URL leads instead\n"
  "  --image FILE          goes on from FILE where it is there, and SIGUSR1 saves the programs to it\n"
  "  --image-key FILE      the 32 bytes that seal the image, which --image needs\n"
  "  --forward PORT=PORT   listens at the first, of the system's loopback, for the program at the second\n";

struct way { const char *url, *host; int port; };
struct forward { int fd, port; };
static struct { struct way *ways; size_t way_count; const char *image; unsigned char key[32]; } known;
static cosmic_host *host;

static void *checked (void *made) {
  if (made == NULL) abort();
  return made;
}

static int checked_fd (int fd) {
  if (fd < 0) abort();
  return fd;
}

/* Cuts `text` at its last `at`, and returns what follows it. */
static char *cut (char *text, char at) {
  char *found = strrchr(text, at);
  if (found == NULL) {
    fputs(usage, stderr);
    exit(2);
  }
  *found = '\0';
  return found + 1;
}

static int leads (void *data, const char *url, bool held, bool named) {
  (void)data;
  (void)held;
  (void)named;
  for (size_t i = 0; i < known.way_count; i++) {
    const struct way *way = &known.ways[i];
    if (strcmp(way->url, url) != 0) continue;
    struct sockaddr_in to = { .sin_family = AF_INET, .sin_port = htons((uint16_t)way->port) };
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -errno;
    if (inet_pton(AF_INET, way->host, &to.sin_addr) != 1 || connect(fd, (struct sockaddr *)&to, sizeof to) != 0) {
      int number = errno;
      close(fd);
      return number == 0 ? -EINVAL : -number;
    }
    return fd;
  }
  return -ENOENT;
}

/* Copies bytes both ways between two sockets until each has ended. */
static void *joins (void *given) {
  int *ends = given;
  bool open[2] = { true, true };
  char room[65536];
  while (open[0] || open[1]) {
    struct pollfd all[2] = { { .fd = open[0] ? ends[0] : -1, .events = POLLIN }, { .fd = open[1] ? ends[1] : -1, .events = POLLIN } };
    if (poll(all, 2, -1) < 0 && errno != EINTR) break;
    for (int i = 0; i < 2; i++) {
      if (all[i].revents == 0) continue;
      ssize_t got = read(ends[i], room, sizeof room);
      if (got < 0 && (errno == EINTR || errno == EAGAIN)) continue;
      for (ssize_t done = 0; done < got;) {
        ssize_t some = write(ends[1 - i], room + done, (size_t)(got - done));
        struct pollfd full = { .fd = ends[1 - i], .events = POLLOUT };
        if (some >= 0) done += some;
        else if (errno == EAGAIN) poll(&full, 1, -1);
        else if (errno != EINTR) got = 0;
      }
      if (got <= 0) {
        open[i] = false;
        shutdown(ends[1 - i], SHUT_WR);
      }
    }
  }
  close(ends[0]);
  close(ends[1]);
  free(ends);
  return NULL;
}

static void *forwards (void *given) {
  struct forward *one = given;
  for (;;) {
    int fd = accept(one->fd, NULL, NULL);
    if (fd < 0) continue;
    int other = cosmic_host_connect(host, one->port);
    pthread_t thread;
    if (other < 0) {
      close(fd);
      continue;
    }
    int *ends = checked(malloc(2 * sizeof *ends));
    ends[0] = fd;
    ends[1] = other;
    if (pthread_create(&thread, NULL, joins, ends) == 0) pthread_detach(thread);
  }
  return NULL;
}

static void *signals (void *given) {
  int signal;
  while (sigwait(given, &signal) == 0) {
    if (signal != SIGUSR1) cosmic_host_signal(host, signal);
    else if (known.image != NULL && !cosmic_host_save(host, known.image, known.key)) fputs("cosmic-host: it was not saved\n", stderr);
  }
  return NULL;
}

/* Has the system give this process as many descriptors as it may have. */
static void more_descriptors (void) {
  struct rlimit files;
  if (getrlimit(RLIMIT_NOFILE, &files) != 0) return;
  files.rlim_cur = files.rlim_max;
#if defined(__APPLE__)
  if (files.rlim_cur > OPEN_MAX) files.rlim_cur = OPEN_MAX;
#endif
  setrlimit(RLIMIT_NOFILE, &files);
}

int main (int count, char **words) {
  /* As many of each as there are words is always enough. */
  size_t room = (size_t)count + 1, mounts = 0, envs = 0, policies = 0, forward_count = 0;
  struct cosmic_host_mount *mount = checked(calloc(room, sizeof *mount));
  const char **env = checked(calloc(room, sizeof *env)), **policy = checked(calloc(room, sizeof *policy)), *why = NULL;
  struct forward *forward = checked(calloc(room, sizeof *forward));
  pthread_t thread;
  known.ways = checked(calloc(room, sizeof *known.ways));
  bool keyed = false;
  int at = 1;
  for (; at < count && strncmp(words[at], "--", 2) == 0; at += 2) {
    const char *option = words[at];
    if (strcmp(option, "--") == 0) { at++; break; }
    if (at + 1 == count) { at = count; break; }
    char *value = words[at + 1];
    if (strcmp(option, "--mount") == 0) {
      mount[mounts].real = cut(value, '=');
      mount[mounts++].at = value;
    } else if (strcmp(option, "--image") == 0) known.image = value;
    else if (strcmp(option, "--image-key") == 0) {
      FILE *from = fopen(value, "rb");
      keyed = from != NULL && fread(known.key, 1, sizeof known.key, from) == sizeof known.key && fgetc(from) == EOF;
      if (from != NULL) fclose(from);
      if (!keyed) {
        fprintf(stderr, "cosmic-host: %s: not a file of 32 bytes\n", value);
        exit(2);
      }
    }
    else if (strcmp(option, "--env") == 0) env[envs++] = value;
    else if (strcmp(option, "--policy") == 0) policy[policies++] = value;
    else if (strcmp(option, "--url") == 0) {
      char *to = cut(value, '=');
      int port = atoi(cut(to, ':'));
      known.ways[known.way_count++] = (struct way){ .url = value, .host = to, .port = port };
    } else if (strcmp(option, "--forward") == 0) {
      forward[forward_count].port = atoi(cut(value, '='));
      struct sockaddr_in from = { .sin_family = AF_INET, .sin_port = htons((uint16_t)atoi(value)), .sin_addr.s_addr = htonl(INADDR_LOOPBACK) };
      int fd = forward[forward_count++].fd = checked_fd(socket(AF_INET, SOCK_STREAM, 0)), on = 1;
      setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, sizeof on);
      if (bind(fd, (struct sockaddr *)&from, sizeof from) != 0 || listen(fd, 64) != 0) {
        fprintf(stderr, "cosmic-host: port %s: %s\n", value, strerror(errno));
        exit(2);
      }
    } else { at = count; break; }
  }
  if (at >= count || (known.image != NULL && !keyed)) {
    fputs(usage, stderr);
    exit(2);
  }
  more_descriptors();
  /* Before any thread starts, so that each has them blocked too. */
  sigset_t taken;
  sigemptyset(&taken);
  sigaddset(&taken, SIGHUP);
  sigaddset(&taken, SIGINT);
  sigaddset(&taken, SIGTERM);
  sigaddset(&taken, SIGUSR1);
  pthread_sigmask(SIG_BLOCK, &taken, NULL);
  host = cosmic_host_new(&(struct cosmic_host_options){
    .args = (const char *const *)words + at, .env = env, .streams = { 0, 1, 2 }, .mounts = mount, .mount_count = mounts,
    .policies = policy, .policy_count = policies, .open_url = leads }, &why);
  if (host == NULL) {
    fprintf(stderr, "cosmic-host: %s\n", why);
    exit(2);
  }
  if (known.image != NULL && access(known.image, F_OK) == 0 && !cosmic_host_resume(host, known.image, known.key, &why)) fprintf(stderr, "cosmic-host: it starts anew: %s\n", why);
  if (pthread_create(&thread, NULL, signals, &taken) != 0) abort();
  for (size_t i = 0; i < forward_count; i++) if (pthread_create(&thread, NULL, forwards, &forward[i]) != 0) abort();
  struct cosmic_host_end end = cosmic_host_run(host);
  /* As a shell says it. The threads above end with the process. */
  exit(end.signal >= 0 ? 128 + end.signal : end.code);
}
