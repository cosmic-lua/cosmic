/* The network of the native host: what a program opens as
 * `/dev/url/<url>`. A connection by `tcp:` is one of the system's, made in a
 * thread of its own, as to look a name up holds the thread that asks. The
 * ports that programs listen at are the host's own and no port of the
 * system, so no other app reaches them. */

#include "inside.h"

#include <arpa/inet.h>
#include <fcntl.h>
#include <limits.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/socket.h>
#include <unistd.h>

/* As [`cosmic.net`] dials: each attempt starts so long after the one before,
 * or as that fails, and at most so many addresses are tried. */
#define NEXT_MS 250
#define TRIED_MOST 8

/* What a held program is led to. */
struct way {
  char url[PATH_MOST + 32], name[256];
  int port;
  /* The listener that it may reach as the same policy holds it, whatever
   * listens at the port by then; 0 if it is led there by what is mounted. */
  uint64_t listener;
  /* Limits what it has there (internal/cosmic/ninep_parts.tl), and is sent
   * before all else. */
  struct bytes first;
  /* Whether a policy that is for no new root holds it, and whether each of
   * those gives the host by its name. */
  bool other, named;
};

/* A connection that is made still. */
struct connecting {
  /* By `connections`: the stream, NULL once the program closed it. */
  struct open *open;
  /* The other end of the stream's `ear`, which tells each of the other's
   * end. */
  int bell;
  char name[256];
  int port;
  /* Whether an address of a private network is refused. */
  bool public_only;
  /* What goes before all that the program writes. */
  struct bytes first;
  /* What the app is asked before, if it has `open_url`, which counts in `asks`
   * of the host until it has answered. */
  cosmic_host *host;
  char *url;
  bool held, named;
};
static pthread_mutex_t connections = PTHREAD_MUTEX_INITIALIZER;

bool host_connecting (struct open *open) {
  if (open->is != IS_SOCKET) return false;
  pthread_mutex_lock(&connections);
  bool still = open->connecting != NULL;
  pthread_mutex_unlock(&connections);
  return still;
}

void host_forget_connection (struct open *open) {
  pthread_mutex_lock(&connections);
  if (open->connecting != NULL) open->connecting->open = NULL;
  open->connecting = NULL;
  pthread_mutex_unlock(&connections);
}

/* Returns true if the 4 bytes at `at` are no address of the open internet. */
static bool private4 (const unsigned char *at) {
  return at[0] == 0 || at[0] == 10 || at[0] == 127 || at[0] >= 224 || (at[0] == 100 && (at[1] & 0xc0) == 64) || (at[0] == 169 && at[1] == 254) ||
    (at[0] == 172 && (at[1] & 0xf0) == 16) || (at[0] == 192 && at[1] == 168) || (at[0] == 192 && at[1] == 0 && at[2] == 0) || (at[0] == 198 && (at[1] & 0xfe) == 18);
}

static bool private_address (const struct sockaddr *address) {
  if (address->sa_family == AF_INET) return private4((const unsigned char *)&((const struct sockaddr_in *)(const void *)address)->sin_addr);
  const unsigned char *at = ((const struct sockaddr_in6 *)(const void *)address)->sin6_addr.s6_addr;
  static const unsigned char zeros[12], nat64[12] = { 0, 0x64, 0xff, 0x9b };
  if (memcmp(at, zeros, 10) == 0 && at[10] == 0xff && at[11] == 0xff) return private4(at + 12);
  if (memcmp(at, nat64, 12) == 0) return private4(at + 12);
  /* 6to4 holds an IPv4 address too. All else that is open is in 2000::/3. */
  if (at[0] == 0x20 && at[1] == 0x02) return private4(at + 2);
  return (at[0] & 0xe0) != 0x20;
}

/* Begins a connection to `to`. Returns its socket, or -1 and an errno. */
static int begins (const struct addrinfo *to) {
  int fd = host_owns(socket(to->ai_family, SOCK_STREAM, 0)), on = 1;
  if (fd < 0) return -1;
  setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &on, sizeof on);
  if (connect(fd, to->ai_addr, to->ai_addrlen) == 0 || errno == EINPROGRESS) return fd;
  int number = errno;
  close(fd);
  errno = number;
  return -1;
}

