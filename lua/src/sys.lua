-- The operating system, through the LuaJIT FFI.
--
-- Plain Lua has files and nothing else: no `stat`, no directories, no
-- `fork`, no pipes.  gittle needs all of them -- the index is a table of
-- `lstat` results, `status` walks the working tree, `diff` runs `diff(1)`,
-- and every remote is a child process with a pipe on each end -- so this
-- module declares the few dozen libc calls it uses and wraps each one in the
-- shape a Lua caller wants: a Lua string or table back, `nil, message` on
-- failure.  Nothing above this file touches `ffi.C`.
--
-- The declarations are x86-64 glibc (>= 2.33, which exports `stat` and
-- `lstat` as real symbols rather than `__xstat` wrappers).  That is the one
-- portability cost of not having a C compiler in the loop: the struct layouts
-- are written here instead of read from a header.  `assertLayout` checks the
-- one that would fail silently.

local ffi, bit = require "ffi", require "bit"
local C = ffi.C

ffi.cdef [[
typedef long ssize_t;
typedef unsigned int mode_t;
typedef int pid_t;
struct gittle_stat {
  unsigned long st_dev, st_ino, st_nlink;
  unsigned int st_mode, st_uid, st_gid; int pad0;
  unsigned long st_rdev; long st_size, st_blksize, st_blocks;
  long st_atime, st_atime_nsec, st_mtime, st_mtime_nsec, st_ctime, st_ctime_nsec;
  long reserved[3];
};
struct gittle_dirent {
  unsigned long d_ino; long d_off; unsigned short d_reclen;
  unsigned char d_type; char d_name[256];
};
typedef struct __dirstream DIR;
int stat(const char *path, struct gittle_stat *buf) __asm__("stat");
int lstat(const char *path, struct gittle_stat *buf) __asm__("lstat");
DIR *opendir(const char *name);
struct gittle_dirent *readdir(DIR *d);
int closedir(DIR *d);
int mkdir(const char *path, mode_t mode);
int rmdir(const char *path);
int unlink(const char *path);
int rename(const char *a, const char *b);
int chmod(const char *path, mode_t mode);
int symlink(const char *target, const char *path);
ssize_t readlink(const char *path, char *buf, size_t n);
char *realpath(const char *path, char *resolved);
char *getcwd(char *buf, size_t n);
int chdir(const char *path);
int access(const char *path, int mode);
int open(const char *path, int flags, ...);
int close(int fd);
ssize_t read(int fd, void *buf, size_t n);
ssize_t write(int fd, const void *buf, size_t n);
int pipe(int fds[2]);
int dup2(int a, int b);
int pipe2(int fds[2], int flags);
typedef struct { long _align; char _[72]; } posix_spawn_file_actions_t;
int posix_spawn_file_actions_init(posix_spawn_file_actions_t *fa);
int posix_spawn_file_actions_destroy(posix_spawn_file_actions_t *fa);
int posix_spawn_file_actions_adddup2(posix_spawn_file_actions_t *fa, int fd, int newfd);
int posix_spawn_file_actions_addclose(posix_spawn_file_actions_t *fa, int fd);
int posix_spawn_file_actions_addchdir_np(posix_spawn_file_actions_t *fa, const char *path);
int posix_spawn(pid_t *pid, const char *path, const posix_spawn_file_actions_t *fa,
                const void *attr, char *const argv[], char *const envp[]);
int posix_spawnp(pid_t *pid, const char *file, const posix_spawn_file_actions_t *fa,
                 const void *attr, char *const argv[], char *const envp[]);
extern char **environ;
pid_t waitpid(pid_t pid, int *status, int options);
pid_t getpid(void);
int isatty(int fd);
char *strerror(int errnum);
int setenv(const char *name, const char *value, int overwrite);
int unsetenv(const char *name);
void *mmap(void *addr, size_t len, int prot, int flags, int fd, long off);
int munmap(void *addr, size_t len);
int fflush(void *stream);
int memcmp(const void *a, const void *b, size_t n);
void *memchr(const void *s, int c, size_t n);
struct gittle_timespec { long tv_sec, tv_nsec; };
int clock_gettime(int clk, struct gittle_timespec *ts);
]]

local M = {}

-- Mode bits, as `stat(2)` reports them.
M.S_IFMT, M.S_IFDIR, M.S_IFREG, M.S_IFLNK = 0xF000, 0x4000, 0x8000, 0xA000
local O_RDONLY, O_WRONLY, O_CREAT, O_EXCL, O_TRUNC, O_APPEND, O_CLOEXEC =
  0, 1, 0x40, 0x80, 0x200, 0x400, 0x80000
