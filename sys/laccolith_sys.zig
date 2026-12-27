const std = @import("std");
const builtin = @import("builtin");
const c = std.c;

const StatInfo = struct {
    mode: u32,
    size: i64,
    nlink: u32,
};

fn statFd(fd: i32) ?StatInfo {
    if (builtin.os.tag == .linux) {
        var st: std.os.linux.Statx = std.mem.zeroes(std.os.linux.Statx);
        const mask: std.os.linux.STATX = .{ .TYPE = true, .MODE = true, .SIZE = true, .NLINK = true };
        const rc = std.os.linux.statx(fd, "", std.os.linux.AT.EMPTY_PATH, mask, &st);
        if (std.os.linux.errno(rc) != .SUCCESS) return null;
        return .{ .mode = st.mode, .nlink = @intCast(st.nlink), .size = @intCast(st.size) };
    } else {
        var st: c.Stat = std.mem.zeroes(c.Stat);
        if (c.fstat(fd, &st) != 0) return null;
        return .{ .mode = st.mode, .nlink = @intCast(st.nlink), .size = st.size };
    }
}

const StatAtResult = union(enum) {
    ok: StatInfo,
    not_found,
    err: Err,
};

fn statAtNofollow(dirfd: i32, path: [*:0]const u8) StatAtResult {
    if (builtin.os.tag == .linux) {
        var st: std.os.linux.Statx = std.mem.zeroes(std.os.linux.Statx);
        const mask: std.os.linux.STATX = .{ .TYPE = true, .MODE = true, .SIZE = true, .NLINK = true };
        const rc = std.os.linux.statx(dirfd, path, std.os.linux.AT.SYMLINK_NOFOLLOW, mask, &st);
        const e = std.os.linux.errno(rc);
        if (e == .SUCCESS) return .{ .ok = .{ .mode = st.mode, .nlink = @intCast(st.nlink), .size = @intCast(st.size) } };
        if (e == .NOENT) return .not_found;
        return .{ .err = mapErrno(e) };
    } else {
        var st: c.Stat = std.mem.zeroes(c.Stat);
        if (c.fstatat(dirfd, path, &st, c.AT.SYMLINK_NOFOLLOW) == 0) {
            return .{ .ok = .{ .mode = st.mode, .nlink = @intCast(st.nlink), .size = st.size } };
        }
        const e = lastErrno();
        if (e == .NOENT) return .not_found;
        return .{ .err = mapErrno(e) };
    }
}

pub const ABI_VERSION: u32 = 4;

pub const Err = enum(i32) {
    ok = 0,
    invalid_path = 1,
    symlink_rejected = 2,
    non_regular_file = 3,
    not_found = 4,
    permission = 5,
    too_large = 6,
    io = 7,
    no_mem = 8,
    unavailable = 9,
};

pub const Caps = extern struct {
    abi_version: u32,
    has_openat_nofollow: u32,
    has_pty: u32,
    has_vt_mouse: u32,
    is_tty: u32,
    term_cols: u32,
    term_rows: u32,
};

fn lastErrno() c.E {
    return @enumFromInt(c._errno().*);
}

fn mapErrno(e: c.E) Err {
    return switch (e) {
        .LOOP => .symlink_rejected,
        .NOENT => .not_found,
        .ACCES, .PERM => .permission,
        .NOTDIR, .INVAL, .NAMETOOLONG => .invalid_path,
        .ISDIR, .NXIO => .non_regular_file,
        .NOMEM => .no_mem,
        else => .io,
    };
}

export fn laccolith_sys_abi_version() u32 {
    return ABI_VERSION;
}

export fn laccolith_sys_capabilities(out_caps: ?*Caps) void {
    const caps = out_caps orelse return;
    const tty: u32 = if (c.isatty(1) == 1) 1 else 0;
    var cols: u32 = 80;
    var rows: u32 = 24;
    if (tty == 1) {
        var ws: c.winsize = std.mem.zeroes(c.winsize);
        if (c.ioctl(1, c.T.IOCGWINSZ, @intFromPtr(&ws)) == 0) {
            if (ws.col > 0) cols = ws.col;
            if (ws.row > 0) rows = ws.row;
        }
    }
    const is_posix: u32 = if (builtin.os.tag == .linux or builtin.os.tag == .macos) 1 else 0;
    var probe: [2]c_int = undefined;
    const has_pty = laccolith_openpty(&probe) == 0;
    if (has_pty) {
        _ = c.close(probe[0]);
        _ = c.close(probe[1]);
    }
    caps.* = .{
        .abi_version = ABI_VERSION,
        .has_openat_nofollow = is_posix,
        .has_pty = @intFromBool(has_pty),
        .has_vt_mouse = is_posix,
        .is_tty = tty,
        .term_cols = cols,
        .term_rows = rows,
    };
}