/* Connects to the first of `list` that answers, each family in turn. Returns
 * its socket, or -1 and why the last was refused in `*number`. Ends once
 * nobody waits. */
static int race (struct addrinfo **list, size_t count, int bell, int *number) {
  struct pollfd all[TRIED_MOST + 1] = { { .fd = bell, .events = POLLHUP } };
  size_t started = 0, open = 0;
  int won = -1;
  int64_t next = 0;
  while (won < 0 && (started < count || open > 0)) {
    int64_t now = host_now(1);
    if (started < count && (open == 0 || now >= next)) {
      int fd = begins(list[started++]);
      if (fd < 0) {
        *number = errno;
        continue;
      }
      all[++open] = (struct pollfd){ .fd = fd, .events = POLLOUT };
      next = now + NEXT_MS * 1000000ll;
    }
    int limit = started < count ? (int)((next - now) / 1000000) + 1 : -1;
    if (poll(all, (nfds_t)open + 1, limit) < 0 && errno != EINTR) break;
    if (all[0].revents != 0) break;
    for (size_t i = open; i > 0 && won < 0; i--) {
      if (all[i].revents == 0) continue;
      int trouble = 0;
      socklen_t size = sizeof trouble;
      if (getsockopt(all[i].fd, SOL_SOCKET, SO_ERROR, &trouble, &size) != 0) trouble = errno;
      if (trouble == 0) won = all[i].fd;
      else {
        *number = trouble;
        close(all[i].fd);
      }
      all[i] = all[open--];
    }
  }
  for (size_t i = 1; i <= open; i++) if (all[i].fd != won) close(all[i].fd);
  return won;
}

/* Writes `first` to a connection that nothing was written to yet. Returns false
 * and an errno if the connection does not take it whole. */
static bool sends_first (int fd, const struct bytes *first) {
  if (first->length == 0) return true;
  ssize_t sent = write(fd, first->data, first->length);
  if (sent == (ssize_t)first->length) return true;
  if (sent >= 0) errno = ENOBUFS;
  return false;
}

/* Asks the app for the connection, which can take it long. Returns what
 * `open_url` does. */
static int asked_app (struct connecting *one) {
  cosmic_host *host = one->host;
  if (one->url == NULL) return -ENOENT;
  int fd = host->open_url(host->data, one->url, one->held, one->named);
  free(one->url);
  pthread_mutex_lock(&host->lock);
  host->asks--;
  pthread_cond_broadcast(&host->less);
  pthread_mutex_unlock(&host->lock);
  return fd;
}

static void *connects (void *given) {
  struct connecting *one = given;
  struct addrinfo hints = { .ai_socktype = SOCK_STREAM }, *found = NULL, *list[TRIED_MOST];
  sigset_t none;
  sigemptyset(&none);
  sigaddset(&none, SIGPIPE);
  pthread_sigmask(SIG_BLOCK, &none, NULL);
  char port[8], host[256];
  int number = EHOSTUNREACH, fd = asked_app(one);
  size_t count = 0, length = strlen(one->name);
  bool own = fd == -ENOENT;
  if (own) fd = -1;
  else if (fd < 0) number = -fd;
  else fd = host_owns(fd);
  snprintf(port, sizeof port, "%d", one->port);
  if (one->name[0] == '[') {
    memcpy(host, one->name + 1, length - 1);
    host[length - 2] = '\0';
  } else strcpy(host, one->name);
  if (own && getaddrinfo(host, port, &hints, &found) == 0) {
    /* The system's order, but with the two families in turn. */
    for (struct addrinfo *first = found; count < TRIED_MOST && first != NULL;) {
      int family = count == 0 ? found->ai_family : list[count - 1]->ai_family;
      struct addrinfo *pick = NULL;
      first = NULL;
      for (struct addrinfo *at = found; at != NULL; at = at->ai_next) {
        bool taken = one->public_only && private_address(at->ai_addr);
        if (taken) number = EACCES;
        for (size_t i = 0; i < count; i++) taken = taken || list[i] == at;
        if (taken || (at->ai_family != AF_INET && at->ai_family != AF_INET6)) continue;
        if (first == NULL) first = at;
        if (pick == NULL && (count == 0 || at->ai_family != family)) pick = at;
      }
      if (first != NULL) list[count++] = pick != NULL ? pick : first;
    }
    if (count > 0) fd = race(list, count, one->bell, &number);
    freeaddrinfo(found);
  }
  if (fd >= 0 && !sends_first(fd, &one->first)) {
    number = errno;
    close(fd);
    fd = -1;
  }
  free(one->first.data);
  pthread_mutex_lock(&connections);
  if (one->open != NULL) {
    one->open->fd = fd;
    if (fd < 0) atomic_store(&one->open->failed, (int)host_errno(number));
    one->open->connecting = NULL;
  } else if (fd >= 0) close(fd);
  pthread_mutex_unlock(&connections);
  /* Who waits looks again. */
  close(one->bell);
  free(one);
  return NULL;
}