M.O_RDONLY, M.O_WRONLY, M.O_CREAT, M.O_EXCL, M.O_TRUNC, M.O_APPEND =
  O_RDONLY, O_WRONLY, O_CREAT, O_EXCL, O_TRUNC, O_APPEND
M.EEXIST, M.ENOENT, M.EINTR, M.ENOTDIR, M.ENOTEMPTY = 17, 2, 4, 20, 39

assert(ffi.sizeof("struct gittle_stat") == 144, "struct stat layout")

---The message for an errno, or for the last one.
---@param e integer?
---@return string
function M.strerror(e) return ffi.string(C.strerror(e or ffi.errno())) end

-- -- stat --------------------------------------------------------------------

---@class Stat
---@field mode integer
---@field size integer
---@field dev integer
---@field ino integer
---@field uid integer
---@field gid integer
---@field mtime integer
---@field mtimeNsec integer
---@field ctime integer
---@field ctimeNsec integer

---@class CStat: ffi.cdata*
---@field st_mode integer
---@field st_uid integer
---@field st_gid integer
---@field st_size ffi.cdata*
---@field st_dev ffi.cdata*
---@field st_ino ffi.cdata*
---@field st_mtime ffi.cdata*
---@field st_mtime_nsec ffi.cdata*
---@field st_ctime ffi.cdata*
---@field st_ctime_nsec ffi.cdata*

local stbuf = ffi.new("struct gittle_stat") --[[@as CStat]]

---A stat result as a Lua table.  Every field fits a double exactly; the
---index truncates them to 32 bits itself, which is all it ever stores.
---@return Stat
local function statTable(s)
  return {
    mode = s.st_mode, size = tonumber(s.st_size),
    dev = tonumber(s.st_dev), ino = tonumber(s.st_ino),
    uid = s.st_uid, gid = s.st_gid,
    mtime = tonumber(s.st_mtime), mtimeNsec = tonumber(s.st_mtime_nsec),
    ctime = tonumber(s.st_ctime), ctimeNsec = tonumber(s.st_ctime_nsec),
  }
end

---`lstat(2)`: the link itself, not what it points at.  `nil, errno` on failure.
---@param path string
---@return Stat?, integer?
function M.lstat(path)
  if C.lstat(path, stbuf) ~= 0 then return nil, ffi.errno() end
  return statTable(stbuf)
end

---`stat(2)`: follows symlinks.
---@param path string
---@return Stat?, integer?
function M.stat(path)
  if C.stat(path, stbuf) ~= 0 then return nil, ffi.errno() end
  return statTable(stbuf)
end

---The `S_IFMT` bits of a path (following links), or nil when it is absent.
---Cheaper than `stat` because it builds no table.
---@param path string
---@return integer?
local function fmtOf(path)
  if C.stat(path, stbuf) ~= 0 then return nil end
  return bit.band(stbuf.st_mode, 0xF000)
end

---Nim's `fileExists`: anything that is not a directory, following links.
function M.fileExists(path)
  local f = fmtOf(path)
  return f ~= nil and f ~= M.S_IFDIR
end

---Nim's `dirExists`: a directory, following links.
function M.dirExists(path) return fmtOf(path) == M.S_IFDIR end

---Does anything at all exist at the path, a dangling symlink included?
function M.lexists(path) return C.lstat(path, stbuf) == 0 end

function M.isDirMode(mode) return bit.band(mode, 0xF000) == M.S_IFDIR end
function M.isLinkMode(mode) return bit.band(mode, 0xF000) == M.S_IFLNK end

---`access(path, X_OK)`.
function M.isExecutable(path) return C.access(path, 1) == 0 end

-- -- directories -------------------------------------------------------------

local DT_DIR, DT_REG, DT_LNK, DT_UNKNOWN = 4, 8, 10, 0

