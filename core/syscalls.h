/*
 * The syscall table: one C function per call, the same signature on
 * Linux and on macOS, so a Teal module written once behaves the same on
 * both and the sandbox has one door.
 *
 * Every entry is a LuaCATS annotation block followed by COSMIC_SYSCALL
 * naming it. The block is the source of truth: [`internal/build/gen_syscalls.tl`]
 * turns it into the Teal declaration and the documentation row, and
 * refuses a function whose annotation is missing a slot. A binding
 * cannot exist without its type, and the C surface cannot grow without
 * a diff in this file -- or in core/process.h, which declares, in the
 * same grammar, the raw [`internal.cosmic.process`], which only cosmic's
 * own tree is handed (doc/design.md says who requires it).
 *
 * Two shapes, and no third. An argument-shape error -- a degenerate
 * input no correct program passes -- raises. A failure a correct caller
 * meets at runtime returns `nil, error, errno` from a call that returns
 * a value and `false, error, errno` from an effect ([`core/fail.h`]): the
 * error in slot two, the errno in slot three, nothing else sharing a
 * slot. This table is the one place a third slot is allowed; a Teal
 * function over it returns nil or false and an error, in two slots.
 *
 * One descriptor is no argument's: the one a portable start retains on
 * its artifact, through which the database the program carries is read.
 * Every call here and in core/process.h that takes a descriptor raises
 * on it (core/check.h's `cosmic_checkfd`), `close` included, so a loop
 * closing every descriptor from 3 up raises at it (none in the tree
 * does; `spawn` closes a child's for it); and `open`, `chmod` and
 * `utimensat` refuse it named through /proc/<pid>/fd or /dev/fd, EACCES.
 */

#ifndef COSMIC_SYSCALLS_H
#define COSMIC_SYSCALLS_H

#include <stdbool.h>
#include <stddef.h>

#include "lua.h"

/* The process's logical, directly executable relaunch path.
 * cosmic_surface_open installs it per Lua state, from the path main passes,
 * after portable startup has adopted the artifact descriptor. */
#define COSMIC_LOGICAL_EXECUTABLE "cosmic.logical_executable"


/* A path argument's bytes, or NULL when they hold a NUL byte. C reads a
 * path only up to its first NUL, so a call handed "a\0/../b" would act
 * on "a" -- a different file from the one the caller named, and one a
 * check made on the whole string never saw. A path can come from bytes
 * the caller did not write (an archive entry, say), so every call that
 * takes one refuses such a path as a runtime failure, EINVAL, rather
 * than raising. A non-string still raises, as any argument-shape error
 * does. `spawn` (core/process.h) raises on a NUL in its path or cwd
 * instead, which [`cosmic.child`] depends on; neither way truncates.
 * `execve` raises on one too. */
const char *cosmic_path (lua_State *L, int index);

/* Whether a watch of a directory leaves out what is written to its files. */
#if defined(__APPLE__)
#define WATCH_FILES_APART 1
#else
#define WATCH_FILES_APART 0
#endif

/* Opens the table as the [`cosmic.sys`] module. */
int cosmic_open_syscalls (lua_State *L);
/* The table behind [`internal.cosmic.errnos`]. */
int cosmic_open_errnos (lua_State *L);

/* Whether `text`, `used` bytes of a /proc/<pid>/mountinfo, lists the
 * filesystem on `device` ("major:minor", as its third field writes it)
 * as mounted with local_lock "flock" or "all" among the filesystem's
 * own options, which keep an NFS client's flock apart from its fcntl
 * locks (`flock_kind`). A line that does not parse is passed over. */
bool cosmic_mountinfo_local_flock (const char *text, size_t used, const char *device);

/* Whether a directory entry is "." or "..", which no listing includes. */
static inline bool cosmic_dot_entry (const char *name) {
  return name[0] == '.' &&
         (name[1] == '\0' || (name[1] == '.' && name[2] == '\0'));
}

#endif

/*
 * Everything below is entries, each an X-macro this header declares by
 * default and core/syscalls.c expands again, defined its own way, into
 * the statements that fill the table the module is opened with -- so an
 * entry here is a function the table holds, and no second list can
 * drift from this one. A definition opens with the same macro,
 * `COSMIC_SYSCALL(open, 3) { ... }`.
 *
 * `arity` is the number of parameters the annotation block just above an
 * entry declares -- the generator cross-checks the two against each
 * other, so a `@param` line and this count can never drift apart
 * unnoticed. It is not part of the C signature, which is always
 * `(lua_State *L)`: the arguments come off the Lua stack, not a C
 * parameter list. A COSMIC_CONSTANT names one of the `Constants` the
 * table carries, each a field of that class's annotation, in its order
 * (the generator holds the two to each other).
 */
#ifndef COSMIC_SYSCALL
#define COSMIC_SYSCALL(name, arity) int cosmic_sys_##name(lua_State *L)
#endif
#ifndef COSMIC_CONSTANT
#define COSMIC_CONSTANT(name)
#endif

/*
 * --- What a path is, as `stat`, `lstat` and `fstat` name it in a `Stat`'s
 * --- `kind` and `readdir` names each entry. A name outside these is a
 * --- compile error, not a comparison that is never true.
 * ---@alias Kind
 * ---| "file" # a regular file
 * ---| "dir" # a directory
 * ---| "link" # a symbolic link
 * ---| "socket" # a socket
 * ---| "fifo" # a named pipe
 * ---| "char" # a character device
 * ---| "block" # a block device
 * ---| "other" # any other type a system has
 */

/*
 * --- What `stat`, `lstat` and `fstat` report about a path.
 * ---@class Stat
 * ---@field size integer the size in bytes
 * ---@field mode integer the type and permission bits
 * ---@field kind Kind what the path is
 * ---@field mtime integer the modification time, whole seconds
 * ---@field mtime_ns integer the nanoseconds part of the modification time
 * ---@field atime integer the access time, whole seconds
 * ---@field atime_ns integer the nanoseconds part of the access time
 * ---@field ctime integer the status change time, whole seconds
 * ---@field ctime_ns integer the nanoseconds part of the status change time
 * ---@field ino integer the inode number
 * ---@field dev integer the device the inode is on
 * ---@field nlink integer how many names point at it
 * ---@field uid integer the owning user
 * ---@field gid integer the owning group
 */

/*
 * --- Opens a path and returns a descriptor, always close-on-exec whatever
 * --- `flags` says: a program it execs inherits only a copy `dup2` makes. The
 * --- program's own file named through a descriptor of it (/proc/self/fd/<n>,
 * --- /dev/fd/<n>, a link to one) is refused, EACCES, before anything is opened.
 * ---@param path string the path to open
 * ---@param flags integer the O_* flags, such as `O_RDONLY` or `O_WRONLY | O_CREAT`
 * ---@param mode? integer the mode for a newly created file, default 0o644
 * ---@return integer|nil fd the descriptor, or nil on failure
 * ---@return string error what went wrong, when fd is nil
 * ---@return integer errno the error number, when fd is nil
 */
COSMIC_SYSCALL(open, 3);

/*
 * ---@class TemporaryFile
 * ---@field fd integer the open descriptor
 * ---@field path string the created path
 */

/*
 * --- Creates a fresh file beside `path`, exclusively, and returns its open
 * --- descriptor and name. The requested mode has ordinary umask semantics.
 * --- The name is that of `path` and `.writing.<pid>.<n>`, or that ending
 * --- alone where the file system takes no name so long.
 * ---@param path string the destination the temporary file will neighbor
 * ---@param mode? integer the creation mode, default 0o644
 * ---@return TemporaryFile|nil file the created file, or nil on failure
 * ---@return string error what went wrong, when file is nil
 * ---@return integer errno the error number, when file is nil
 */
COSMIC_SYSCALL(open_temporary, 2);

/*
 * --- Closes a descriptor. One of a database file a connection of this process
 * --- holds a lock on ([`cosmic.sqlite`]) is closed once the lock has ended, as an
 * --- earlier close would end the lock; so is a `flock` taken through it let go.
 * ---@param fd integer the descriptor to close
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(close, 1);

/*
 * --- Reads up to `count` bytes. An empty string means end of file.
 * --- A read may return short, and one asks for no more than it can
 * --- return: past 64 KiB, at most what is left of a regular file (never
 * --- under 64 KiB), or 64 KiB of anything else (a pipe, a socket). A
 * --- count far past that costs nothing, and a read that asks for, or is
 * --- held to, 64 KiB or less allocates only the bytes it returns; loop
 * --- until the empty string for all of it.
 * ---@param fd integer the descriptor to read
 * ---@param count integer how many bytes to ask for
 * ---@return string|nil data the bytes read, or nil on failure
 * ---@return string error what went wrong, when data is nil
 * ---@return integer errno the error number, when data is nil
 */
COSMIC_SYSCALL(read, 2);

/*
 * --- Reads up to `count` bytes from an explicit offset, asking for no
 * --- more than it can return, as read does.
 * ---@param fd integer the descriptor to read
 * ---@param count integer how many bytes to ask for
 * ---@param offset integer the offset to read from
 * ---@return string|nil data the bytes read, or nil on failure
 * ---@return string error what went wrong, when data is nil
 * ---@return integer errno the error number, when data is nil
 */
COSMIC_SYSCALL(pread, 3);

/*
 * --- Writes bytes and returns how many went out. With `from`, the
 * --- bytes start at that index of `data` (1 is its first, one past its
 * --- end writes none); with `count`, at most that many go: a big string
 * --- is written in parts as it stands, with no copy of each part.
 * ---@param fd integer the descriptor to write
 * ---@param data string the bytes to write
 * ---@param from? integer the index of the first byte to write (1)
 * ---@param count? integer the most bytes to write (all from `from`)
 * ---@return integer|nil written how many bytes went out, or nil on failure
 * ---@return string error what went wrong, when written is nil
 * ---@return integer errno the error number, when written is nil
 */
