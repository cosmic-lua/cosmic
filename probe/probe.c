#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
typedef int (*init_t)(const char *, uint64_t, const char *const[], char **);
typedef int (*check_t)(pid_t, const char *, int, ...);
static init_t init_; static check_t check_;
static double now(void){struct timespec t;clock_gettime(CLOCK_MONOTONIC,&t);return t.tv_sec+t.tv_nsec/1e9;}
static char *buf; static size_t len, cap;
static void add(const char *f,...){va_list a;va_start(a,f);if(cap-len<8192){cap=cap*2+65536;buf=realloc(buf,cap);}len+=vsnprintf(buf+len,cap-len,f,a);va_end(a);}
static const char *BASE="(version 1)\n(deny default)\n(allow file-read-metadata)\n";
static char dir[1024];

static void trial(const char *name,int n,int mode,int sampled){
  len=0;add("%s",BASE);
  if(mode==8)add("(define ops-done 0)\n");
  #define P "%s/many-%d"
  if(mode==0)for(int i=0;i<n;i++)add("(allow file-read* file-map-executable (literal \"" P "\"))\n",dir,i);
  if(mode==1)for(int i=0;i<n;i++)add("(allow file-read-data file-map-executable (literal \"" P "\"))\n",dir,i);
  if(mode==2)for(int i=0;i<n;i++)add("(allow file-read-data (literal \"" P "\"))\n",dir,i);
  if(mode==3){add("(allow file-read* file-map-executable (literal");for(int i=0;i<n;i++)add(" \"" P "\"",dir,i);add("))\n");}
  if(mode==4){add("(allow file-read* file-map-executable (subpath");for(int i=0;i<n;i++)add(" \"" P "\"",dir,i);add("))\n");}
  if(mode==5)for(int i=0;i<n;i+=100){add("(allow file-read* file-map-executable (literal");for(int j=i;j<i+100&&j<n;j++)add(" \"" P "\"",dir,j);add("))\n");}
  if(mode==6)for(int i=0;i<n;i+=100){add("(allow file-read* file-map-executable (regex #\"^%s/(",dir);for(int j=i;j<i+100&&j<n;j++)add("%smany-%d",j>i?"|":"",j);add(")$\"))\n");}
  if(mode==7)for(int i=0;i<n;i++)add("(allow file-read* file-map-executable (subpath \"" P "\"))\n",dir,i);
  if(mode==8)for(int i=0;i<n;i+=100){add("(allow file-read* file-map-executable (require-all (subpath \"%s\") (require-any",dir);for(int j=i;j<i+100&&j<n;j++)add(" (literal \"" P "\")",dir,j);add(")))\n");}
  const char *ps[]={NULL};
  fflush(stdout);double t0=now();pid_t pid=fork();
  if(pid==0){alarm(40);char *err=NULL;int r=init_(buf,0,ps,&err);double t=now()-t0;
    char a[1200],b[1200],c[1200];snprintf(a,sizeof a,P,dir,n-1);snprintf(b,sizeof b,"%s/other",dir);snprintf(c,sizeof c,"%s/many-0",dir);
    int x=open(a,O_RDONLY),z=open(c,O_RDONLY),y=open(b,O_RDONLY);
    printf("%-34s n=%d: %.3f s rc=%d first=%d last=%d other=%d %.200s\n",name,n,t,r,z>=0,x>=0,y>=0,err?err:"");fflush(stdout);_exit(0);}
  if(sampled){char c[200];usleep(700000);snprintf(c,sizeof c,"sample %d 4 5 -mayDie 2>&1 | head -130",pid);system(c);}
  int st;waitpid(pid,&st,0);if(!WIFEXITED(st))printf("%s n=%d: signal %d after %.1f s\n",name,n,WTERMSIG(st),now()-t0);
}
__attribute__((unused)) static pid_t held(const char *profile){int p[2];pipe(p);pid_t pid=fork();if(pid==0){char *e=NULL;const char *none[]={NULL};int r=init_(profile,0,none,&e);if(r)printf("init: %s\n",e?e:"?");fflush(stdout);write(p[1],"x",1);for(;;)pause();}
  char c;read(p[0],&c,1);return pid;}
__attribute__((unused)) static void mach(void){
  const int NR=0x40000000; const char *names[]={"dev.cosmic.mark.aaaa","dev.cosmic.mark.bbbb"};
  struct{const char *n,*p;} t[]={
    {"marked","(version 1)(deny default)(allow file-read-metadata)(allow mach-lookup (global-name \"dev.cosmic.mark.aaaa\"))"},
    {"marked+read all","(version 1)(deny default)(allow file-read*)(allow mach-lookup (global-name \"dev.cosmic.mark.aaaa\"))"},
    {"unmarked","(version 1)(deny default)(allow file-read-metadata)"},
    {"allow default","(version 1)(allow default)"},
    {"allow mach-lookup","(version 1)(deny default)(allow mach-lookup)"},
    {"none",NULL}};
  pid_t pids[6];
  for(int i=0;i<6;i++){ if(t[i].p)pids[i]=held(t[i].p); else {pids[i]=fork();if(!pids[i])for(;;)pause();}
    for(int f=2;f<=3;f++)printf("mach filter %d %-18s aaaa=%d bbbb=%d\n",f,t[i].n,check_(pids[i],"mach-lookup",f|NR,names[0]),check_(pids[i],"mach-lookup",f|NR,names[1]));}
  int n=proc_listallpids(NULL,0)+256;pid_t *all=calloc(n,sizeof *all);n=proc_listallpids(all,n*sizeof *all);int hit=0,sb=0;double a=now();
  for(int i=0;i<n;i++){ if(check_(all[i],NULL,0)==1)sb++; if(check_(all[i],"mach-lookup",2|NR,names[0])==0&&check_(all[i],"mach-lookup",2|NR,names[1])==1){hit++;printf("hit pid %d%s\n",all[i],all[i]==pids[0]?" (marked)":all[i]==pids[1]?" (marked+read)":" ANOTHER");}}
  printf("of %d pids %d sandboxed, %d hits, %.4f s\n",n,sb,hit,now()-a);
  for(int i=0;i<6;i++)kill(pids[i],SIGKILL);
}