export fn laccolith_sys_open_workspace(root_path: ?[*:0]const u8, out_dirfd: ?*i32) i32 {
    const path = root_path orelse return @intFromEnum(Err.invalid_path);
    const out = out_dirfd orelse return @intFromEnum(Err.invalid_path);
    const flags: c.O = .{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
        .CLOEXEC = true,
    };
    const fd = c.open(path, flags);
    if (fd < 0) return @intFromEnum(mapErrno(lastErrno()));
    out.* = fd;
    return @intFromEnum(Err.ok);
}

export fn laccolith_sys_close_workspace(dirfd: i32) i32 {
    if (dirfd < 0) return @intFromEnum(Err.invalid_path);
    if (c.close(dirfd) != 0) return @intFromEnum(mapErrno(lastErrno()));
    return @intFromEnum(Err.ok);
}

const ParentWalk = struct {
    parent_fd: i32,
    owned_parent: bool,
    leaf: []const u8,
};

const ParentWalkOutcome = union(enum) {
    ok: ParentWalk,
    err: Err,
};

fn walkParentDirs(root_dirfd: i32, rel_slice: []const u8) ParentWalkOutcome {
    if (root_dirfd < 0 or rel_slice.len == 0) return .{ .err = .invalid_path };
    if (rel_slice[0] == '/') return .{ .err = .invalid_path };
    if (rel_slice[rel_slice.len - 1] == '/') return .{ .err = .invalid_path };

    var cur_fd: i32 = root_dirfd;
    var owned: bool = false;

    var it = std.mem.splitScalar(u8, rel_slice, '/');
    var prev: ?[]const u8 = null;

    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) {
            if (owned) _ = c.close(cur_fd);
            return .{ .err = .invalid_path };
        }
        if (prev) |dir_seg| {
            if (dir_seg.len >= 256) {
                if (owned) _ = c.close(cur_fd);
                return .{ .err = .invalid_path };
            }
            var seg_buf: [256]u8 = undefined;
            @memcpy(seg_buf[0..dir_seg.len], dir_seg);
            seg_buf[dir_seg.len] = 0;

            const dir_flags: c.O = .{
                .ACCMODE = .RDONLY,
                .DIRECTORY = true,
                .NOFOLLOW = true,
                .CLOEXEC = true,
            };
            const next_fd = c.openat(cur_fd, @ptrCast(&seg_buf), dir_flags);
            if (next_fd < 0) {
                const err = mapErrno(lastErrno());
                if (owned) _ = c.close(cur_fd);
                return .{ .err = err };
            }
            if (owned) _ = c.close(cur_fd);
            cur_fd = next_fd;
            owned = true;
        }
        prev = seg;
    }

    const leaf = prev orelse {
        if (owned) _ = c.close(cur_fd);
        return .{ .err = .invalid_path };
    };
    if (leaf.len >= 256) {
        if (owned) _ = c.close(cur_fd);
        return .{ .err = .invalid_path };
    }
    return .{
        .ok = .{
            .parent_fd = cur_fd,
            .owned_parent = owned,
            .leaf = leaf,
        },
    };
}

export fn laccolith_sys_read_file_nofollow(
    dirfd: i32,
    rel_path: ?[*:0]const u8,
    max_bytes: usize,
    out_buf: ?*?[*]u8,
    out_len: ?*usize,
) i32 {
    return laccolith_sys_read_file_mode_nofollow_v2(dirfd, rel_path, max_bytes, out_buf, out_len, null);
}