COSMIC_SYSCALL(write, 4);

/*
 * --- Copies bytes from one regular file to another inside the kernel,
 * --- from each descriptor's own position, and moves both past them; 0
 * --- is the end of `from`, or a file whose size says nothing of what it
 * --- holds (one in /proc). Linux alone, and not between every two file
 * --- systems: a caller copies the rest with `read` and `write` where it
 * --- fails (`ENOSYS`, `EXDEV`, `EINVAL` and others).
 * ---@param from integer the descriptor to read
 * ---@param to integer the descriptor to write
 * ---@param count integer the most bytes to copy, not negative
 * ---@return integer|nil copied how many bytes were copied, or nil on failure
 * ---@return string error what went wrong, when copied is nil
 * ---@return integer errno the error number, when copied is nil
 */
COSMIC_SYSCALL(copy_file_range, 3);

/*
 * --- Moves a descriptor's offset and returns the new one.
 * ---@param fd integer the descriptor to move
 * ---@param offset integer how far to move
 * ---@param whence integer one of `SEEK_SET`, `SEEK_CUR`, `SEEK_END`
 * ---@return integer|nil offset the new offset, or nil on failure
 * ---@return string error what went wrong, when offset is nil
 * ---@return integer errno the error number, when offset is nil
 */
COSMIC_SYSCALL(lseek, 3);

/*
 * --- Describes an open descriptor.
 * ---@param fd integer the descriptor to describe
 * ---@return Stat|nil stat the description, or nil on failure
 * ---@return string error what went wrong, when stat is nil
 * ---@return integer errno the error number, when stat is nil
 */
COSMIC_SYSCALL(fstat, 1);

/*
 * --- Holds this process's `stat`, `lstat`, `fstat` and `fstatat` of every path at or beneath the directory `root` to fixed answers, for good: each of the three times is 1980-01-01 with no nanoseconds, and the inode a hash of the place beneath `root` the file was first read at (a file reached at two places, by a hard link or a bind, reads as one, as it would unheld; an inode number the file system gives again after a removal reads as the file first read by it), so a test reads what every checkout of the same content gives. A sandboxed test worker holds its tree so. A path is placed where it resolves, but for the last name of `lstat`'s and `fstatat`'s, which may be a link; a descriptor by its name in /proc/self/fd (F_GETPATH on macOS). Fails EINVAL for a relative `root`, ENOTDIR for one that is no directory, ENOENT where a descriptor's name cannot be read (so `fstat` would not be held), and EEXIST where another directory is held already; a second hold of the same one does nothing. Nothing else a stat says, `statfs`, a stat of a file removed from its place since it was opened, the retained artifact's stat, or what a process it starts reads is held. The hold is by place, not by content: a file written beneath `root` once held reads the same fixed times, so a cache keyed by a stat of it, kept past the process, would take it for an older one; a held tree is meant to be read-only.
 * ---@param root string the directory to hold, absolute
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(hold_tree_times, 1);

/*
 * --- The directory this process holds the times and inodes of (`hold_tree_times`), resolved, or nil where it holds none.
 * ---@return string|nil root the held directory, or nil
 */
COSMIC_SYSCALL(held_tree, 0);

/*
 * --- Describes a path, following a symbolic link at the end of it.
 * ---@param path string the path to describe
 * ---@return Stat|nil stat the description, or nil on failure
 * ---@return string error what went wrong, when stat is nil
 * ---@return integer errno the error number, when stat is nil
 */
COSMIC_SYSCALL(stat, 1);

/*
 * --- Describes a path, describing a symbolic link rather than its target.
 * ---@param path string the path to describe
 * ---@return Stat|nil stat the description, or nil on failure
 * ---@return string error what went wrong, when stat is nil
 * ---@return integer errno the error number, when stat is nil
 */
COSMIC_SYSCALL(lstat, 1);

/*
 * --- Creates a directory.
 * ---@param path string the directory to create
 * ---@param mode? integer the mode to create it with, default 0o755
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(mkdir, 2);

/*
 * --- Removes an empty directory.
 * ---@param path string the directory to remove
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(rmdir, 1);

/*
 * --- Removes a name from the filesystem.
 * ---@param path string the name to remove
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(unlink, 1);

/*
 * --- Removes a path and, for a directory, everything beneath it: `rm -rf`. The walk is relative to descriptors and never follows a link -- a link is removed as itself, and an entry swapped for a link by a process still running while this walks is removed too, not followed -- so nothing outside the path is touched. A path already gone, or one beneath something that is no directory, is not a failure; a path ending in "/" names what it names without them, so a link is removed, not followed; "/" is refused, EINVAL. A directory it cannot open or that will not empty (something keeps making entries in it) fails, ENOTEMPTY or the open's errno; what was removed stays removed. The path's own directories above it are resolved as any path's are.
 * ---@param path string the path to remove
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(remove_tree, 1);

/*
 * --- Moves a name, replacing the destination if it exists.
 * ---@param from string the name to move
 * ---@param to string where to move it
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(rename, 2);

/*
 * --- Moves a name to one that is not there yet: EEXIST where `to` is there, a link included, with nothing moved. A file system that has no such move takes a hard link and an unlink instead, so there a crash between the two can leave both names, a directory is refused (EPERM, also for one moved into itself), and so is any name where there are no hard links either.
 * ---@param from string the name to move
 * ---@param to string where to move it
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(rename_new, 2);

/*
 * --- Opens the directory `path` names, reached with no link anywhere on it, its last part included: a link met is ELOOP, a part that is no directory ENOTDIR. Each part is opened from the one before it, so a link a process swaps in on the path meanwhile is met, not followed. The descriptor is for the *at calls below (`openat`, `fstatat`, `mkdirat`, `renameat`, `unlinkat`, `rmdirat`, `symlinkat`, `readlinkat`), which act on one name in it; on Linux it is an O_PATH descriptor, which reads nothing itself.
 * ---@param path string the directory
 * ---@return integer|nil fd the descriptor, or nil on failure
 * ---@return string error what went wrong, when fd is nil
 * ---@return integer errno the error number, when fd is nil
 */
COSMIC_SYSCALL(open_dir, 1);

/*
 * --- Opens the directory `name` in the directory `dir` holds, as `open_dir` opens a path: a link at the name is ELOOP, anything else that is no directory ENOTDIR. A name with "/", or "." or "..", is EINVAL.
 * ---@param dir integer a directory's descriptor, from `open_dir`
 * ---@param name string one name in it
 * ---@return integer|nil fd the descriptor, or nil on failure
 * ---@return string error what went wrong, when fd is nil
 * ---@return integer errno the error number, when fd is nil
 */
COSMIC_SYSCALL(open_dir_at, 2);

/*
 * --- Opens `name` in the directory `dir` holds, never through a link: a link at the name is ELOOP. Close-on-exec, as `open` is. The program's own file is refused, EACCES, by any name. A name with "/", or "." or "..", is EINVAL.
 * ---@param dir integer a directory's descriptor, from `open_dir`
 * ---@param name string one name in it
 * ---@param flags integer the O_* flags, such as `O_RDONLY` or `O_WRONLY | O_CREAT | O_EXCL`
 * ---@param mode? integer the mode for a newly created file, default 0o644
 * ---@return integer|nil fd the descriptor, or nil on failure
 * ---@return string error what went wrong, when fd is nil
 * ---@return integer errno the error number, when fd is nil
 */
COSMIC_SYSCALL(openat, 4);

/*
 * --- Describes `name` in the directory `dir` holds, a link as itself. A name with "/", or "." or "..", is EINVAL.
 * ---@param dir integer a directory's descriptor, from `open_dir`
 * ---@param name string one name in it
 * ---@return Stat|nil stat the description, or nil on failure
 * ---@return string error what went wrong, when stat is nil
 * ---@return integer errno the error number, when stat is nil
 */
COSMIC_SYSCALL(fstatat, 2);

/*
 * --- Creates the directory `name` in the directory `dir` holds. A name with "/", or "." or "..", is EINVAL.
 * ---@param dir integer a directory's descriptor, from `open_dir`
 * ---@param name string one name in it
 * ---@param mode? integer the mode to create it with, default 0o755
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(mkdirat, 3);

/*
 * --- Moves `from` to `to`, both names in the directory `dir` holds, replacing `to` if it exists. A name with "/", or "." or "..", is EINVAL.
 * ---@param dir integer a directory's descriptor, from `open_dir`
 * ---@param from string the name to move
 * ---@param to string its new name
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(renameat, 3);

/*
 * --- Removes `name`, a file or a link, from the directory `dir` holds. A name with "/", or "." or "..", is EINVAL.
 * ---@param dir integer a directory's descriptor, from `open_dir`
 * ---@param name string one name in it
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(unlinkat, 2);

/*
 * --- Removes the empty directory `name` from the directory `dir` holds, never a link or a file (ENOTDIR). A name with "/", or "." or "..", is EINVAL.
 * ---@param dir integer a directory's descriptor, from `open_dir`
 * ---@param name string one name in it
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(rmdirat, 2);

/*
 * --- Removes the file, or the empty directory, that `fd` holds, by `path`, the name it was opened by, or else by the name it has now, wherever it was moved since. One name goes, and only while it is this file: another file put in its place stays (ESTALE), and a link in its place is not followed. A link above it in `path` is.
 * ---@param fd integer a descriptor of the file or directory
 * ---@param path string the path it was opened by
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(remove_held, 2);

/*
 * --- Makes `name`, in the directory `dir` holds, a symbolic link holding `target`. A name with "/", or "." or "..", is EINVAL.
 * ---@param target string the link's contents
 * ---@param dir integer a directory's descriptor, from `open_dir`
 * ---@param name string one name in it
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(symlinkat, 3);

/*
 * --- Sets a path's permission bits. The program's own file named through a
 * --- descriptor of it (/proc/self/fd/<n>, /dev/fd/<n>) is refused, EACCES.
 * ---@param path string the path to change
 * ---@param mode integer the permission bits to set
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(chmod, 2);

/*
 * --- Sets a path's owner and group, following a link at its last part. The program's own file named through a descriptor of it (/proc/self/fd/<n>, /dev/fd/<n>) is refused, EACCES.
 * ---@param path string the path to change
 * ---@param uid integer the user to own it, or -1 to leave its owner
 * ---@param gid integer the group to own it, or -1 to leave its group
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(chown, 3);

/*
 * --- A file of [`sys.linked_names`]: its name in the directory, and what
 * --- `lstat` says of it.
 * ---@class LinkedName
 * ---@field name string its name there
 * ---@field dev integer the device it is on
 * ---@field ino integer its inode
 * ---@field nlink integer how many names it has, 2 or more
 */