static void rx(int n,int per){len=0;add("%s",BASE);
  for(int i=0;i<n;i+=per){add("(allow file-read* file-map-executable (regex (string-append");
    for(int j=i;j<i+per&&j<n;j+=5){add(" \"%s",j==i?"^(":"");for(int k=j;k<j+5&&k<i+per&&k<n;k++)add("%s%s/many-%d",k>i?"|":"",dir,k);add("%s\"",(j+5>=i+per||j+5>=n)?")$":"");}
    add(")))\n");}
  const char *ps[]={NULL};double t0=now();pid_t pid=fork();
  if(pid==0){alarm(30);char *err=NULL;int r=init_(buf,0,ps,&err);double t=now()-t0;int ok=0;char a[1200];
    for(int i=0;i<n;i++){snprintf(a,sizeof a,"%s/many-%d",dir,i);if(open(a,O_RDONLY)>=0)ok++;else if(errno==EMFILE)break;}
    snprintf(a,sizeof a,"%s/other",dir);int y=open(a,O_RDONLY);
    printf("regex n=%d per=%d: %.3f s rc=%d opened=%d other=%d %.200s\n",n,per,t,r,ok,y>=0,err?err:"");fflush(stdout);_exit(0);}
  int st;waitpid(pid,&st,0);if(!WIFEXITED(st))printf("regex per=%d signal\n",per);}
/* names of odd bytes through substring of one parameter: each granted name opens, its neighbour does not */
static void bytes(void){
  const char *names[]={"sp ace","quo\"te","par)en","nl\nx","caf\xc3\xa9","cafe\xcc\x81-nfd","\xe6\x97\xa5\xe6\x9c\xac","back\\slash","#;x","\x01\x7f"};int n=10;
  char joined[20000];size_t jl=0;len=0;add("%s(define paths (param \"PATHS\"))\n(define (path from to) (substring paths from to))\n",BASE);
  for(int i=0;i<n;i++){char p[1200],r[1200];snprintf(p,sizeof p,"%s/%s",dir,names[i]);close(open(p,O_CREAT|O_WRONLY,0600));if(!realpath(p,r))printf("no realpath %d\n",i);if(strcmp(p,r))printf("name %d is spelled otherwise by realpath\n",i);
    size_t l=strlen(r);memcpy(joined+jl,r,l);if(i%2==0)add("(allow file-read* (literal (path %zu %zu)))\n",jl,jl+l);jl+=l;}
  joined[jl]=0;const char *ps[]={"PATHS",joined,NULL};
  fflush(stdout);pid_t pid=fork();if(pid==0){char *err=NULL;int r=init_(buf,0,ps,&err);printf("bytes rc=%d %s:",r,err?err:"");
    for(int i=0;i<n;i++){char p[1200];snprintf(p,sizeof p,"%s/%s",dir,names[i]);printf(" %d%s",open(p,O_RDONLY)>=0,i%2==0?"(1)":"(0)");}printf("\n");fflush(stdout);_exit(0);}
  waitpid(pid,NULL,0);
  const char *bad="(version 1)(deny default)(define paths (param \"PATHS\"))(allow file-read* (literal (substring paths 0 99999)))";
  if(fork()==0){char *err=NULL;int r=init_(bad,0,ps,&err);printf("out of range rc=%d %s\n",r,err?err:"");fflush(stdout);_exit(0);}wait(NULL);}
int main(void){
  init_=(init_t)dlsym(RTLD_DEFAULT,"sandbox_init_with_parameters");check_=(check_t)dlsym(RTLD_DEFAULT,"sandbox_check");
  setvbuf(stdout,NULL,_IOLBF,0);
  char tm[]="/tmp/s3c-XXXXXX";realpath(mkdtemp(tm),dir);
  char p[1200];for(int i=0;i<4100;i++){snprintf(p,sizeof p,"%s/many-%d",dir,i);close(open(p,O_CREAT|O_WRONLY,0600));}
  snprintf(p,sizeof p,"%s/other",dir);close(open(p,O_CREAT|O_WRONLY,0600));


  rx(2000,20);rx(2000,100);rx(2000,400);rx(4000,20);rx(4000,100);rx(4000,400);
  bytes();
}