// The bytes and permission bits must describe the same opened file.
export fn laccolith_sys_read_file_mode_nofollow_v2(
    dirfd: i32,
    rel_path: ?[*:0]const u8,
    max_bytes: usize,
    out_buf: ?*?[*]u8,
    out_len: ?*usize,
    out_mode: ?*u32,
) i32 {
    const path_ptr = rel_path orelse return @intFromEnum(Err.invalid_path);
    const out_b = out_buf orelse return @intFromEnum(Err.invalid_path);
    const out_l = out_len orelse return @intFromEnum(Err.invalid_path);
    out_b.* = null;
    out_l.* = 0;

    const rel_slice = std.mem.span(path_ptr);
    const walk = switch (walkParentDirs(dirfd, rel_slice)) {
        .ok => |w| w,
        .err => |e| return @intFromEnum(e),
    };
    defer if (walk.owned_parent) {
        _ = c.close(walk.parent_fd);
    };

    var leaf_buf: [256]u8 = undefined;
    @memcpy(leaf_buf[0..walk.leaf.len], walk.leaf);
    leaf_buf[walk.leaf.len] = 0;

    // O_NONBLOCK prevents blocking forever if the leaf is a FIFO.
    const open_flags: c.O = .{
        .ACCMODE = .RDONLY,
        .NOFOLLOW = true,
        .NONBLOCK = true,
        .CLOEXEC = true,
    };
    const fd = c.openat(walk.parent_fd, @ptrCast(&leaf_buf), open_flags);
    if (fd < 0) return @intFromEnum(mapErrno(lastErrno()));
    defer _ = c.close(fd);

    const st = statFd(fd) orelse return @intFromEnum(Err.io);

    const file_type = st.mode & c.S.IFMT;
    if (file_type == c.S.IFLNK) return @intFromEnum(Err.symlink_rejected);
    if (file_type != c.S.IFREG or st.nlink != 1) return @intFromEnum(Err.non_regular_file);

    const file_size: usize = if (st.size > 0) @intCast(st.size) else 0;
    if (file_size > max_bytes) return @intFromEnum(Err.too_large);

    const alloc_size: usize = if (file_size == 0) 1 else file_size;
    const raw_ptr = c.malloc(alloc_size) orelse return @intFromEnum(Err.no_mem);
    const buf: [*]u8 = @ptrCast(raw_ptr);

    var total: usize = 0;
    while (total < file_size) {
        const n = c.read(fd, buf + total, file_size - total);
        if (n < 0) {
            const e = lastErrno();
            if (e == .INTR) continue;
            c.free(raw_ptr);
            return @intFromEnum(mapErrno(e));
        }
        if (n == 0) break;
        total += @intCast(n);
    }

    out_b.* = buf;
    out_l.* = total;
    if (out_mode) |mode| mode.* = st.mode & 0o777;
    return @intFromEnum(Err.ok);
}

export fn laccolith_sys_unlink_nofollow(dirfd: i32, rel_path: ?[*:0]const u8) i32 {
    const path = rel_path orelse return @intFromEnum(Err.invalid_path);
    const walk = switch (walkParentDirs(dirfd, std.mem.span(path))) {
        .ok => |w| w,
        .err => |e| return @intFromEnum(e),
    };
    defer if (walk.owned_parent) {
        _ = c.close(walk.parent_fd);
    };
    var buf: [256]u8 = undefined;
    @memcpy(buf[0..walk.leaf.len], walk.leaf);
    buf[walk.leaf.len] = 0;
    const leaf: [*:0]const u8 = @ptrCast(&buf);
    switch (statAtNofollow(walk.parent_fd, leaf)) {
        .ok => |st| {
            if (st.mode & c.S.IFMT != c.S.IFREG or st.nlink != 1) return @intFromEnum(Err.non_regular_file);
        },
        .not_found => return @intFromEnum(Err.not_found),
        .err => |e| return @intFromEnum(e),
    }
    if (c.unlinkat(walk.parent_fd, leaf, 0) != 0) return @intFromEnum(mapErrno(lastErrno()));
    _ = c.fsync(walk.parent_fd);
    return @intFromEnum(Err.ok);
}

var tmp_counter = std.atomic.Value(u64).init(1);

fn renameExclusive(from: i32, src: [*:0]const u8, to: i32, dst: [*:0]const u8) Err {
    const e = switch (builtin.os.tag) {
        .linux => std.os.linux.errno(std.os.linux.renameat2(from, src, to, dst, .{ .NOREPLACE = true })),
        .macos => if (c.renameatx_np(from, src, to, dst, .{ .EXCL = true }) == 0) return .ok else lastErrno(),
        else => return .unavailable,
    };
    return switch (e) {
        .SUCCESS => .ok,
        .NOSYS, .XDEV => .unavailable,
        else => mapErrno(e),
    };
}