---The entries of a directory, `.` and `..` excluded, unsorted: two parallel
---arrays, names and kinds ("file", "dir", "link", "other").  An absent or
---unreadable directory yields two empty arrays -- Nim's `walkDir` behaves the
---same way, and every caller treats absence as emptiness.
---@param path string
---@return string[] names, string[] kinds
function M.listDir(path)
  local names, kinds = {}, {}
  local d = C.opendir(path)
  if d == nil then return names, kinds end
  while true do
    local e = C.readdir(d)
    if e == nil then break end
    local name = ffi.string(e.d_name)
    if name ~= "." and name ~= ".." then
      local t, k = e.d_type, "other"
      if t == DT_UNKNOWN then
        if C.lstat(path .. "/" .. name, stbuf) == 0 then
          local f = bit.band(stbuf.st_mode, 0xF000)
          t = f == M.S_IFDIR and DT_DIR or f == M.S_IFREG and DT_REG
              or f == M.S_IFLNK and DT_LNK or -1
        end
      end
      if t == DT_REG then k = "file" elseif t == DT_DIR then k = "dir"
      elseif t == DT_LNK then k = "link" end
      names[#names + 1], kinds[#kinds + 1] = name, k
    end
  end
  C.closedir(d)
  return names, kinds
end

---`mkdir(2)`; an existing directory is success.
---@return boolean ok, string? err
function M.mkdir(path, mode)
  if C.mkdir(path, mode or 511) == 0 then return true end
  local e = ffi.errno()
  if e == M.EEXIST and M.dirExists(path) then return true end
  return false, M.strerror(e)
end

---Nim's `createDir`: every missing component, failing loudly.
function M.mkdirAll(path)
  if path == "" or M.dirExists(path) then return end
  local parent = path:match("^(.*)/[^/]*$")
  if parent and parent ~= "" then M.mkdirAll(parent) end
  local ok, err = M.mkdir(path)
  if not ok then error("cannot create directory '" .. path .. "': " .. err, 0) end
end

function M.rmdir(path) return C.rmdir(path) == 0 end
---`unlink(2)`; true when the file is gone afterwards, absent included.
function M.unlink(path) return C.unlink(path) == 0 or ffi.errno() == M.ENOENT end

---Nim's `removeDir`: the directory and everything under it, links not followed.
function M.removeAll(path)
  if C.lstat(path, stbuf) ~= 0 then return end
  if bit.band(stbuf.st_mode, 0xF000) ~= M.S_IFDIR then C.unlink(path); return end
  local names = M.listDir(path)
  for i = 1, #names do M.removeAll(path .. "/" .. names[i]) end
  C.rmdir(path)
end

---`rename(2)`.
---@return boolean ok, string? err
function M.rename(a, b)
  if C.rename(a, b) == 0 then return true end
  return false, M.strerror()
end

function M.chmod(path, mode) return C.chmod(path, mode) == 0 end

---`symlink(2)`.
---@return boolean ok, string? err
function M.symlink(target, path)
  if C.symlink(target, path) == 0 then return true end
  return false, M.strerror()
end

local pathbuf = ffi.new("char[4097]")

---The target a symlink holds, or nil.
---@return string?
function M.readlink(path)
  local n = C.readlink(path, pathbuf, 4096)
  if n < 0 then return nil end
  return ffi.string(pathbuf, n)
end

---`realpath(3)`, or nil.
---@return string?
function M.realpath(path)
  local p = C.realpath(path, pathbuf)
  if p == nil then return nil end
  return ffi.string(p)
end

function M.getcwd()
  local p = C.getcwd(pathbuf, 4096)
  return p ~= nil and ffi.string(p) or os.getenv("PWD") or "/"
end

function M.chdir(path) return C.chdir(path) == 0 end

-- -- files -------------------------------------------------------------------

---The whole file, or `nil, message`.
---@param path string
---@return string?, string?
function M.readFile(path)
  local f, err = io.open(path, "rb")
  if not f then return nil, err end
  local data = f:read("*a")
  f:close()
  if data == nil then return nil, "read error" end
  return data
end

---Write the whole file, truncating.  Raises on failure.
function M.writeFile(path, data)
  local f, err = io.open(path, "wb")
  if not f then error(err, 0) end
  local ok, werr = f:write(data)
  f:close()
  if not ok then error(werr, 0) end
end

---Open a raw descriptor.  `nil, errno` on failure.
---@return integer?, integer?
function M.open(path, flags, mode)
  local fd = C.open(path, bit.bor(flags, O_CLOEXEC), ffi.cast("int", mode or 438))
  if fd < 0 then return nil, ffi.errno() end
  return fd
end

function M.close(fd) return C.close(fd) end

---Write every byte, retrying short writes.
---@return boolean
function M.write(fd, s)
  local p, n = ffi.cast("const char *", s), #s
  local off = 0
  while off < n do
    local w = C.write(fd, p + off, n - off)
    if w < 0 then
      if ffi.errno() ~= M.EINTR then return false end
    else
      off = off + w
    end
  end
  return true
end

local rdbuf = ffi.new("char[65536]")

---Up to `n` bytes (at most 64 KiB); "" at end of file, nil on error.
---@return string?
function M.read(fd, n)
  if n > 65536 then n = 65536 end
  while true do
    local r = C.read(fd, rdbuf, n)
    if r >= 0 then return ffi.string(rdbuf, r) end
    if ffi.errno() ~= M.EINTR then return nil end
  end
end

---Everything until end of file.
function M.readAll(fd)
  local parts = {}
  while true do
    local s = M.read(fd, 65536)
    if not s or s == "" then break end
    parts[#parts + 1] = s
  end
  return table.concat(parts)
end

---Map a whole file read-only.  Returns a `const uint8_t *`, its length, and
---a function that unmaps it -- or nil when the file cannot be opened.  An
---empty file maps to a dummy pointer and length 0, since `mmap` refuses 0.
---@return ffi.cdata*?, integer, function?
function M.mmap(path)
  local fd = C.open(path, O_RDONLY + O_CLOEXEC)
  if fd < 0 then return nil, 0 end
  if C.stat(path, stbuf) ~= 0 then C.close(fd); return nil, 0 end
  local len = tonumber(stbuf.st_size)
  if len == 0 then
    C.close(fd)
    return ffi.cast("const uint8_t *", ""), 0, function() end
  end
  local p = C.mmap(nil, len, 1 --[[PROT_READ]], 2 --[[MAP_PRIVATE]], fd, 0)
  C.close(fd)
  if ffi.cast("intptr_t", p) == -1 then return nil, 0 end
  local done = false
  return ffi.cast("const uint8_t *", p), len, function()
    if not done then done = true; C.munmap(p, len) end
  end
end

-- -- processes ---------------------------------------------------------------

function M.getpid() return C.getpid() end
function M.isatty(fd) return C.isatty(fd) == 1 end

---`setenv(3)`, or `unsetenv` when the value is nil.
function M.setenv(name, value)
  if value == nil then C.unsetenv(name) else C.setenv(name, value, 1) end
end

---Seconds and nanoseconds since the epoch.
function M.now()
  local ts = ffi.new("struct gittle_timespec") ---@type {tv_sec: ffi.cdata*, tv_nsec: ffi.cdata*}
  C.clock_gettime(0, ts)
  return tonumber(ts.tv_sec), tonumber(ts.tv_nsec)
end

---A NULL-terminated `char *[]` for `execv`, kept alive by the returned table.
local function argvOf(args)
  local n = #args
  local cargs = ffi.new("char *[?]", n + 1)
  local keep = {}
  for i = 1, n do
    local s = ffi.new("char[?]", #args[i] + 1, args[i])
    keep[i] = s
    cargs[i - 1] = s
  end
  cargs[n] = nil
  return cargs, keep
end

---Start `args` as a child process, with optional pipes on its stdin and
---stdout.  stderr is always inherited: a piped stderr nobody reads is a
---deadlock waiting for the first long error message.
---
---`opts.stdin`/`opts.stdout` = true makes a pipe; the parent's ends come back
---as `inFd` (write to the child) and `outFd` (read from it).  `opts.path`
---true searches `PATH`; otherwise `args[1]` is a file name.
---`opts.stdoutFd` redirects the child's stdout to an existing descriptor.
---
---`posix_spawn`, not `fork`: a fork copies the page tables of this whole
---process -- a mapped 330 MiB pack and the Lua heap -- for every `diff(1)`,
---which made `diff --stat` across a release spend 9 s in the kernel; glibc's
---`posix_spawn` is `clone(CLONE_VFORK)` and copies nothing.  It also means no
---Lua runs in a forked child.  Pipes are `O_CLOEXEC` so one child never
---holds another's pipe open; `dup2` onto 0/1 clears the flag on the copy.
---If the program cannot be started, the result is what a fork-and-exec
---child gave: a "process" whose `wait` reports 127, with its pipe ends closed,
---and the errno that `posix_spawn` returned as a fourth value -- the one a
---forked child would have had from `execvp` to report.
---@return integer pid, integer? inFd, integer? outFd, integer? err
function M.spawn(args, opts)
  opts = opts or {}
  local cargs, keep = argvOf(args)
  local inP, outP = ffi.new("int[2]"), ffi.new("int[2]")
  if opts.stdin and C.pipe2(inP, O_CLOEXEC) ~= 0 then error("cannot create a pipe", 0) end
  if opts.stdout and C.pipe2(outP, O_CLOEXEC) ~= 0 then error("cannot create a pipe", 0) end
  io.stdout:flush(); io.stderr:flush()
  local fa = ffi.new("posix_spawn_file_actions_t")
  C.posix_spawn_file_actions_init(fa)
  if opts.stdin then C.posix_spawn_file_actions_adddup2(fa, inP[0], 0) end
  if opts.stdout then C.posix_spawn_file_actions_adddup2(fa, outP[1], 1) end
  if opts.stdoutFd then C.posix_spawn_file_actions_adddup2(fa, opts.stdoutFd, 1) end
  if opts.dir then C.posix_spawn_file_actions_addchdir_np(fa, opts.dir) end
  local pidBuf = ffi.new("pid_t[1]")
  local rc = (opts.path and C.posix_spawnp or C.posix_spawn)(pidBuf, cargs[0], fa, nil, cargs, C.environ)
  C.posix_spawn_file_actions_destroy(fa)
  local _ = keep
  local inFd, outFd
  if opts.stdin then C.close(inP[0]); inFd = inP[1] end
  if opts.stdout then C.close(outP[1]); outFd = outP[0] end
  if rc ~= 0 then return -1, inFd, outFd, rc end  -- cannot run: wait() says 127
  return pidBuf[0], inFd, outFd
end

local statusBuf = ffi.new("int[1]")

---Wait for a child; its exit status, or 128 + the signal that killed it.
---@return integer
function M.wait(pid)
  if pid == -1 then return 127 end  -- `spawn` could not start the program
  while C.waitpid(pid, statusBuf, 0) < 0 do
    if ffi.errno() ~= M.EINTR then return -1 end
  end
  local s = statusBuf[0]
  if bit.band(s, 0x7f) == 0 then return bit.band(bit.rshift(s, 8), 0xff) end
  return 128 + bit.band(s, 0x7f)
end

---Run a program with inherited stdio and wait for it: its exit status.
---@param args string[]
---@return integer
function M.run(args, opts)
  local pid = M.spawn(args, opts)
  return M.wait(pid)
end

---Run a program found on `PATH` and capture its standard output.
---@param args string[]
---@return string output, integer status
function M.capture(args)
  local pid, _, outFd = M.spawn(args, { stdout = true, path = true })
  ---@cast outFd integer
  local out = M.readAll(outFd)
  C.close(outFd)
  return out, M.wait(pid)
end

M.memcmp = C.memcmp
M.memchr = C.memchr

-- -- local time (for `--date=...-local`) ---------------------------------------

ffi.cdef [[
struct gittle_tm {
  int tm_sec, tm_min, tm_hour, tm_mday, tm_mon, tm_year, tm_wday, tm_yday, tm_isdst;
  long tm_gmtoff; const char *tm_zone;
};
struct gittle_tm *gittle_localtime_r(const long *t, struct gittle_tm *tm) __asm__("localtime_r");
]]
assert(ffi.sizeof("struct gittle_tm") == 56, "struct tm layout")

---Our own offset from UTC at an instant, in seconds east (`tm_gmtoff` of
---`localtime_r`), which is what Nim's `local(t).utcOffset` negates.
---@param t integer seconds since the epoch
---@return integer
function M.localOffset(t)
  local tm = ffi.new("struct gittle_tm") ---@type {tm_gmtoff: ffi.cdata*}
  local tt = ffi.new("long[1]", t)
  if C.gittle_localtime_r(tt, tm) == nil then return 0 end
  return tonumber(tm.tm_gmtoff) --[[@as integer]]
end

-- -- signals (appended for transport.lua) -------------------------------------

ffi.cdef [[
typedef void (*gittle_sighandler_t)(int);
gittle_sighandler_t signal(int sig, gittle_sighandler_t handler);
]]

---Ignore `SIGPIPE` (true) or restore the default (false).  A connection to
---a remote ignores it while it is open, so that a server hanging up turns a
---write into an error rather than killing gittle with status 141; it is
---restored afterwards because an ignored signal survives `exec`, and later
---children (`diff`, a pager) expect the default.
---@param on boolean
function M.ignoreSigpipe(on) C.signal(13, ffi.cast("gittle_sighandler_t", on and 1 or 0)) end

return M
