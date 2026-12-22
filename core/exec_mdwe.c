/* The program a Linux child with no `jit` promise runs first, so that
 * PR_SET_MDWE holds the address space its program gets, not the one it
 * shares with its parent (core/sandbox_root.c's `run_program`). The child shares
 * its parent's memory until an exec, and MDWE is a property of the address
 * space that cannot be cleared once set, so the child cannot set it
 * itself; this program, exec'd from a sealed memfd (core/spawn.c), is
 * on an address space of its own from its first instruction. It sets
 * MDWE, which the kernel keeps across the exec that follows, and
 * executes the program.
 *
 * MDWE refuses to make a mapping executable that was not, and to map
 * memory writable and executable at once. It does not refuse one file
 * mapped twice, writable at one address and executable at another: a
 * child with no `jit` can still run code it wrote, through a memfd
 * (core/promises.c's RULE_MEMFD). It makes an exploit harder, and is no
 * boundary: what the child reaches is held by its filter and ruleset,
 * whatever code it runs.
 *
 * Its arguments: the decimal number of the descriptor the child's start
 * reports a failure over (the status pipe's write end, which this
 * program marks close-on-exec, so the parent reads its end until the
 * program's own exec), the program's path, and the program's argv; its
 * environment is the program's. A failure is written there as an errno,
 * as the child writes one (core/spawn.c's `report_child_error`), and the
 * process exits 127. With no such descriptor (never, from spawn) it
 * writes nothing, and the parent sees the start succeed and the program
 * exit 127.
 *
 * Freestanding, with no libc and no stack protector: a static executable
 * of about a kilobyte, built for each Linux target beside its core
 * (build.zig) and carried in the core. Raw system calls only; the
 * promises filter the child is held to allows each (prctl's PR_SET_MDWE
 * among its options). */

#include "promises_calls.h"

#if defined(__x86_64__)
#define NUMBER_OF(name, number) NR_##name = (number),
enum { X86_64_CALLS(NUMBER_OF) };
#undef NUMBER_OF

/* A system call of up to three arguments; the fourth and fifth are 0,
 * which prctl asks of every option it does not read them for. */
static long call (long number, long a, long b, long c) {
  register long r10 __asm__("r10") = 0;
  register long r8 __asm__("r8") = 0;
  long result;
  __asm__ volatile("syscall"
                   : "=a"(result)
                   : "a"(number), "D"(a), "S"(b), "d"(c), "r"(r10), "r"(r8)
                   : "rcx", "r11", "memory");
  return result;
}

__asm__(".text\n.globl _start\n_start:\n  xor %ebp, %ebp\n  mov %rsp, %rdi\n  and $-16, %rsp\n"
        "  call exec_mdwe\n  hlt\n");
#elif defined(__aarch64__)
#define NUMBER_OF(name, number) NR_##name = (number),
enum { AARCH64_CALLS(NUMBER_OF) };
#undef NUMBER_OF

/* As x86_64's: the fourth and fifth arguments are 0. */
static long call (long number, long a, long b, long c) {
  register long x8 __asm__("x8") = number;
  register long x0 __asm__("x0") = a;
  register long x1 __asm__("x1") = b;
  register long x2 __asm__("x2") = c;
  register long x3 __asm__("x3") = 0;
  register long x4 __asm__("x4") = 0;
  __asm__ volatile("svc #0" : "+r"(x0) : "r"(x8), "r"(x1), "r"(x2), "r"(x3), "r"(x4) : "memory");
  return x0;
}

__asm__(".text\n.globl _start\n_start:\n  mov x29, #0\n  mov x30, #0\n  mov x0, sp\n"
        "  bl exec_mdwe\n  brk #0\n");
#else
#error "exec_mdwe is for x86_64 and aarch64 Linux"
#endif

/* From linux/prctl.h, fcntl.h and errno.h, which a build with no libc has
 * no path to. */
enum {
  PR_SET_MDWE = 65,
  PR_MDWE_REFUSE_EXEC_GAIN = 1,
  F_SETFD = 2,
  FD_CLOEXEC = 1,
  EINVAL = 22,
};

/* `text` as a descriptor: decimal digits, at most 9 of them, or -1. */
static int descriptor_of (const char *text) {
  int fd = 0;
  int digits = 0;
  for (; *text != '\0'; text++, digits++) {
    if (*text < '0' || *text > '9' || digits == 9) return -1;
    fd = fd * 10 + (*text - '0');
  }
  return digits == 0 ? -1 : fd;
}

_Noreturn void exec_mdwe (long *stack);

/* `stack` is the process's initial stack: argc, argv, NULL, envp. */
_Noreturn void exec_mdwe (long *stack) {
  long argc = stack[0];
  char **argv = (char **)(stack + 1);
  char **envp = argv + argc + 1;
  int fd = argc >= 3 ? descriptor_of(argv[0]) : -1;
  long result = fd < 0 ? -EINVAL : 0;
  if (result == 0) result = call(NR_prctl, PR_SET_MDWE, PR_MDWE_REFUSE_EXEC_GAIN, 0);
  if (result == 0) result = call(NR_fcntl, fd, F_SETFD, FD_CLOEXEC);
  if (result == 0) result = call(NR_execve, (long)argv[1], (long)(argv + 2), (long)envp);
  if (fd >= 0) {
    int number = (int)-result;
    call(NR_write, fd, (long)&number, sizeof number);
  }
  for (;;) call(NR_exit_group, 127, 0, 0);
}