/* Connects to where `to` leads, whose `first` it takes. The app is asked for
 * `url` first. Where the policies hold the program, `held` is true. */
static uint32_t dials (cosmic_host *host, const char *url, struct way *to, bool held, struct open **out) {
  int ends[2];
  pthread_t thread;
  if (host_pipe(ends) != 0) return host_errno(errno);
  struct connecting *one = host_checked(calloc(1, sizeof *one));
  *out = host_opened(IS_SOCKET, -1, true);
  (*out)->ear = ends[0];
  (*out)->connecting = one;
  one->open = *out;
  one->bell = ends[1];
  one->port = to->port;
  one->public_only = held && !to->named;
  one->first = to->first;
  to->first = (struct bytes){0};
  strcpy(one->name, to->name);
  if (host->open_url != NULL) {
    one->host = host;
    one->url = host_copied(url);
    one->held = held;
    one->named = to->named;
    pthread_mutex_lock(&host->lock);
    host->asks++;
    pthread_mutex_unlock(&host->lock);
  }
  /* The app's part can need more than the 512 KB that macOS gives. */
  pthread_attr_t attributes;
  pthread_attr_init(&attributes);
  pthread_attr_setstacksize(&attributes, 2u << 20);
  int number = pthread_create(&thread, &attributes, connects, one);
  pthread_attr_destroy(&attributes);
  if (number == 0) {
    pthread_detach(thread);
    return 0;
  }
  close(ends[0]);
  close(ends[1]);
  if (one->url != NULL) {
    pthread_mutex_lock(&host->lock);
    host->asks--;
    pthread_mutex_unlock(&host->lock);
  }
  free(one->url);
  free(one->first.data);
  free(one);
  free(*out);
  *out = NULL;
  return host_errno(number);
}

/* Makes the two ends of a connection within the host. Returns -1 and an errno
 * if the system gives none. */
int host_pair (int ends[2]) {
  if (socketpair(AF_UNIX, SOCK_STREAM, 0, ends) != 0) return -1;
  host_owns(ends[0]);
  host_owns(ends[1]);
  return 0;
}

/* Has `fd` wait for the listener at `port`. Returns false if none is there, if
 * it is another than `serial` where that is not 0, or if as many wait as it
 * lets. */
bool host_awaits (cosmic_host *host, int port, uint64_t serial, int fd, int pair) {
  pthread_mutex_lock(&host->lock);
  struct listener *one = host->ports;
  while (one != NULL && one->port != port) one = one->next;
  bool taken = one != NULL && (serial == 0 || one->serial == serial) && one->count < one->most;
  if (taken) {
    char byte = 0;
    one->waiting = host_checked(realloc(one->waiting, (one->count + 1) * sizeof *one->waiting));
    one->waiting[one->count++] = (struct waiting){ fd, pair };
    (void)!write(one->bell, &byte, 1);
  }
  pthread_mutex_unlock(&host->lock);
  return taken;
}

/* Connects to the listener at `port`, as [`host_awaits`] has it. `pair` is 0
 * for a connection of the app's. */
static int joins (cosmic_host *host, int port, uint64_t serial, int pair) {
  int ends[2];
  if (host_pair(ends) != 0) return -errno;
  if (host_awaits(host, port, serial, ends[0], pair)) return ends[1];
  close(ends[0]);
  close(ends[1]);
  return -ECONNREFUSED;
}

int cosmic_host_connect (cosmic_host *host, int port) { return joins(host, port, 0, 0); }

