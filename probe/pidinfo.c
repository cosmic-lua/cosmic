#include <libproc.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <unistd.h>
#include <sys/sysctl.h>
#include <sys/proc_info.h>

int main(int argc, char **argv) {
  pid_t target = argc > 1 ? (strcmp(argv[1], "self") == 0 ? getpid() : atoi(argv[1])) : getppid();
  int n = proc_listallpids(NULL, 0);
  printf("listallpids: %d (errno %d)\n", n, n <= 0 ? errno : 0);
  pid_t pids[4096];
  int m = proc_listpids(PROC_ALL_PIDS, 0, pids, sizeof pids);
  printf("listpids bytes: %d (errno %d)\n", m, m <= 0 ? errno : 0);
  char path[PROC_PIDPATHINFO_MAXSIZE];
  errno = 0;
  int r = proc_pidpath(target, path, sizeof path);
  printf("pidpath(%d): %d %s (errno %d)\n", target, r, r > 0 ? path : "-", errno);
  struct proc_bsdinfo bi; errno = 0;
  r = proc_pidinfo(target, PROC_PIDTBSDINFO, 0, &bi, sizeof bi);
  printf("pidinfo bsd(%d): %d %s (errno %d)\n", target, r, r > 0 ? bi.pbi_comm : "-", errno);
  struct proc_taskallinfo ti; errno = 0;
  r = proc_pidinfo(target, PROC_PIDTASKALLINFO, 0, &ti, sizeof ti);
  printf("pidinfo taskall(%d): %d (errno %d)\n", target, r, errno);
  struct proc_vnodepathinfo vi; errno = 0;
  r = proc_pidinfo(target, PROC_PIDVNODEPATHINFO, 0, &vi, sizeof vi);
  printf("pidinfo cwd(%d): %d %s (errno %d)\n", target, r, r > 0 ? vi.pvi_cdir.vip_path : "-", errno);
  errno = 0;
  r = proc_name(target, path, sizeof path);
  printf("name(%d): %d %s (errno %d)\n", target, r, r > 0 ? path : "-", errno);
  int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, target};
  struct kinfo_proc kp; size_t len = sizeof kp; errno = 0;
  r = sysctl(mib, 4, &kp, &len, NULL, 0);
  printf("sysctl kern.proc.pid(%d): %d len %zu comm %s (errno %d)\n", target, r, len, r == 0 && len ? kp.kp_proc.p_comm : "-", errno);
  int mib2[3] = {CTL_KERN, KERN_PROC, KERN_PROC_ALL}; len = 0; errno = 0;
  r = sysctl(mib2, 3, NULL, &len, NULL, 0);
  printf("sysctl kern.proc.all: %d len %zu (errno %d)\n", r, len, errno);
  int mib3[3] = {CTL_KERN, KERN_PROCARGS2, target}; static char args[65536]; len = sizeof args; errno = 0;
  r = sysctl(mib3, 3, args, &len, NULL, 0);
  printf("sysctl kern.procargs2(%d): %d len %zu (errno %d)\n", target, r, r == 0 ? len : 0, errno);
  return 0;
}