// No copy/unlink fallback: an interruption must not leave two visible names.
export fn laccolith_sys_move_nofollow_v2(dirfd: i32, src: ?[*:0]const u8, dst: ?[*:0]const u8) i32 {
    const from = switch (walkParentDirs(dirfd, std.mem.span(src orelse return @intFromEnum(Err.invalid_path)))) {
        .ok => |w| w,
        .err => |e| return @intFromEnum(e),
    };
    defer if (from.owned_parent) {
        _ = c.close(from.parent_fd);
    };
    const to = switch (walkParentDirs(dirfd, std.mem.span(dst orelse return @intFromEnum(Err.invalid_path)))) {
        .ok => |w| w,
        .err => |e| return @intFromEnum(e),
    };
    defer if (to.owned_parent) {
        _ = c.close(to.parent_fd);
    };
    var src_buf: [256]u8 = undefined;
    var dst_buf: [256]u8 = undefined;
    @memcpy(src_buf[0..from.leaf.len], from.leaf);
    src_buf[from.leaf.len] = 0;
    @memcpy(dst_buf[0..to.leaf.len], to.leaf);
    dst_buf[to.leaf.len] = 0;
    const old: [*:0]const u8 = @ptrCast(&src_buf);
    const new: [*:0]const u8 = @ptrCast(&dst_buf);
    switch (statAtNofollow(from.parent_fd, old)) {
        .ok => |st| {
            if (st.mode & c.S.IFMT != c.S.IFREG or st.nlink != 1) return @intFromEnum(Err.non_regular_file);
        },
        .not_found => return @intFromEnum(Err.not_found),
        .err => |e| return @intFromEnum(e),
    }
    const result = renameExclusive(from.parent_fd, old, to.parent_fd, new);
    if (result == .ok) {
        _ = c.fsync(to.parent_fd);
        if (from.parent_fd != to.parent_fd) _ = c.fsync(from.parent_fd);
    }
    return @intFromEnum(result);
}

export fn laccolith_sys_create_atomic_nofollow(dirfd: i32, rel_path: ?[*:0]const u8, data: ?[*]const u8, len: usize) i32 {
    return writeAtomic(dirfd, rel_path, data, len, false, null);
}

export fn laccolith_sys_create_atomic_mode_nofollow_v2(dirfd: i32, rel_path: ?[*:0]const u8, data: ?[*]const u8, len: usize, mode: u32) i32 {
    if (mode > 0o777) return @intFromEnum(Err.invalid_path);
    return writeAtomic(dirfd, rel_path, data, len, false, @intCast(mode));
}

export fn laccolith_sys_write_atomic_nofollow(dirfd: i32, rel_path: ?[*:0]const u8, data: ?[*]const u8, len: usize) i32 {
    return writeAtomic(dirfd, rel_path, data, len, true, null);
}