static bool listens (cosmic_host *host, int port) {
  pthread_mutex_lock(&host->lock);
  struct listener *one = host->ports;
  while (one != NULL && one->port != port) one = one->next;
  pthread_mutex_unlock(&host->lock);
  return one != NULL;
}

void host_close_listener (cosmic_host *host, struct open *open) {
  pthread_mutex_lock(&host->lock);
  struct listener **at = &host->ports;
  while ((*at)->port != open->port) at = &(*at)->next;
  struct listener *one = *at;
  *at = one->next;
  pthread_mutex_unlock(&host->lock);
  for (size_t i = 0; i < one->count; i++) close(one->waiting[i].fd);
  close(one->bell);
  free(one->policies);
  free(one->waiting);
  free(one);
}

/* Takes the next connection to the listener at `port`, which is `serial` where
 * that is not 0. */
static uint32_t accepts (cosmic_host *host, int port, uint64_t serial, struct open **out) {
  int fd = -1, pair = 0;
  pthread_mutex_lock(&host->lock);
  struct listener *one = host->ports;
  while (one != NULL && one->port != port) one = one->next;
  if (one != NULL && (serial == 0 || one->serial == serial) && one->count > 0) {
    fd = one->waiting[0].fd;
    pair = one->waiting[0].pair;
    memmove(one->waiting, one->waiting + 1, --one->count * sizeof *one->waiting);
    host_take_byte(one->ear);
  }
  pthread_mutex_unlock(&host->lock);
  if (fd < 0) return W_AGAIN;
  *out = host_opened(IS_SOCKET, fd, true);
  (*out)->pair = pair;
  return 0;
}

static bool loopback (const char *host) {
  unsigned char bytes[4];
  return strcasecmp(host, "localhost") == 0 || strcmp(host, "[::1]") == 0 || (inet_pton(AF_INET, host, bytes) == 1 && bytes[0] == 127);
}

/* Listens at the port that `words`, `<host>:<port>:<most>`, names, 0 for a
 * free one. One past 65535 is that of a socket file
 * (internal/cosmic/page_stream.tl). */
static uint32_t listening (const program *p, const char *words, struct open **out) {
  char name[64], *end;
  const char *last = strrchr(words, ':'), *middle = last;
  while (middle != NULL && middle > words && *--middle != ':');
  if (middle == NULL || middle == words || *middle != ':' || (size_t)(middle - words) >= sizeof name) return W_INVAL;
  memcpy(name, words, (size_t)(middle - words));
  name[middle - words] = '\0';
  long port = strtol(middle + 1, &end, 10), most = strtol(last + 1, NULL, 10);
  unsigned char bytes[4];
  if (end != last || port < 0 || port > INT_MAX || most < 1 || (name[0] != '[' && inet_pton(AF_INET, name, bytes) != 1)) return W_INVAL;
  if (!loopback(name) && strcmp(name, "0.0.0.0") != 0 && strcmp(name, "[::]") != 0) return W_ADDRNOTAVAIL;
  return host_listens(p->host, (int)port, (size_t)most, p->policies, p->policy_count, out);
}

uint32_t host_listens (cosmic_host *host, int port, size_t most, struct policy *const *policies, size_t policy_count, struct open **out) {
  int ends[2];
  if (host_pipe(ends) != 0) return host_errno(errno);
  struct listener *one = host_checked(calloc(1, sizeof *one));
  uint32_t trouble = 0;
  pthread_mutex_lock(&host->lock);
  int wanted = port == 0 ? 49152 : port;
  for (struct listener *other = host->ports; other != NULL;) {
    if (other->port != wanted) other = other->next;
    else if (port != 0 || wanted == 65535) { trouble = W_ADDRINUSE; break; }
    else {
      wanted++;
      other = host->ports;
    }
  }
  if (trouble == 0) {
    *one = (struct listener){ .port = wanted, .serial = ++host->last_listener, .most = most, .ear = ends[0], .bell = ends[1], .next = host->ports };
    one->policies = host_checked(calloc(policy_count + 1, sizeof *one->policies));
    if (policy_count > 0) memcpy(one->policies, policies, policy_count * sizeof *one->policies);
    one->policy_count = policy_count;
    host->ports = one;
  }
  pthread_mutex_unlock(&host->lock);
  if (trouble != 0) {
    free(one);
    close(ends[0]);
    close(ends[1]);
    return trouble;
  }
  *out = host_opened(IS_LISTENER, ends[0], true);
  (*out)->port = wanted;
  return 0;
}