/*
 * --- What [`sys.linked_names`] found in a directory.
 * ---@class LinkedNames
 * ---@field dirs {string} the names of the directories in it
 * ---@field files {LinkedName} its files of more than one name
 * ---@field untold integer 0, or the errno of the first entry that is there but could not be described, as in a directory that may be read but not searched
 */

/*
 * --- Lists the directories in a directory, and its files that have more than one name (hard links), as `lstat` describes them; a symbolic link is neither. One call describes the whole directory and makes no table for a file of one name, so a walk of a large tree is cheap. A name of `skip` is left out unasked: asking a file another is mounted on may wait on that file system's server. An entry removed meanwhile is left out.
 * ---@param path string the directory to list
 * ---@param skip? {string:boolean} the names to leave out, each true
 * ---@return LinkedNames|nil found what it holds, or nil on failure
 * ---@return string error what went wrong, when found is nil
 * ---@return integer errno the error number, when found is nil
 */
COSMIC_SYSCALL(linked_names, 2);

/*
 * --- Lists a directory's entries, without `.` and `..`, each with what it is, as `lstat` names it (its `kind`): "link" for a symbolic link, which is never followed.
 * ---@param path string the directory to list
 * ---@return {string:Kind}|nil entries each entry's kind by its name, or nil on failure
 * ---@return string error what went wrong, when entries is nil
 * ---@return integer errno the error number, when entries is nil
 */
COSMIC_SYSCALL(readdir, 1);

/*
 * --- Returns the process's current directory.
 * ---@return string|nil path the directory, or nil on failure
 * ---@return string error what went wrong, when path is nil
 * ---@return integer errno the error number, when path is nil
 */
COSMIC_SYSCALL(getcwd, 0);

/*
 * --- Changes the process's current directory.
 * ---@param path string the directory to move to
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(chdir, 1);

/*
 * --- Resolves a path to an absolute one with no link and no `..` left.
 * ---@param path string the path to resolve
 * ---@return string|nil path the resolved path, or nil on failure
 * ---@return string error what went wrong, when path is nil
 * ---@return integer errno the error number, when path is nil
 */
COSMIC_SYSCALL(realpath, 1);

/*
 * --- Creates a fresh, empty directory from a template ending in six
 * --- literal `X` characters, which are replaced with characters that
 * --- make the name unique.
 * ---@param template string the path to create, ending in "XXXXXX"
 * ---@return string|nil path the created directory, or nil on failure
 * ---@return string error what went wrong, when path is nil
 * ---@return integer errno the error number, when path is nil
 */
COSMIC_SYSCALL(mkdtemp, 1);

/*
 * --- Returns the logical path that directly relaunches this program. For a
 * --- portable program this is the artifact path, not its cached native core.
 * ---@return string|nil path the relaunchable program path, or nil on failure
 * ---@return string error what went wrong, when path is nil
 * ---@return integer errno the error number, when path is nil
 */
COSMIC_SYSCALL(executable, 0);

/*
 * --- Returns the real path of the core this process runs: for a portable program the cached native core, which
 * --- `executable`'s artifact path is not. It opens nothing, so it leaves no descriptor behind (a relaunch's
 * --- `core_fd` is one, which a restriction's check of open descriptors refuses).
 * ---@return string|nil path the running core's path, or nil on failure
 * ---@return string error what went wrong, when path is nil
 * ---@return integer errno the error number, when path is nil
 */
COSMIC_SYSCALL(core_path, 0);

/*
 * --- Reads one environment variable.
 * ---@param name string the variable to read
 * ---@return string|nil value the value, or nil when it is not set
 */
COSMIC_SYSCALL(getenv, 1);

/*
 * --- Sets one variable of this process's environment, or unsets it where `value` is nil. A child started after with no environment of its own is handed it, and `getenv` and `environ` read it; one started before keeps what it had. The old value's bytes are written over in place first, so a reader of this process's memory (/proc/<pid>/environ, KERN_PROCARGS2) no longer finds it. A name that is empty or holds "=", or a name or value that holds a NUL, is EINVAL. Not safe beside another thread that reads the environment: cosmic runs Lua on one.
 * ---@param name string the variable to set
 * ---@param value? string its value, or nil to unset it
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(setenv, 2);

/*
 * --- Unsets one variable of this process's environment, as `setenv` does, but leaves its old bytes, so another program can still read what this one was started with.
 * ---@param name string the variable to unset
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(unsetenv, 1);

/*
 * --- Reads the whole environment as a name-to-value map.
 * ---@return {string:string} environment every variable the process has
 */
COSMIC_SYSCALL(environ, 0);

/*
 * --- Ends the process. It does not return.
 * ---@param status? integer the exit status, default 0
 */
COSMIC_SYSCALL(exit, 1);

/*
 * --- Returns the process's own identifier, asked of the kernel once and
 * --- asked again in the child of a fork.
 * ---@return integer pid the process identifier
 */
COSMIC_SYSCALL(getpid, 0);

/*
 * --- Returns the process group a process is in.
 * ---@param pid integer the process id, or 0 for this process; a negative one raises
 * ---@return integer|nil pgid the process group's identifier, or nil on failure
 * ---@return string error what went wrong, when pgid is nil
 * ---@return integer errno the error number, when pgid is nil
 */
COSMIC_SYSCALL(getpgid, 1);

/*
 * --- Returns the real user identifier the process runs as.
 * ---@return integer uid the user identifier
 */
COSMIC_SYSCALL(getuid, 0);

/*
 * --- Returns the effective user identifier the process runs as: the real
 * --- one, unless the program is setuid.
 * ---@return integer uid the effective user identifier
 */
COSMIC_SYSCALL(geteuid, 0);

/*
 * --- Returns the effective group identifier the process runs as: the real
 * --- one, unless the program is setgid.
 * ---@return integer gid the effective group identifier
 */
COSMIC_SYSCALL(getegid, 0);

/*
 * --- Returns the process identifier of this process's parent.
 * ---@return integer pid the parent's process identifier
 */
COSMIC_SYSCALL(getppid, 0);

/*
 * --- Returns the path of the program a process runs, as the kernel holds
 * --- it, whatever name the process was started with. macOS answers for any
 * --- user's process, Linux for this user's (EACCES for another's).
 * ---@param pid integer the process id; one that is not positive raises
 * ---@return string|nil path the program's path, or nil on failure
 * ---@return string error what went wrong, when path is nil
 * ---@return integer errno the error number, when path is nil: ESRCH or ENOENT for no such process
 */
COSMIC_SYSCALL(process_path, 1);

/*
 * --- Returns the process ids of all programs that run. On macOS only: on
 * --- Linux /proc has them.
 * ---@return {integer}|nil pids the process ids, in no order, or nil on failure
 * ---@return string error what went wrong, when pids is nil
 * ---@return integer errno the error number, when pids is nil: ENOSYS where it is not macOS
 */
COSMIC_SYSCALL(processes, 0);

/*
 * --- Returns the bytes that macOS keeps of a process's start, its
 * --- KERN_PROCARGS2: the count of its words, its program, its words and its
 * --- environment. On macOS only, as `processes`.
 * ---@param pid integer the process id; one that is not positive raises
 * ---@return string|nil bytes the bytes, or nil on failure
 * ---@return string error what went wrong, when bytes is nil
 * ---@return integer errno the error number, when bytes is nil: ENOSYS where it is not macOS
 */
COSMIC_SYSCALL(process_memory, 1);

/*
 * --- What macOS knows of a process.
 * ---@class ProcessAbout
 * ---@field parent integer the process id of its parent
 * ---@field group integer the number of its process group
 * ---@field ended boolean whether it has ended and its parent has not asked how
 * ---@field name string the name of its program, cut to 16 bytes
 * ---@field uid integer the number of its user
 * ---@field dir string|nil its directory, where this user may know it
 */

/*
 * --- Returns what the system knows of a process. On macOS only, as
 * --- `processes`.
 * ---@param pid integer the process id; one that is not positive raises
 * ---@return ProcessAbout|nil about what is known, or nil on failure
 * ---@return string error what went wrong, when about is nil
 * ---@return integer errno the error number, when about is nil: ESRCH for no such process, EPERM for one that this user may not ask about, ENOSYS where it is not macOS
 */
COSMIC_SYSCALL(process_about, 1);