fn writeAtomic(
    dirfd: i32,
    rel_path: ?[*:0]const u8,
    data: ?[*]const u8,
    len: usize,
    replace: bool,
    restore_mode: ?c.mode_t,
) i32 {
    const path_ptr = rel_path orelse return @intFromEnum(Err.invalid_path);
    if (len > 0 and data == null) return @intFromEnum(Err.invalid_path);

    const rel_slice = std.mem.span(path_ptr);
    const walk = switch (walkParentDirs(dirfd, rel_slice)) {
        .ok => |w| w,
        .err => |e| return @intFromEnum(e),
    };
    defer if (walk.owned_parent) {
        _ = c.close(walk.parent_fd);
    };

    var leaf_buf: [256]u8 = undefined;
    @memcpy(leaf_buf[0..walk.leaf.len], walk.leaf);
    leaf_buf[walk.leaf.len] = 0;

    // Reject if existing target is a symlink, FIFO, or non-regular file.
    var exact_mode = restore_mode;
    switch (statAtNofollow(walk.parent_fd, @ptrCast(&leaf_buf))) {
        .ok => |existing_st| {
            const ftype = existing_st.mode & c.S.IFMT;
            if (ftype == c.S.IFLNK) return @intFromEnum(Err.symlink_rejected);
            if (ftype != c.S.IFREG or existing_st.nlink != 1) return @intFromEnum(Err.non_regular_file);
            if (!replace) return @intFromEnum(Err.io);
            exact_mode = @intCast(existing_st.mode & 0o777);
        },
        .not_found => {},
        .err => |e| return @intFromEnum(e),
    }

    // Create unique temp file in parent directory without following symlinks.
    const pid: u64 = @intCast(c.getpid());
    const seq: u64 = tmp_counter.fetchAdd(1, .monotonic);
    var tmp_name_buf: [128]u8 = undefined;
    const tmp_slice = std.fmt.bufPrint(tmp_name_buf[0..127], ".laccolith.tmp.{d}.{d}", .{ pid, seq }) catch {
        return @intFromEnum(Err.io);
    };
    tmp_name_buf[tmp_slice.len] = 0;
    const tmp_ptr: [*:0]const u8 = @ptrCast(&tmp_name_buf);

    const create_flags: c.O = .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .EXCL = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    };
    const initial_mode: c.mode_t = if (exact_mode != null) 0o600 else 0o644;
    const tmp_fd = c.openat(walk.parent_fd, tmp_ptr, create_flags, initial_mode);
    if (tmp_fd < 0) return @intFromEnum(mapErrno(lastErrno()));

    var written: usize = 0;
    if (data) |src| {
        while (written < len) {
            const n = c.write(tmp_fd, src + written, len - written);
            if (n < 0) {
                const e = lastErrno();
                if (e == .INTR) continue;
                _ = c.close(tmp_fd);
                _ = c.unlinkat(walk.parent_fd, tmp_ptr, 0);
                return @intFromEnum(mapErrno(e));
            }
            written += @intCast(n);
        }
    }

    // Restore ordinary permissions after writing, independent of the caller's umask.
    if ((exact_mode != null and c.fchmod(tmp_fd, exact_mode.?) != 0) or c.fsync(tmp_fd) != 0) {
        const e = lastErrno();
        _ = c.close(tmp_fd);
        _ = c.unlinkat(walk.parent_fd, tmp_ptr, 0);
        return @intFromEnum(mapErrno(e));
    }
    _ = c.close(tmp_fd);

    if (!replace) {
        // Atomically install the complete file only if the name is absent.
        const result = renameExclusive(walk.parent_fd, tmp_ptr, walk.parent_fd, @ptrCast(&leaf_buf));
        if (result != .ok) {
            _ = c.unlinkat(walk.parent_fd, tmp_ptr, 0);
            return @intFromEnum(result);
        }
    } else if (c.renameat(walk.parent_fd, tmp_ptr, walk.parent_fd, @ptrCast(&leaf_buf)) != 0) {
        const e = lastErrno();
        _ = c.unlinkat(walk.parent_fd, tmp_ptr, 0);
        return @intFromEnum(mapErrno(e));
    }
    _ = c.fsync(walk.parent_fd);
    return @intFromEnum(Err.ok);
}

export fn laccolith_sys_free(ptr: ?*anyopaque) void {
    if (ptr) |p| c.free(p);
}

pub const ProcResult = extern struct {
    exit_code: i32,
    timed_out: u32,
    truncated: u32,
    cleanup_observed: u32,
    stdout_buf: ?[*]u8,
    stdout_len: usize,
    stderr_buf: ?[*]u8,
    stderr_len: usize,
};

extern "c" fn pipe(fds: *[2]c_int) c_int;
extern "c" fn laccolith_openpty(fds: *[2]c_int) c_int;
extern "c" fn laccolith_child_stdio(out: c_int, err: c_int, pty: c_int, retained_lock_fd: c_int) c_int;
extern "c" fn chdir(path: [*:0]const u8) c_int;
extern "c" fn setsid() c.pid_t;
extern "c" fn execve(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) c_int;
extern "c" fn kill(pid: c.pid_t, sig: c_int) c_int;
extern "c" fn waitpid(pid: c.pid_t, status: *c_int, options: c_int) c.pid_t;
extern "c" fn _exit(status: c_int) noreturn;