/* Returns the number of the listener at `port`, 0 if there is none or if
 * `policy` does not hold its program. */
static uint64_t listens_under (cosmic_host *host, int port, const struct policy *policy) {
  pthread_mutex_lock(&host->lock);
  const struct listener *one = host->ports;
  while (one != NULL && one->port != port) one = one->next;
  bool found = false;
  for (size_t i = 0; one != NULL && i < one->policy_count; i++) found = found || one->policies[i] == policy;
  uint64_t serial = found ? one->serial : 0;
  pthread_mutex_unlock(&host->lock);
  return serial;
}

/* Returns the port that the socket file at `place` names
 * (internal/cosmic/page_stream.tl), 0 if something else is there. */
static int port_of (const struct place *place) {
  static const char says[] = "listens at port ";
  char text[65] = "", *end;
  if (!place->exists || !S_ISREG(place->st.st_mode) || place->st.st_size > 64) return 0;
  int fd = open(place->real, O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
  if (fd < 0) return 0;
  ssize_t got = read(fd, text, 64);
  close(fd);
  if (got < (ssize_t)sizeof says || strncmp(text, says, sizeof says - 1) != 0) return 0;
  long port = strtol(text + sizeof says - 1, &end, 10);
  return strcmp(end, "\n") == 0 && port > 0 && port <= INT_MAX ? (int)port : 0;
}

/* Returns true if `policy` holds the listener at `port` too, the same one as
 * for the policies before. */
static bool shares (cosmic_host *host, int port, const struct policy *policy, struct way *to) {
  uint64_t serial = listens_under(host, port, policy);
  if (serial == 0 || (to->listener != 0 && to->listener != serial)) return false;
  to->listener = serial;
  return true;
}

/* Asks each policy of `p`, which is held, for `url`. One of a program under a
 * new root gives the servers that were mounted, and those of programs that it
 * holds. */
static uint32_t leads (program *p, const char *url, struct way *to) {
  cosmic_host *host = p->host;
  struct place place = {0};
  bool tcp = false, file = false;
  *to = (struct way){ .named = true };
  for (size_t i = 0; i < p->policy_count; i++) to->other = to->other || !p->policies[i]->rooted;
  bool unix_ = strncmp(url, "unix:", 5) == 0;
  if (strncmp(url, "listen:", 7) == 0 || strncmp(url, "accept:", 7) == 0 || strcmp(url, "hidden:") == 0) {
    if (to->other || strlen(url) >= sizeof to->url) return W_ACCES;
    for (size_t i = 0; url[0] == 'a' && i < p->policy_count; i++) if (!shares(host, atoi(url + 7), p->policies[i], to)) return W_ACCES;
    strcpy(to->url, url);
    return 0;
  }
  if (unix_) {
    if (to->other) return W_ACCES;
    pthread_rwlock_rdlock(&host->files);
    uint32_t trouble = host_follow(p, "/", url + 5, strlen(url + 5), true, &place);
    if (trouble == 0) to->port = port_of(&place);
    pthread_rwlock_unlock(&host->files);
    if (trouble != 0 && trouble != W_NOENT) return trouble;
    file = trouble == 0 && place.exists;
    snprintf(to->url, sizeof to->url, "unix:%s", place.path);
  } else {
    if (!host_reached(url, to->name, &to->port, to->url)) return W_ACCES;
    tcp = strncmp(url, "tcp:", 4) == 0 && loopback(to->name);
  }
  for (size_t i = 0; i < p->policy_count; i++) {
    const struct policy *one = p->policies[i];
    if (!one->rooted) {
      pthread_mutex_lock(&host->lock);
      bool allowed = host_policy_reaches(one, to->name, to->port, false);
      to->named = to->named && host_policy_reaches(one, to->name, to->port, true);
      pthread_mutex_unlock(&host->lock);
      if (!allowed) return W_ACCES;
      continue;
    }
    if ((tcp || file) && to->port > 0 && shares(host, to->port, one, to)) continue;
    /* A file that the program can change could name the port of any other. */
    if (file && (host_policy_gives(one, place.path, GIVES_W, false) || host_policy_gives(one, place.path, GIVES_C, false))) return W_ACCES;
    struct bytes parts = {0};
    bool whole = host_policy_parts(one, to->url, &parts);
    if (parts.length == 0) return W_ACCES;
    if (!whole) {
      uint32_t size = (uint32_t)parts.length - 1;
      const uint8_t head[12] = { 255, 255, 255, 255, 'o', 'n', 'l', 'y', (uint8_t)size, (uint8_t)(size >> 8), (uint8_t)(size >> 16), (uint8_t)(size >> 24) };
      host_puts(&to->first, head, sizeof head);
      host_puts(&to->first, parts.data, size);
    }
    free(parts.data);
  }
  /* A file without a port can be the name of a socket that only the app knows. */
  if (to->port > 0 && file) {
    snprintf(to->url, sizeof to->url, "tcp:127.0.0.1:%d", to->port);
    strcpy(to->name, "127.0.0.1");
  }
  return 0;
}

static uint32_t opens_url (program *p, const char *url, struct way *to, struct open **out) {
  cosmic_host *host = p->host;
  bool held = p->policy_count > 0, near = !held || !to->other;
  if (strncmp(url, "listen:", 7) == 0) return listening(p, url + 7, out);
  if (strncmp(url, "accept:", 7) == 0) return accepts(host, atoi(url + 7), to->listener, out);
  /* A link leads to a Unix socket too, one of which only the app may know. */
  char socket_at[PATH_MOST + 5];
  if (!held && strncmp(url, "unix:", 5) == 0) {
    struct place place;
    pthread_rwlock_rdlock(&host->files);
    uint32_t trouble = host_follow(p, "/", url + 5, strlen(url + 5), true, &place);
    pthread_rwlock_unlock(&host->files);
    if (trouble == 0 || trouble == W_NOENT) {
      snprintf(socket_at, sizeof socket_at, "unix:%s", place.path);
      url = socket_at;
    }
  }
  bool tcp = strncmp(url, "tcp:", 4) == 0;
  if (tcp && !held) {
    const char *colon = strrchr(url + 4, ':');
    if (colon == NULL || colon == url + 4 || (size_t)(colon - url - 4) >= sizeof to->name) return W_INVAL;
    memcpy(to->name, url + 4, (size_t)(colon - url - 4));
    to->port = atoi(colon + 1);
    if (to->port < 1) return W_INVAL;
    size_t length = strlen(to->name);
    if (to->name[0] == '[' && (length < 3 || to->name[length - 1] != ']')) return W_INVAL;
  }
  int fd;
  if (tcp && loopback(to->name) && (to->listener != 0 || listens(host, to->port))) {
    int number = atomic_fetch_add(&host->next_pair, 1);
    fd = joins(host, to->port, to->listener, number);
    if (fd < 0) return host_errno(-fd);
    *out = host_opened(IS_SOCKET, fd, true);
    (*out)->pair = number;
  } else {
    /* The port of a socket file, which no system has. */
    if (tcp && to->port > 65535) return host_errno(ECONNREFUSED);
    if (tcp) return dials(host, url, to, !near, out);
    fd = host->open_url == NULL ? -ENOENT : host->open_url(host->data, url, !near, to->named);
    if (fd == -ENOENT) return W_NOENT;
    if (fd < 0) return host_errno(-fd);
    *out = host_opened(IS_SOCKET, host_owns(fd), true);
  }
  if (sends_first(fd, &to->first)) return 0;
  uint32_t trouble = host_errno(errno);
  host_free_open(host, *out);
  *out = NULL;
  return trouble;
}

uint32_t host_open_url (program *p, const char *url, struct open **out) {
  struct way to = { .named = true };
  /* By this answer a program learns which host it has, also one that is held:
   * a page has no such URL. */
  if (strcmp(url, "native:") == 0) return W_EXIST;
  uint32_t trouble = p->policy_count > 0 ? leads(p, url, &to) : 0;
  if (trouble == 0) trouble = opens_url(p, p->policy_count > 0 ? to.url : url, &to, out);
  free(to.first.data);
  return trouble;
}