/*
 * --- Starts a session with this process as its leader, and a process group
 * --- of its own, with no controlling terminal. It fails with EPERM where
 * --- the process already leads a process group.
 * ---@return integer|nil sid the new session's identifier (the process's own), or nil on failure
 * ---@return string error what went wrong, when sid is nil
 * ---@return integer errno the error number, when sid is nil
 */
COSMIC_SYSCALL(setsid, 0);

/*
 * --- Returns the real group identifier the process runs as.
 * ---@return integer gid the group identifier
 */
COSMIC_SYSCALL(getgid, 0);

/*
 * --- The supplementary groups the process runs with, in the order the
 * --- system keeps them, which may or may not hold the effective group
 * --- (macOS's does, first; Linux's does where it was given one). On
 * --- macOS they are the user's groups as directory services lists them,
 * --- which may be more than NGROUPS_MAX and do not follow a change
 * --- setgroups made. EINVAL where the list grew between the call's two
 * --- looks at it.
 * ---@return {integer}|nil groups each group's identifier, or nil on failure
 * ---@return string error what went wrong, when groups is nil
 * ---@return integer errno the error number, when groups is nil
 */
COSMIC_SYSCALL(getgroups, 0);

/*
 * --- Whether this process may be dumped, and its /proc files are its own user's to read and write (prctl's PR_GET_DUMPABLE): 1 where so, 0 where they are root's, 2 where a core dump would be root's alone. With `set`, 0 or 1, it is made so first. ENOSYS off Linux.
 * ---@param set? integer 0 or 1 to make it so, or nil to only ask
 * ---@return integer|nil dumpable 0, 1 or 2, or nil on failure
 * ---@return string error what went wrong, when dumpable is nil
 * ---@return integer errno the error number, when dumpable is nil
 */
COSMIC_SYSCALL(dumpable, 1);

/*
 * --- Sets the file mode creation mask, the permission bits a new file or
 * --- directory is made without, for this process and every child it
 * --- starts afterwards.
 * ---@param mask integer the permission bits to withhold, 0 to 0777
 * ---@return integer previous the mask before this call
 */
COSMIC_SYSCALL(umask, 1);

/*
 * --- A resource's limits, as `getrlimit` returns them and `setrlimit`
 * --- takes them. `math.maxinteger` stands for no limit (RLIM_INFINITY) on
 * --- every system, and a limit at or past it is returned as none.
 * ---@class Limits
 * ---@field soft integer the limit the system holds the process to
 * ---@field hard integer the most the soft limit may be raised to
 */

/*
 * --- The limits the process is held to on `resource`.
 * ---@param resource integer the resource, such as `RLIMIT_NOFILE`
 * ---@return Limits|nil limits the soft and hard limits, or nil on failure
 * ---@return string error what went wrong, when limits is nil
 * ---@return integer errno the error number, when limits is nil
 */
COSMIC_SYSCALL(getrlimit, 1);

/*
 * --- Holds the process, and every child it starts afterwards, to
 * --- `soft` on `resource`, with `hard` the most it may be raised to
 * --- again; `math.maxinteger` stands for no limit. The process starts
 * --- with RLIMIT_NOFILE's soft limit raised toward the hard one, as far
 * --- as 10240 (macOS's kern.maxfilesperproc, where that is lower), so
 * --- `getrlimit` returns the raised limit, not the one it was started
 * --- with; a program it starts is given that one back, until this sets
 * --- RLIMIT_NOFILE. A negative limit raises. A soft limit above the hard one is refused with EINVAL,
 * --- and a hard one raised without the privilege to with EPERM. The
 * --- system bounds RLIMIT_NOFILE besides: Linux refuses a limit past
 * --- fs.nr_open with EPERM; macOS bounds a soft limit, or a hard one
 * --- changed, by kern.maxfilesperproc (kern.maxfiles for root), and
 * --- may refuse one past it with EINVAL or hold the process to the
 * --- bound instead, a soft one of no limit included -- give its hard
 * --- limit back as `getrlimit` returns it, and a soft one below that
 * --- bound.
 * ---@param resource integer the resource, such as `RLIMIT_NOFILE`
 * ---@param soft integer the limit to hold the process to
 * ---@param hard integer the most the soft limit may be raised to
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(setrlimit, 3);

/*
 * --- Draws bytes from the operating system's entropy source, fit for a
 * --- key, token or nonce.
 * ---@param count integer how many bytes, 0 to 1 MiB
 * ---@return string|nil bytes the bytes, or nil on failure
 * ---@return string error what went wrong, when bytes is nil
 * ---@return integer errno the error number, when bytes is nil
 */
COSMIC_SYSCALL(entropy, 1);

/*
 * --- Makes the state of a xoshiro256** generator from a seed, by splitmix64.
 * ---@param seed integer the seed
 * ---@return {integer} state the four state words
 */
COSMIC_SYSCALL(rand_seed, 1);

/*
 * --- Draws the next 64 bits of a xoshiro256** generator.
 * ---@param state {integer} the four state words, which the call advances in place
 * ---@return integer bits the bits
 */
COSMIC_SYSCALL(rand_bits, 1);

/*
 * --- Draws `count` values from a xoshiro256** generator, as cosmic.rand's
 * --- seeded sources do. The generator is its four state words, an array
 * --- of four integers, which the call leaves as the draws advanced them. A value is what one single draw of that kind
 * --- would be, bit for bit. Raises for parameters the kind refuses: a
 * --- normal's mean and standard deviation must be finite and the latter not
 * --- negative; a gamma's shape and scale must be finite and positive.
 * ---@param state {integer} the four state words, which the call advances in place
 * ---@param kind integer 0 for floats on [0, 1), 1 for normal variates, 2 for gamma variates
 * ---@param count integer how many values, 0 to 1048576
 * ---@param first number the mean of a normal, the shape of a gamma, unused for a float
 * ---@param second number the standard deviation of a normal, the scale of a gamma, unused for a float
 * ---@return {number} values the values
 */
COSMIC_SYSCALL(rand_draw, 5);

/*
 * --- Replaces the process with another program. It returns only on failure.
 * ---@param path string the executable to run
 * ---@param argv {string} the arguments, the program's own name first
 * ---@param environment {string:string} the environment the program starts with
 * ---@param fds? {integer:integer} descriptors the program gets, by the number it sees them as, 0 to 255: each a descriptor of this process. Every other descriptor above 2 is closed in the program, and stays marked so after a failure. Without `fds`, the program has all that is not marked. After a failure, each number names again what it did. Refused, EBUSY, where a number names a database file a connection of this process holds a lock on; ENOSYS in WebAssembly
 * ---@return false ok false, since the call returns only on failure
 * ---@return string error what went wrong
 * ---@return integer errno the error number
 */
COSMIC_SYSCALL(execve, 4);

/*
 * --- Sends a signal to a process, or to a group when pid is negative.
 * ---@param pid integer the process id, negated for a process group
 * ---@param signal integer the signal number
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(kill, 2);

/*
 * --- How this process takes a signal, and, given `to`, sets it: "default" (the system's action, which for these ends the process) or "ignore". Answers the disposition it found, "caught" where a handler takes it. Only SIGHUP, SIGINT, SIGQUIT, SIGTERM, SIGUSR1 and SIGUSR2 are asked of; another signal is EINVAL. A signal a handler takes cannot be set, EBUSY, nor SIGHUP, SIGINT or SIGTERM while a signal guard is open ([`Signal.guard`]), whose close restores what its open found. A child is started with SIGINT and SIGTERM at their default, whatever this process does with them; it inherits an ignored SIGHUP, SIGQUIT, SIGUSR1 or SIGUSR2, as exec keeps an ignore.
 * ---@param signal integer the signal number
 * ---@param to? string "default" or "ignore", or nil to ask only
 * ---@return string|nil disposition what it was before this call: "default", "ignore" or "caught"; nil on failure
 * ---@return string error what went wrong, when disposition is nil
 * ---@return integer errno the error number, when disposition is nil
 */
COSMIC_SYSCALL(disposition, 2);

/*
 * --- A new descriptor for what `fd` names: the lowest one free, closed on exec.
 * ---@param fd integer the descriptor to copy
 * ---@return integer|nil copy the new descriptor, or nil on failure
 * ---@return string error what went wrong, when copy is nil
 * ---@return integer errno the error number, when copy is nil
 */
COSMIC_SYSCALL(dup, 1);

/*
 * --- Makes `to` name what `fd` names, closing what `to` named first. When `fd` is `to`, nothing changes, its close-on-exec flag included; otherwise `to` is left open across exec, as a process's standard descriptors are. Refused, EBUSY, where `to` names a database file a connection of this process holds a lock on, which the close would end.
 * ---@param fd integer the descriptor to copy
 * ---@param to integer the descriptor to make a copy of it
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(dup2, 2);

/*
 * --- A descriptor's own flags, `fcntl(fd, F_GETFD)`: FD_CLOEXEC is set
 * --- when it is closed on exec.
 * ---@param fd integer the descriptor to ask about
 * ---@return integer|nil flags the descriptor's flags, or nil on failure
 * ---@return string error what went wrong, when flags is nil
 * ---@return integer errno the error number, when flags is nil
 */
COSMIC_SYSCALL(fd_flags, 1);

/*
 * --- How many processors are online, at least one.
 * ---@return integer count the number of online processors
 */
COSMIC_SYSCALL(cpu_count, 0);

/*
 * --- How many bytes of memory macOS could give a process now without compressing or swapping another's: the pages its kernel counts free, those that hold files' contents, and those their owners marked purgeable, less the ones read ahead from files, which it counts free already (`host_statistics64`). An estimate: the kernel gives up a file's page in use less readily than the count supposes. EIO where the kernel call fails. On Linux the free pages and those of block buffers (`sysinfo`): no page cache, so less than /proc/meminfo's MemAvailable, the kernel's own estimate, which a caller that can read the file prefers; a sandbox's own /proc has none.
 * ---@return integer|nil bytes the memory available, or nil on failure
 * ---@return string error what went wrong, when bytes is nil
 * ---@return integer errno the error number, when bytes is nil
 */
