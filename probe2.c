#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <libproc.h>
#include <sys/types.h>
int sandbox_check(pid_t pid, const char *operation, int type, ...);
#define FILTER_PATH 1
#define NO_REPORT 0x40000000
int main(int argc, char **argv) {
  /* argv: marker path, then pids to ask about */
  const char *marker = argv[1];
  char not_marker[1024];
  snprintf(not_marker, sizeof not_marker, "%s-not", marker);
  for (int i = 2; i < argc; i++) {
    pid_t pid = atoi(argv[i]);
    errno = 0; int held = sandbox_check(pid, NULL, 0); int e1 = errno;
    errno = 0; int denied = sandbox_check(pid, "file-read-data", FILTER_PATH | NO_REPORT, marker); int e2 = errno;
    errno = 0; int d2 = sandbox_check(pid, "file-read-data", FILTER_PATH, marker); int e3 = errno;
    errno = 0; int d3 = sandbox_check(pid, "file-read-data", FILTER_PATH | NO_REPORT, "/etc/passwd"); int e4 = errno;
    errno = 0; int d4 = sandbox_check(pid, "file-write-data", FILTER_PATH | NO_REPORT, "/etc/passwd"); int e5 = errno;
    printf("pid %d held=%d(%d) marker=%d(%d) marker-report=%d(%d) passwd-read=%d(%d) passwd-write=%d(%d)\n", pid, held, e1, denied, e2, d2, e3, d3, e4, d4, e5);
  }
  int n = proc_listallpids(NULL, 0);
  pid_t *all = calloc((size_t)n + 64, sizeof *all);
  n = proc_listallpids(all, (int)((n + 64) * sizeof *all));
  int found = 0;
  uid_t me = getuid();
  for (int i = 0; i < n; i++) {
    struct proc_bsdshortinfo info;
    if (proc_pidinfo(all[i], PROC_PIDT_SHORTBSDINFO, 0, &info, sizeof info) != sizeof info || info.pbsi_uid != me) continue;
    if (sandbox_check(all[i], NULL, 0) != 1) continue;
    if (sandbox_check(all[i], "file-read-data", FILTER_PATH | NO_REPORT, marker) != 0) continue;
    if (sandbox_check(all[i], "file-read-data", FILTER_PATH | NO_REPORT, not_marker) != 1) continue;
    char name[64] = ""; proc_name(all[i], name, sizeof name);
    printf("scan: marked pid %d %s\n", all[i], name); found++;
  }
  printf("scan: %d marked of %d pids\n", found, n);
  return 0;
}