fn monotonicMs() i64 {
    var ts: c.timespec = std.mem.zeroes(c.timespec);
    _ = c.clock_gettime(c.CLOCK.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

fn appendBounded(
    buf_ptr: *?[*]u8,
    len: *usize,
    cap: *usize,
    chunk: []const u8,
    max_bytes: usize,
    truncated: *u32,
) void {
    if (len.* >= max_bytes) {
        if (chunk.len > 0) truncated.* = 1;
        return;
    }
    const avail = max_bytes - len.*;
    const to_copy = @min(chunk.len, avail);
    if (to_copy < chunk.len) truncated.* = 1;
    if (to_copy == 0) return;

    const needed = len.* + to_copy;
    if (needed > cap.*) {
        var new_cap = if (cap.* == 0) @as(usize, 4096) else cap.* * 2;
        while (new_cap < needed) new_cap *= 2;
        if (new_cap > max_bytes) new_cap = max_bytes;
        const raw = if (buf_ptr.*) |old|
            c.realloc(old, new_cap)
        else
            c.malloc(new_cap);
        if (raw == null) {
            truncated.* = 1;
            return;
        }
        buf_ptr.* = @ptrCast(raw.?);
        cap.* = new_cap;
    }
    if (buf_ptr.*) |dst| {
        @memcpy(dst[len.* .. len.* + to_copy], chunk[0..to_copy]);
        len.* += to_copy;
    }
}

export fn laccolith_sys_run_process_v3(
    cwd: ?[*:0]const u8,
    argv: ?[*:null]const ?[*:0]const u8,
    timeout_ms: u32,
    max_output_bytes: usize,
    envp: [*:null]const ?[*:0]const u8,
    pty: c_int,
    retained_lock_fd: c_int,
    out_res: ?*ProcResult,
) i32 {
    return laccolith_sys_run_process_v4(cwd, argv, timeout_ms, max_output_bytes, envp, pty, retained_lock_fd, null, null, out_res);
}

export fn laccolith_sys_run_process_v4(
    cwd: ?[*:0]const u8,
    argv: ?[*:null]const ?[*:0]const u8,
    timeout_ms: u32,
    max_output_bytes: usize,
    envp: [*:null]const ?[*:0]const u8,
    pty: c_int,
    retained_lock_fd: c_int,
    should_cancel: ?*const fn (?*anyopaque) callconv(.c) c_int,
    userdata: ?*anyopaque,
    out_res: ?*ProcResult,
) i32 {
    const out = out_res orelse return @intFromEnum(Err.invalid_path);
    out.* = std.mem.zeroes(ProcResult);
    out.exit_code = -1;

    const argv_ptr = argv orelse return @intFromEnum(Err.invalid_path);
    const prog = argv_ptr[0] orelse return @intFromEnum(Err.invalid_path);

    var out_pipe: [2]c_int = .{ -1, -1 };
    var err_pipe: [2]c_int = .{ -1, -1 };
    if (pty != 0) {
        if (laccolith_openpty(&out_pipe) != 0) return @intFromEnum(Err.unavailable);
    } else if (pipe(&out_pipe) != 0) return @intFromEnum(mapErrno(lastErrno()));
    if (pipe(&err_pipe) != 0) {
        _ = c.close(out_pipe[0]);
        _ = c.close(out_pipe[1]);
        return @intFromEnum(mapErrno(lastErrno()));
    }

    const pid = c.fork();
    if (pid < 0) {
        const e = mapErrno(lastErrno());
        _ = c.close(out_pipe[0]);
        _ = c.close(out_pipe[1]);
        _ = c.close(err_pipe[0]);
        _ = c.close(err_pipe[1]);
        return @intFromEnum(e);
    }

    if (pid == 0) {
        // Child: isolate into its own session / process group for guaranteed cleanup.
        if (setsid() < 0) _exit(126);
        if (laccolith_child_stdio(out_pipe[1], err_pipe[1], pty, retained_lock_fd) != 0) _exit(126);
        if (cwd) |dir| {
            if (chdir(dir) != 0) _exit(126);
        }
        _ = execve(prog, argv_ptr, envp);
        _exit(127);
    }

    // Parent: close write ends, poll read ends with deadline.
    _ = c.close(out_pipe[1]);
    _ = c.close(err_pipe[1]);

    const start_ms = monotonicMs();
    const deadline_ms: i64 = start_ms + @as(i64, timeout_ms);

    var stdout_cap: usize = 0;
    var stderr_cap: usize = 0;
    var open_fds: usize = 2;
    var pfds: [2]c.pollfd = .{
        .{ .fd = out_pipe[0], .events = c.POLL.IN, .revents = 0 },
        .{ .fd = err_pipe[0], .events = c.POLL.IN, .revents = 0 },
    };
    var tmp_buf: [4096]u8 = undefined;

    var cancelled = false;
    while (open_fds > 0) {
        var wait_ms: c_int = if (should_cancel != null) 50 else -1;
        if (timeout_ms > 0) {
            const now = monotonicMs();
            if (now >= deadline_ms) {
                out.timed_out = 1;
                break;
            }
            const rem = deadline_ms - now;
            wait_ms = if (rem > 50) 50 else @intCast(rem);
        }

        if (should_cancel) |check| {
            cancelled = check(userdata) != 0;
            if (cancelled) break;
        }
        const prc = c.poll(&pfds, 2, wait_ms);
        if (prc < 0) {
            if (lastErrno() == .INTR) continue;
            break;
        }
        if (prc == 0) continue;

        for (0..2) |idx| {
            if (pfds[idx].fd < 0) continue;
            if ((pfds[idx].revents & (c.POLL.IN | c.POLL.HUP | c.POLL.ERR)) != 0) {
                const n = c.read(pfds[idx].fd, &tmp_buf, tmp_buf.len);
                if (n > 0) {
                    const chunk = tmp_buf[0..@intCast(n)];
                    if (idx == 0) {
                        appendBounded(&out.stdout_buf, &out.stdout_len, &stdout_cap, chunk, max_output_bytes, &out.truncated);
                    } else {
                        appendBounded(&out.stderr_buf, &out.stderr_len, &stderr_cap, chunk, max_output_bytes, &out.truncated);
                    }
                } else if (n < 0 and lastErrno() == .INTR) {
                    continue;
                } else {
                    _ = c.close(pfds[idx].fd);
                    pfds[idx].fd = -1;
                    open_fds -= 1;
                }
            }
        }
    }

    if (pfds[0].fd >= 0) _ = c.close(pfds[0].fd);
    if (pfds[1].fd >= 0) _ = c.close(pfds[1].fd);

    // EOF on both pipes does not imply exit. Keep enforcing the same deadline.
    var status: c_int = 0;
    while (out.timed_out == 0 and !cancelled) {
        const rc = waitpid(pid, &status, c.W.NOHANG);
        if (rc == pid) {
            _ = kill(-pid, @intCast(@intFromEnum(c.SIG.KILL)));
            var group_gone = false;
            for (0..100) |_| {
                if (kill(-pid, 0) != 0) { group_gone = true; break; }
                var reap_wait: c.timespec = .{ .sec = 0, .nsec = 1_000_000 };
                _ = c.nanosleep(&reap_wait, null);
            }
            out.cleanup_observed = if (group_gone) 1 else 0;
            out.exit_code = if ((status & 0x7f) == 0) (status >> 8) & 0xff else 128 + (status & 0x7f);
            return @intFromEnum(Err.ok);
        }
        if (rc < 0 and lastErrno() != .INTR) return @intFromEnum(Err.io);
        if (timeout_ms > 0 and monotonicMs() >= deadline_ms) {
            out.timed_out = 1;
            break;
        }
        if (should_cancel) |check| {
            if (check(userdata) != 0) break;
        }
        var req: c.timespec = .{ .sec = 0, .nsec = 1_000_000 };
        _ = c.nanosleep(&req, null);
    }

    // Keep the leader unreaped until escalation so descendants cannot escape
    // the group kill merely because the leader responded to TERM.
    _ = kill(-pid, @intCast(@intFromEnum(c.SIG.TERM)));
    var grace: c.timespec = .{ .sec = 0, .nsec = 100_000_000 };
    _ = c.nanosleep(&grace, null);
    _ = kill(-pid, @intCast(@intFromEnum(c.SIG.KILL)));
    _ = kill(pid, @intCast(@intFromEnum(c.SIG.KILL)));
    var wrc = waitpid(pid, &status, 0);
    while (wrc < 0 and lastErrno() == .INTR) wrc = waitpid(pid, &status, 0);
    var group_gone = false;
    for (0..100) |_| {
        if (kill(-pid, 0) != 0) { group_gone = true; break; }
        var reap_wait: c.timespec = .{ .sec = 0, .nsec = 1_000_000 };
        _ = c.nanosleep(&reap_wait, null);
    }
    out.cleanup_observed = if (wrc == pid and group_gone) 1 else 0;
    out.exit_code = -1;
    return @intFromEnum(Err.ok);
}