COSMIC_SYSCALL(memory_available, 0);

/*
 * --- What this process's memory holds, in bytes, for a census of where it goes.
 * ---@class MemoryCensus
 * ---@field lua integer the bytes of the Lua state's objects, as `collectgarbage("count")` counts them
 * ---@field allocated integer the bytes the state's allocator holds for Lua: its objects and the buffers and external strings the count leaves out (a `table.concat`, a stream's read, a `gsub` result past the buffer's first block)
 * ---@field in_use integer the bytes of every block malloc has handed out and not had back, C's own with Lua's: mimalloc's main heap on Linux, the malloc zones' bytes in use on macOS
 * ---@field committed integer the bytes malloc holds from the kernel, used and free: mimalloc's committed memory on Linux, the malloc zones' allocated bytes on macOS; more than in_use by the free space in its pages, and it may count pages committed but not yet touched
 * ---@field resident integer the process's resident bytes: /proc/self/statm on Linux, the task's resident size on macOS: malloc's touched pages with code, stacks and mapped files
 */

/*
 * --- Where this process's memory goes: the Lua objects, the allocator's blocks for Lua, every block malloc holds, malloc's committed memory (each a larger whole than the one before) and the resident set. EIO where the resident set or malloc's pages cannot be read.
 * ---@return MemoryCensus|nil census the five counts, or nil on failure
 * ---@return string error what went wrong, when census is nil
 * ---@return integer errno the error number, when census is nil
 */
COSMIC_SYSCALL(memory_census, 0);

/*
 * --- Sets mimalloc's purge delay on Linux, in milliseconds, for the rest of this process and the copies it forks: how long a freed page waits before it is handed back to the kernel (mimalloc's arena pages wait four times that, and until it next collects). The core sets 0 at start unless MIMALLOC_PURGE_DELAY names one, so the copies a build forks share no freed page they would copy, and a program a process starts begins at that again. A process whose freed pages are soon taken again (a test worker) spends less in the kernel at 10 than at 0: each page handed back is faulted in and zeroed again when next taken. A delay below 0 or past an hour (3600000) raises. ENOSYS on a system whose malloc has no such delay (macOS's keeps its own).
 * ---@param ms integer the delay, 0 to 3600000
 * ---@return integer|nil previous the delay before this call, or nil on failure
 * ---@return string error what went wrong, when previous is nil
 * ---@return integer errno the error number, when previous is nil
 */
COSMIC_SYSCALL(purge_delay, 1);

/*
 * --- The processor's features the core's own and vendored code may choose code by, each by the name Linux's /proc/cpuinfo lists it under, in byte order: on x86_64 those cosmic dispatches on, from cpuid ("aes", "avx2", "avx512f", "pclmulqdq" and the like), with "osxsave" (cpuid's OSXSAVE), "xcr0_ymm" (`avx` with XCR0's AVX state) and "xcr0_zmm" (`avx512f` with XCR0's AVX-512 state), which /proc/cpuinfo does not list, "xsave" (cpuid's XSAVE) and "genuine_intel" (cpuid's vendor GenuineIntel, which /proc/cpuinfo writes as its vendor_id); on aarch64 "aes", "asimd", "crc32", "pmull", "sha2" and "sha512", from the auxiliary vector's hardware capabilities on Linux and sysctlbyname's hw.optional names on Darwin. Those this processor lacks are left out, and every one on any other machine.
 * ---@return {string} features the features this processor has
 */
COSMIC_SYSCALL(cpu_features, 0);

/*
 * --- The host as `uname(2)` names it: raw values, unnormalized, for a
 * --- caller to map onto its own host names.
 * ---@class Uname
 * ---@field sysname string the kernel name: "Linux", "Darwin"
 * ---@field machine string the machine: "x86_64", "aarch64", "arm64"
 * ---@field release string the kernel's release, as /proc/sys/kernel/osrelease reads less its newline: "6.18.44-fc-v64"
 * ---@field version string the kernel's version, as /proc/sys/kernel/version reads less its newline: "#1 SMP PREEMPT_DYNAMIC ..."; Darwin's names its build
 */

/*
 * --- The host's kernel name, release, version and machine, as `uname(2)` reports them.
 * ---@return Uname|nil uname the four names, or nil on failure
 * ---@return string error what went wrong, when uname is nil
 * ---@return integer errno the error number, when uname is nil
 */
COSMIC_SYSCALL(uname, 0);

/*
 * --- One IPv4 or IPv6 address of one of the host's interfaces.
 * ---@class InterfaceAddress
 * ---@field name string the interface's name: "lo0", "en0"
 * ---@field family string "ipv4" or "ipv6"
 * ---@field address string the address in numeric form, as `inet_ntop` writes it, with no zone: a link-local IPv6 address comes without the interface index Darwin's kernel writes into its second group
 * ---@field prefix integer how many leading one bits the address's netmask has, 0 where the interface reports no netmask
 * ---@field up boolean whether the interface is up (IFF_UP)
 * ---@field loopback boolean whether the interface is a loopback one (IFF_LOOPBACK)
 */

/*
 * --- The IPv4 and IPv6 addresses of the host's interfaces, as `getifaddrs(3)` lists them, in its order; an entry of another family (a link-layer address) is left out. Darwin only: elsewhere ENOSYS. Linux's `getifaddrs` asks the kernel over a netlink socket, which a sandboxed process's filter may refuse, so a caller there reads /proc/self/net instead (as the sandbox relay does).
 * ---@return {InterfaceAddress}|nil addresses every address, or nil on failure
 * ---@return string error what went wrong, when addresses is nil
 * ---@return integer errno the error number, when addresses is nil: ENOSYS off Darwin
 */
COSMIC_SYSCALL(getifaddrs, 0);

/*
 * --- Reads a clock, in nanoseconds.
 * ---@param clock integer one of `CLOCK_REALTIME`, `CLOCK_MONOTONIC`, `CLOCK_PROCESS_CPUTIME_ID` or `CLOCK_THREAD_CPUTIME_ID`
 * ---@return integer|nil nanoseconds the reading, or nil on failure
 * ---@return string error what went wrong, when nanoseconds is nil
 * ---@return integer errno the error number, when nanoseconds is nil
 */
COSMIC_SYSCALL(clock_gettime, 1);

/*
 * --- Opens a span of the profile COSMIC_PROFILE takes: until it closes, each sample stands under it, and its close adds its wall and CPU time to its total. A span opened while another is open stands under that one.
 * ---@param name string the span's name
 * ---@return integer token what `profile_span_close` takes, a number no other span of the process gets: 0 where no profile is taken or 32 spans are open
 */
COSMIC_SYSCALL(profile_span_open, 1);

/*
 * --- Closes the span of the profile that `token` names, and every span opened after it that is open still. A token of 0, or of a span closed already, closes nothing.
 * ---@param token integer what `profile_span_open` answered
 * ---@return boolean closed whether a span closed
 */
COSMIC_SYSCALL(profile_span_close, 1);

/*
 * --- Sleeps for a number of nanoseconds, resuming after a signal.
 * ---@param nanoseconds integer how long to sleep
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(nanosleep, 1);

/*
 * --- The symbolic name of an errno, the name C's errno header gives it: the
 * --- third slot of a failure is this OS's number (`EAGAIN` is 11 on
 * --- Linux and 35 on macOS), and its name is the same on both. On
 * --- Linux, where `EOPNOTSUPP` and `ENOTSUP` share a number, it is
 * --- named `EOPNOTSUPP`.
 * ---@param number integer the errno
 * ---@return string|nil name its name, or nil for a number cosmic's errno table holds no entry for
 */
COSMIC_SYSCALL(errno_name, 1);

/*
 * --- What an errno says: the text a failure's second slot carries for
 * --- it, the same words on every OS (musl's), where libc's `strerror`
 * --- would return each OS's own.
 * ---@param number integer the errno
 * ---@return string message its message, "No error information" for a number with none
 */
COSMIC_SYSCALL(errno_message, 1);

/*
 * --- Says whether a descriptor is a terminal.
 * ---@param fd integer the descriptor to ask about
 * ---@return boolean tty true when the descriptor is a terminal
 */
COSMIC_SYSCALL(isatty, 1);

/*
 * --- The path of the terminal a descriptor is open on, such as a pty slave's /dev/ttys003 or /dev/pts/3.
 * ---@param fd integer the descriptor to ask about
 * ---@return string|nil name the terminal's path, or nil on failure (ENOTTY for a descriptor that is no terminal)
 * ---@return string error what went wrong, when name is nil
 * ---@return integer errno the error number, when name is nil
 */
COSMIC_SYSCALL(ttyname, 1);

/*
 * --- A newly opened pseudo-terminal; both descriptors are close-on-exec,
 * --- blocking, and owned by the caller. Close both when finished.
 * ---@class Pty
 * ---@field master integer the relay's descriptor
 * ---@field slave integer the program's terminal descriptor
 */

/*
 * --- Opens and unlocks a fresh pseudo-terminal without acquiring it as a
 * --- controlling terminal. It requires access to the host's pty devices.
 * ---@return Pty|nil pty the pair, or nil on failure
 * ---@return string error what went wrong, when pty is nil
 * ---@return integer errno the error number, when pty is nil
 */
COSMIC_SYSCALL(openpty, 0);

/*
 * --- Saves this terminal's state as opaque bytes for tcsetattr. The state
 * --- is local to this host and core; do not persist it or edit its bytes.
 * ---@param fd integer the terminal descriptor
 * ---@return string|nil state the saved state, or nil on failure
 * ---@return string error what went wrong, when state is nil
 * ---@return integer errno the error number, when state is nil
 */
COSMIC_SYSCALL(tcgetattr, 1);

/*
 * --- Restores a state from tcgetattr immediately, without flushing queues.
 * ---@param fd integer the terminal descriptor
 * ---@param state string the opaque state from tcgetattr on this host
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(tcsetattr, 2);

/*
 * --- Sets raw mode immediately: bytes pass without echo, canonical line
 * --- processing, signal characters or output translation. Save first with
 * --- tcgetattr and restore with tcsetattr when finished. With
 * --- `line_ends` "kept", what the terminal does to them stays: Enter reads as
 * --- a newline, and a newline that is written begins a row.
 * ---@param fd integer the terminal descriptor
 * ---@param line_ends? string "raw" or "kept", default "raw"
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(tcraw, 2);

/*
 * --- Stops the echo of what is typed, immediately. The terminal still does
 * --- the keys that edit a line, and Ctrl-C, but not Ctrl-Z and Ctrl-\, which
 * --- would leave the echo off. Save first with
 * --- tcgetattr and restore with tcsetattr when finished. With `unit` "keys"
 * --- each key comes as it is typed, and none of them edits.
 * ---@param fd integer the terminal descriptor
 * ---@param unit? string "line" or "keys", default "line"
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(tcsilent, 2);

/*
 * --- Discards pending terminal data: both queues, or one.
 * ---@param fd integer the terminal descriptor
 * ---@param queue? string "input" (typed, not yet read), "output" (written, not yet sent) or "both", default "both"
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(tcflush, 2);

/*
 * --- A terminal's dimensions, measured in character cells.
 * ---@class WindowSize
 * ---@field rows integer the number of rows
 * ---@field columns integer the number of columns
 */

/*
 * --- Reads the terminal's window size.
 * ---@param fd integer the terminal descriptor
 * ---@return WindowSize|nil size the dimensions, or nil on failure
 * ---@return string error what went wrong, when size is nil
 * ---@return integer errno the error number, when size is nil
 */
COSMIC_SYSCALL(winsize, 1);

/*
 * --- Sets the terminal's size, notifying its foreground process group
 * --- with SIGWINCH. Dimensions outside 0..65535 raise.
 * ---@param fd integer the terminal descriptor
 * ---@param rows integer the number of rows
 * ---@param columns integer the number of columns
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(setwinsize, 3);

/*
 * --- Starts a session and makes fd its controlling terminal. A refused
 * --- ioctl can leave the new session in place; call only in a pre-exec
 * --- trampoline, whose failure ends that child. A session leader fails.
 * ---@param fd integer the terminal descriptor
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(controlling_terminal, 1);


/*
 * --- Creates a symbolic link at `path` pointing at `target`. `target`
 * --- is stored verbatim and is never resolved.
 * ---@param target string the link's contents
 * ---@param path string the link to create
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(symlink, 2);

/*
 * --- Makes `path` another name for the file `existing` names: a hard link, which shares its inode and its bytes. A link at the last part of `existing` is itself linked, not followed. A different file system is EXDEV; a name already there is EEXIST.
 * ---@param existing string the file to give another name
 * ---@param path string the new name
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(link, 2);

/*
 * --- Sets the owner and group of the link at `path` itself, as `chown` does the file a path leads to; a link at the last part is not followed.
 * ---@param path string the path to change
 * ---@param uid integer the user to own it, or -1 to leave its owner
 * ---@param gid integer the group to own it, or -1 to leave its group
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(lchown, 3);

/*
 * --- Reads a symbolic link's target.
 * ---@param path string the link to read
 * ---@return string|nil target the link's contents, or nil on failure
 * ---@return string error what went wrong, when target is nil
 * ---@return integer errno the error number, when target is nil
 */
COSMIC_SYSCALL(readlink, 1);

/*
 * --- Reads the target of the symbolic link `name` in the directory `dir` holds. Anything but a link at the name is EINVAL, and so is a name with "/", or "." or "..".
 * ---@param dir integer a directory's descriptor, from `open_dir`
 * ---@param name string one name in it
 * ---@return string|nil target the link's contents, or nil on failure
 * ---@return string error what went wrong, when target is nil
 * ---@return integer errno the error number, when target is nil
 */
COSMIC_SYSCALL(readlinkat, 2);

/*
 * --- Sets a path's access time, modification time, or both, each as
 * --- whole seconds since the epoch and the nanoseconds after them, the
 * --- shape a Stat reports (`mtime`, `mtime_ns`). Nil seconds leave that
 * --- time as it is; nil nanoseconds are 0, and nanoseconds outside
 * --- [0, 1e9), or given without seconds, raise, as naming neither time
 * --- does. The link itself is changed, not its target. The program's own
 * --- file named through a descriptor of it is refused, EACCES.
 * ---@param path string the path to change
 * ---@param atime_s? integer the access time's seconds, or nil to keep it
 * ---@param atime_ns? integer the nanoseconds after atime_s, default 0
 * ---@param mtime_s? integer the modification time's seconds, or nil to keep it
 * ---@param mtime_ns? integer the nanoseconds after mtime_s, default 0
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(utimensat, 5);

/*
 * --- Sets the access time, modification time, or both of the file a
 * --- descriptor is open on, whatever its name has become, each given as
 * --- [`cosmic.sys.utimensat`] takes it. A later write through the
 * --- descriptor moves the modification time on.
 * ---@param fd integer the descriptor of the file
 * ---@param atime_s? integer the access time's seconds, or nil to keep it
 * ---@param atime_ns? integer the nanoseconds after atime_s, default 0
 * ---@param mtime_s? integer the modification time's seconds, or nil to keep it
 * ---@param mtime_ns? integer the nanoseconds after mtime_s, default 0
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(futimens, 5);

/*
 * --- Flushes a descriptor's data and metadata to storage.
 * ---@param fd integer the descriptor to flush
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(fsync, 1);

/*
 * --- Requests Darwin's F_FULLFSYNC: flush the file and ask the device
 * --- to flush its write cache. The device may not honor that request;
 * --- success is not proof of physical durability. A filesystem that
 * --- cannot perform it returns its error. ENOSYS off Darwin, with no
 * --- fallback to fsync; [`cosmic.sys.fsync`] retains its ordinary contract.
 * ---@param fd integer the descriptor to flush
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(full_fsync, 1);

/*
 * --- Sets a descriptor's file to exactly `length` bytes, cutting it
 * --- short or extending it with zero bytes.
 * ---@param fd integer the descriptor, open for writing
 * ---@param length integer the size to set, not negative
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(ftruncate, 2);

/*
 * --- Sets the permission bits of the file a descriptor is open on, as `fchmod(2)` does: the file the descriptor holds, whatever its name has become. A descriptor from [`cosmic.sys.openat`] opened on a name, read only, is enough.
 * ---@param fd integer the descriptor of the file
 * ---@param mode integer the permission bits to set, 0 to 0xfff
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(fchmod, 2);

/*
 * --- Sets the permission bits of the regular file `name` in the directory `dir`, a link at the name never followed: the file is reached with no read or write access asked, so a file whose mode is 0 can be changed by its owner. A link at the name is ELOOP, a directory EISDIR, any other file that is not regular EINVAL, and the program's own file EACCES.
 * ---@param dir integer a descriptor from [`cosmic.sys.open_dir`]
 * ---@param name string one name in that directory
 * ---@param mode integer the permission bits to set, 0 to 0xfff
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(chmodat, 3);

/*
 * --- Locks the file a descriptor is open on, as `flock(2)` does: the
 * --- lock belongs to the open file, so another open of the same file,
 * --- in this process or another, is refused a lock that conflicts with
 * --- it, and it is released when every descriptor of that open is
 * --- closed -- when the process ends, too. "exclusive" conflicts with
 * --- every other lock, "shared" only with an exclusive one, and
 * --- "unlock" releases what this open holds. A conflicting lock is
 * --- waited for until `timeout_ms` has passed, "Operation timed out",
 * --- or the innermost open `Signal.guard` catches SIGHUP, SIGINT or SIGTERM, "Interrupted system
 * --- call", each seen within a tenth of a second. Over NFS or SMB, an
 * --- exclusive lock needs a descriptor open for writing.
 * ---@param fd integer the descriptor, open on the file to lock
 * ---@param how string "exclusive", "shared" or "unlock"
 * ---@param timeout_ms? integer how long to wait, in milliseconds, from 0 (the default: ask once); -1 for no limit
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(flock, 3);

/*
 * --- Which process holds an fcntl lock (`F_SETLK`, the kind SQLite takes) on the bytes `start` to `start + length` of the file `fd` is open on that a write lock there would wait for: `fcntl(F_GETLK)`. 0 where none does, and -1 where the holder is an open file description's lock (Linux's `F_OFD_SETLK`), which no one process owns. This process's own locks are never named, since none of them excludes another of its own. A `length` of 0 reaches to the end of the file, however far it grows. Beware closing `fd`: closing any descriptor of a file drops every fcntl lock this process holds on it, those another descriptor (a SQLite connection's) took included, so a caller that asks of a file it also has open elsewhere keeps the descriptor open.
 * ---@param fd integer the descriptor, open on the file to ask about
 * ---@param start integer the first byte, from the file's start
 * ---@param length integer how many bytes, 0 for all from `start` on
 * ---@return integer|nil pid the holder's process id, 0 for none or -1 for an open file description's lock; nil on failure
 * ---@return string error what went wrong, when pid is nil
 * ---@return integer errno the error number, when pid is nil
 */
COSMIC_SYSCALL(lock_holder, 3);

/*
 * --- Takes or releases an fcntl lock on the bytes `start` to `start + length` of a file, for the open file that `fd` is of: F_OFD_SETLK. It
 * --- excludes an fcntl lock of another process, such as SQLite's, as `F_SETLK` does, and also one of another open of the file in this process.
 * --- Only the close of this open file, or "unlock", releases it. It is never waited for: EAGAIN if another lock is in the way. An exclusive lock needs a descriptor open for
 * --- writing and a shared one a descriptor open for reading, EBADF otherwise. ENOSYS in a web page.
 * ---@param fd integer the descriptor, open on the file to lock
 * ---@param how string "exclusive", "shared" or "unlock", or "test", which takes none: EAGAIN if another has a lock there, this process's own of `F_SETLK` included
 * ---@param start integer the first byte, from the file's start
 * ---@param length integer how many bytes, 0 for all from `start` on
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(lock_bytes, 4);

/*
 * --- How a `flock` of the file `fd` is open on stands to fcntl locks, SQLite's among them: "apart" where the two are kept apart, so neither excludes the other, as Linux keeps them on a local filesystem; "shared" where they are in one list, and a whole-file flock conflicts with an fcntl lock of another owner, even another open of this same process -- as Darwin and the BSDs keep them, and as Linux's clients of SMB, and of NFS but where it is mounted with local_lock "flock" or "all", make a flock a whole-file fcntl lock.
 * ---@param fd integer the descriptor, open on the file to ask about
 * ---@return string|nil kind "apart" or "shared", or nil on failure
 * ---@return string error what went wrong, when kind is nil
 * ---@return integer errno the error number, when kind is nil
 */
COSMIC_SYSCALL(flock_kind, 1);

/*
 * --- Whether this process may reach `path` as `mode` asks: 0 for only
 * --- that it exists, else R_OK, W_OK and X_OK or'd together. It is
 * --- asked with the effective ids, as `execvp` and `open` ask, and
 * --- follows a link. A refusal is a failure, EACCES its errno.
 * ---@param path string the path to ask about
 * ---@param mode integer 0, or R_OK, W_OK and X_OK or'd together
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(access, 2);

/*
 * --- The two ends of a new pipe, each closed on exec.
 * ---@class Pipe
 * ---@field reader integer the end to read from
 * ---@field writer integer the end to write to
 */

/*
 * --- Makes a pipe whose ends are both closed on exec. Either end can be handed to a child as one of its standard streams, which `spawn` copies into place without close-on-exec.
 * ---@return Pipe|nil pipe the two ends, or nil on failure
 * ---@return string error what went wrong, when pipe is nil
 * ---@return integer errno the error number, when pipe is nil
 */
COSMIC_SYSCALL(pipe, 0);

/*
 * --- Makes a named pipe at `path`, with the permission bits `mode` less
 * --- the umask.
 * ---@param path string the pipe to make
 * ---@param mode? integer its permission bits, default 0o644
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(mkfifo, 2);

/*
 * --- Turns a descriptor's nonblocking mode on or off: on, a read or write
 * --- that would wait fails with EAGAIN instead. The mode belongs to the
 * --- open file, so every descriptor duplicated from it shares it.
 * ---@param fd integer the descriptor
 * ---@param on boolean true for nonblocking reads and writes
 * ---@return boolean ok false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(set_nonblocking, 2);

/*
 * --- An open file's status flags, `fcntl(fd, F_GETFL)`: O_NONBLOCK is set
 * --- while `set_nonblocking` has it on, so a caller can put the mode back
 * --- as it found it. The flags belong to the open file, which every
 * --- descriptor duplicated from it shares.
 * ---@param fd integer the descriptor to ask about
 * ---@return integer|nil flags the open file's status flags, or nil on failure
 * ---@return string error what went wrong, when flags is nil
 * ---@return integer errno the error number, when flags is nil
 */
COSMIC_SYSCALL(fd_status, 1);

/*
 * --- Waits until one of the descriptors is ready or the timeout passes,
 * --- and returns what happened to each, 0 for one not ready. A
 * --- descriptor of -1 is not watched and gets 0, one below -1 raises,
 * --- and one not open gets POLLNVAL. A descriptor given more than once
 * --- is watched once, for every event its entries want, and each entry
 * --- gets only its own events (and POLLERR, POLLHUP, POLLNVAL), on
 * --- every system alike. A signal ends the wait early, as
 * --- though nothing were ready. There is no count the call itself
 * --- refuses: the kernel refuses more distinct descriptors than
 * --- RLIMIT_NOFILE's soft limit (at most OPEN_MAX on macOS) with EINVAL;
 * --- `setrlimit` raises it.
 * ---@param fds {integer} the descriptors to watch
 * ---@param events {integer} the POLL* mask wanted for each descriptor
 * ---@param timeout_ms integer how long to wait, -1 for no limit
 * ---@return {integer}|nil revents the POLL* mask that happened for each descriptor, or nil on failure
 * ---@return string error what went wrong, when revents is nil
 * ---@return integer errno the error number, when revents is nil
 */
COSMIC_SYSCALL(poll, 3);

/*
 * --- A new epoll instance, closed on exec, numbered 256 or above where the descriptor limit allows (above the low numbers a program's own descriptors take), for a caller that watches many descriptors and would not hand them all to `poll` on every wait: Linux only, ENOSYS elsewhere. An instance is shared with a child that forks, which then changes the parent's set: a caller that may fork makes one of its own in the child.
 * ---@return integer|nil fd the instance's descriptor, or nil on failure
 * ---@return string error what went wrong, when fd is nil
 * ---@return integer errno the error number, when fd is nil
 */
COSMIC_SYSCALL(epoll_create, 0);

/*
 * --- Adds `fd` to the set of the epoll instance `epfd` ("add"), changes what it is watched for ("mod"), or takes it out ("del"): watched for the POLL* events of `events` (POLLIN, POLLOUT, POLLPRI, POLLRDHUP, POLLRDNORM, POLLRDBAND, POLLWRNORM, POLLWRBAND, POLLMSG; POLLERR and POLLHUP always), level-triggered, as `poll` watches. `tag` (0 to 2^32-1) comes back with each of its events, so a caller tells the descriptor it added from one of the same number added before and closed without a "del", whose events the instance may still report: it keeps a descriptor until the file it named is closed everywhere, a copy in a child included. A regular file or a directory is refused, EPERM, which `poll` reports ready instead; a descriptor not open, EBADF; one added twice, EEXIST; "mod" or "del" of one not in the set, ENOENT. ENOSYS but on Linux.
 * ---@param epfd integer the instance, from `epoll_create`
 * ---@param op string "add", "mod" or "del"
 * ---@param fd integer the descriptor
 * ---@param events integer the POLL* mask to watch for ("del" reads none)
 * ---@param tag integer a number that comes back with the descriptor's events
 * ---@return boolean ok true on success, false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(epoll_ctl, 5);

/*
 * --- Waits until a descriptor of the epoll instance `epfd`'s set is ready, at most `timeout_ms` (-1 for no limit), and returns three numbers for each ready one, in a flat list: the descriptor, the tag it was added with, and the POLL* mask of what happened (POLLERR and POLLHUP among them, unasked). At most 256 descriptors at once; the rest stay ready for the next wait. A signal ends the wait early, with an empty list, as `poll`'s does. ENOSYS but on Linux.
 * ---@param epfd integer the instance, from `epoll_create`
 * ---@param timeout_ms integer how long to wait, -1 for no limit
 * ---@return {integer}|nil ready descriptor, tag and mask of each ready descriptor, or nil on failure
 * ---@return string error what went wrong, when ready is nil
 * ---@return integer errno the error number, when ready is nil
 */
COSMIC_SYSCALL(epoll_wait, 2);

/*
 * --- A new queue of the changes of files, closed on exec, for [`cosmic.watch`]: an inotify instance on Linux, a kqueue on macOS. It polls readable once a file that `watch_add` gave it changes. A sandbox that shows more names than it grants refuses it, ENOSYS.
 * ---@return integer|nil fd the queue's descriptor, or nil on failure
 * ---@return string error what went wrong, when fd is nil
 * ---@return integer errno the error number, when fd is nil
 */
COSMIC_SYSCALL(watch_open, 0);

/*
 * --- Has the queue `fd` tell of the file, directory or link at `path`, whatever name it has later; a link at the end is watched itself. Where `whole` is true it tells of each change: of a file's bytes and mode, of the names in a directory, and of the bytes and modes of the files in it but where WATCH_FILES_APART is 1. Else only that it was moved or removed. One that is added again keeps its number on Linux, and tells of what either asked.
 * ---@param fd integer the queue, from `watch_open`
 * ---@param path string what to watch
 * ---@param whole boolean whether to tell of each change
 * ---@return integer|nil id its number in the queue, above 0, or nil on failure
 * ---@return string error what went wrong, when id is nil
 * ---@return integer errno the error number, when id is nil
 */
COSMIC_SYSCALL(watch_add, 3);

/*
 * --- Takes `id` out of the queue `fd`. What is queued of it already is still told.
 * ---@param fd integer the queue, from `watch_open`
 * ---@param id integer the number, from `watch_add`
 * ---@return boolean ok true on success, false on failure
 * ---@return string error what went wrong, when ok is false
 * ---@return integer errno the error number, when ok is false
 */
COSMIC_SYSCALL(watch_remove, 2);

/*
 * --- What changed since the last read of the queue `fd`, without a wait: the number of each file that did, below 0 where the file itself was moved, removed or given another mode. A number can come more than once, and one that was taken out can still come. 0 says that the system lost count, and any of them may have changed.
 * ---@param fd integer the queue, from `watch_open`
 * ---@return {integer}|nil ids the numbers, none where nothing changed, or nil on failure
 * ---@return string error what went wrong, when ids is nil
 * ---@return integer errno the error number, when ids is nil
 */
COSMIC_SYSCALL(watch_read, 1);

/*
 * --- The numbers the calls above take and give back. They come from
 * --- this libc, so nothing above the table carries a platform's own.
 * ---@class Constants
 * ---@field O_RDONLY integer open for reading
 * ---@field O_WRONLY integer open for writing
 * ---@field O_RDWR integer open for both
 * ---@field O_CREAT integer create the file when it is missing
 * ---@field O_EXCL integer with O_CREAT, refuse an existing file
 * ---@field O_TRUNC integer empty the file on open
 * ---@field O_APPEND integer every write goes to the end
 * ---@field O_NOFOLLOW integer refuse a path whose last part is a link
 * ---@field O_NONBLOCK integer never wait: open a named pipe with no writer, read what is there
 * ---@field O_NOCTTY integer never make a terminal opened the controlling one
 * ---@field R_OK integer for `access`: may read it
 * ---@field W_OK integer for `access`: may write it
 * ---@field X_OK integer for `access`: may run it, or search it as a directory
 * ---@field FD_CLOEXEC integer in `fd_flags`: closed on exec
 * ---@field SEEK_SET integer seek from the start
 * ---@field SEEK_CUR integer seek from where the descriptor is
 * ---@field SEEK_END integer seek from the end
 * ---@field CLOCK_REALTIME integer the wall clock, which can step
 * ---@field CLOCK_MONOTONIC integer a clock that only moves forward
 * ---@field CLOCK_PROCESS_CPUTIME_ID integer the CPU time of every thread of this process, which a sleep or another process's load does not advance
 * ---@field CLOCK_THREAD_CPUTIME_ID integer the CPU time of the calling thread alone
 * ---@field ENOENT integer there is no such file
 * ---@field EEXIST integer the name is already taken
 * ---@field EACCES integer permission was refused
 * ---@field EAFNOSUPPORT integer the socket address family is not supported
 * ---@field EPROTONOSUPPORT integer the socket protocol is not supported
 * ---@field EINTR integer a signal arrived first
 * ---@field EISDIR integer it is a directory
 * ---@field ENOTDIR integer it is not a directory
 * ---@field ENOTEMPTY integer the directory still holds entries
 * ---@field ECONNREFUSED integer nothing listens at the address a connection was asked of
 * ---@field ECONNRESET integer the peer reset the connection
 * ---@field ENETUNREACH integer no route leads to the network
 * ---@field EHOSTUNREACH integer no route leads to the host
 * ---@field ETIMEDOUT integer the peer did not answer in the time the system gives
 * ---@field EAGAIN integer nothing is ready yet
 * ---@field EPIPE integer the other end is gone
 * ---@field EXDEV integer the two paths are on different filesystems
 * ---@field ECHILD integer there is no child to wait for
 * ---@field ESRCH integer there is no such process or group
 * ---@field EBADF integer the descriptor is not open
 * ---@field ENOSYS integer this platform has no such call
 * ---@field EOPNOTSUPP integer the kernel has the call but it is turned off
 * ---@field EPERM integer the call is not permitted, as a seccomp filter refuses one
 * ---@field ENOMEM integer the kernel had no memory for the call, or no room for one more mapping
 * ---@field ENOSPC integer no room is left, as when no more user namespaces may be made
 * ---@field EINVAL integer an argument is invalid, such as a path holding a NUL byte
 * ---@field EMFILE integer no descriptor is free below RLIMIT_NOFILE's soft limit
 * ---@field ELOOP integer a link was met where none may be, or too many links were followed
 * ---@field SIGHUP integer the terminal hung up
 * ---@field SIGINT integer interrupt, as from a terminal
 * ---@field SIGQUIT integer quit, as from a terminal
 * ---@field SIGKILL integer force termination
 * ---@field SIGPIPE integer a write to a pipe nobody reads
 * ---@field SIGTERM integer request termination
 * ---@field SIGUSR1 integer the first user-defined signal
 * ---@field SIGUSR2 integer the second user-defined signal
 * ---@field SIGWINCH integer the terminal's window changed size
 * ---@field POLLIN integer for `poll`: there is data to read, or a connection to accept
 * ---@field POLLOUT integer for `poll`: a write would not wait
 * ---@field POLLERR integer for `poll`: the descriptor is in error
 * ---@field POLLHUP integer for `poll`: the other end hung up
 * ---@field POLLNVAL integer for `poll`: the descriptor is not open
 * ---@field POLLRDHUP integer for `poll`: a stream socket's peer has ended what it sends (closed, or shut down its writing), seen behind bytes still unread, which bytes alone do not show; 0 where the system has none (macOS), whose POLLHUP says it
 * ---@field RLIMIT_NOFILE integer for `getrlimit` and `setrlimit`: one more than the highest descriptor the process may open
 * ---@field RLIMIT_FSIZE integer for `getrlimit` and `setrlimit`: the most bytes of a file the process may write
 * ---@field RLIMIT_CPU integer for `getrlimit` and `setrlimit`: the CPU seconds the process may spend before SIGXCPU
 * ---@field RLIMIT_CORE integer for `getrlimit` and `setrlimit`: the most bytes of a core dump the process may write, 0 for none
 * ---@field RLIMIT_NPROC integer for `getrlimit` and `setrlimit`: the most processes and threads the process's user may have, counted per user namespace from Linux 5.17
 * ---@field WATCH_FILES_APART integer 1 where a directory that `watch_add` watches does not tell of the files in it (macOS), else 0
 */
COSMIC_CONSTANT(O_RDONLY)
COSMIC_CONSTANT(O_WRONLY)
COSMIC_CONSTANT(O_RDWR)
COSMIC_CONSTANT(O_CREAT)
COSMIC_CONSTANT(O_EXCL)
COSMIC_CONSTANT(O_TRUNC)
COSMIC_CONSTANT(O_APPEND)
COSMIC_CONSTANT(O_NOFOLLOW)
COSMIC_CONSTANT(O_NONBLOCK)
COSMIC_CONSTANT(O_NOCTTY)
COSMIC_CONSTANT(R_OK)
COSMIC_CONSTANT(W_OK)
COSMIC_CONSTANT(X_OK)
COSMIC_CONSTANT(FD_CLOEXEC)
COSMIC_CONSTANT(SEEK_SET)
COSMIC_CONSTANT(SEEK_CUR)
COSMIC_CONSTANT(SEEK_END)
COSMIC_CONSTANT(CLOCK_REALTIME)
COSMIC_CONSTANT(CLOCK_MONOTONIC)
COSMIC_CONSTANT(CLOCK_PROCESS_CPUTIME_ID)
COSMIC_CONSTANT(CLOCK_THREAD_CPUTIME_ID)
COSMIC_CONSTANT(ENOENT)
COSMIC_CONSTANT(EEXIST)
COSMIC_CONSTANT(EACCES)
COSMIC_CONSTANT(EAFNOSUPPORT)
COSMIC_CONSTANT(EPROTONOSUPPORT)
COSMIC_CONSTANT(EINTR)
COSMIC_CONSTANT(EISDIR)
COSMIC_CONSTANT(ENOTDIR)
COSMIC_CONSTANT(ENOTEMPTY)
COSMIC_CONSTANT(ECONNREFUSED)
COSMIC_CONSTANT(ECONNRESET)
COSMIC_CONSTANT(ENETUNREACH)
COSMIC_CONSTANT(EHOSTUNREACH)
COSMIC_CONSTANT(ETIMEDOUT)
COSMIC_CONSTANT(EAGAIN)
COSMIC_CONSTANT(EPIPE)
COSMIC_CONSTANT(EXDEV)
COSMIC_CONSTANT(ECHILD)
COSMIC_CONSTANT(ESRCH)
COSMIC_CONSTANT(EBADF)
COSMIC_CONSTANT(ENOSYS)
COSMIC_CONSTANT(EOPNOTSUPP)
COSMIC_CONSTANT(EPERM)
COSMIC_CONSTANT(ENOMEM)
COSMIC_CONSTANT(ENOSPC)
COSMIC_CONSTANT(EINVAL)
COSMIC_CONSTANT(EMFILE)
COSMIC_CONSTANT(ELOOP)
COSMIC_CONSTANT(SIGHUP)
COSMIC_CONSTANT(SIGINT)
COSMIC_CONSTANT(SIGQUIT)
COSMIC_CONSTANT(SIGKILL)
COSMIC_CONSTANT(SIGPIPE)
COSMIC_CONSTANT(SIGTERM)
COSMIC_CONSTANT(SIGUSR1)
COSMIC_CONSTANT(SIGUSR2)
COSMIC_CONSTANT(SIGWINCH)
COSMIC_CONSTANT(POLLIN)
COSMIC_CONSTANT(POLLOUT)
COSMIC_CONSTANT(POLLERR)
COSMIC_CONSTANT(POLLHUP)
COSMIC_CONSTANT(POLLNVAL)
COSMIC_CONSTANT(POLLRDHUP)
COSMIC_CONSTANT(RLIMIT_NOFILE)
COSMIC_CONSTANT(RLIMIT_FSIZE)
COSMIC_CONSTANT(RLIMIT_CPU)
COSMIC_CONSTANT(RLIMIT_CORE)
COSMIC_CONSTANT(RLIMIT_NPROC)
COSMIC_CONSTANT(WATCH_FILES_APART)
