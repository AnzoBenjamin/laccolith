const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const header = @import("laccolith_abi.zig");

// Filesystem observations must come from the same stable regular file. A
// descriptor pins the object, but cannot by itself rule out a replaced name.
const StatInfo = struct {
    mode: u32,
    size: i64,
    nlink: u32,
    ino: u64,
    device: u64,
    mtime: [2]i64,
    ctime: [2]i64,
};

const stat_mask: std.os.linux.STATX = .{
    .TYPE = true,
    .MODE = true,
    .SIZE = true,
    .NLINK = true,
    .INO = true,
    .MTIME = true,
    .CTIME = true,
};

fn linuxInfo(st: std.os.linux.Statx) ?StatInfo {
    const mask: u32 = @bitCast(stat_mask);
    if (@as(u32, @bitCast(st.mask)) & mask != mask or st.size > std.math.maxInt(i64)) return null;
    return .{ .mode = st.mode, .nlink = st.nlink, .size = @intCast(st.size), .ino = st.ino, .device = (@as(u64, st.dev_major) << 32) | st.dev_minor, .mtime = .{ st.mtime.sec, st.mtime.nsec }, .ctime = .{ st.ctime.sec, st.ctime.nsec } };
}

fn posixInfo(st: c.Stat) StatInfo {
    return .{ .mode = st.mode, .nlink = @intCast(st.nlink), .size = st.size, .ino = st.ino, .device = @bitCast(@as(i64, st.dev)), .mtime = .{ st.mtime().sec, st.mtime().nsec }, .ctime = .{ st.ctime().sec, st.ctime().nsec } };
}

fn statFd(fd: i32) ?StatInfo {
    if (builtin.os.tag == .linux) {
        var st: std.os.linux.Statx = undefined;
        const rc = std.os.linux.statx(fd, "", std.os.linux.AT.EMPTY_PATH, stat_mask, &st);
        if (std.os.linux.errno(rc) != .SUCCESS) return null;
        return linuxInfo(st);
    } else {
        var st: c.Stat = undefined;
        if (c.fstat(fd, &st) != 0) return null;
        return posixInfo(st);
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
        const rc = std.os.linux.statx(dirfd, path, std.os.linux.AT.SYMLINK_NOFOLLOW, stat_mask, &st);
        const e = std.os.linux.errno(rc);
        if (e == .SUCCESS) return .{ .ok = linuxInfo(st) orelse return .{ .err = .io } };
        if (e == .NOENT) return .not_found;
        return .{ .err = mapErrno(e) };
    } else {
        var st: c.Stat = std.mem.zeroes(c.Stat);
        if (c.fstatat(dirfd, path, &st, c.AT.SYMLINK_NOFOLLOW) == 0) {
            return .{ .ok = posixInfo(st) };
        }
        const e = lastErrno();
        if (e == .NOENT) return .not_found;
        return .{ .err = mapErrno(e) };
    }
}

pub const ABI_VERSION: u32 = 6;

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
    durability_uncertain = 10,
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

// Compare independently compiled declarations, including equal-sized swaps.
fn checkLayout(comptime Z: type, comptime C: type) void {
    if (@sizeOf(Z) != @sizeOf(C) or @alignOf(Z) != @alignOf(C) or
        std.meta.fieldNames(Z).len != std.meta.fieldNames(C).len)
        @compileError("laccolith-sys ABI layout mismatch");
    for (std.meta.fieldNames(Z)) |field| {
        const native = @FieldType(Z, field);
        const other = @FieldType(C, field);
        if (@offsetOf(Z, field) != @offsetOf(C, field) or
            @sizeOf(native) != @sizeOf(other) or
            !sameAbi(native, other))
            @compileError("laccolith-sys ABI field mismatch: " ++ field);
    }
}

// C pointers translate to [*c]T. Compare their depth, pointee and constness
// while allowing Zig's explicit nullable and sentinel pointer spelling.
fn sameAbi(comptime Z: type, comptime C: type) bool {
    if (Z == C or (Z == Caps and C == header.laccolith_sys_caps_t) or
        (Z == ProcMetadata and C == header.laccolith_sys_proc_metadata_t) or
        (Z == ProcResult and C == header.laccolith_sys_proc_result_t)) return true;
    if (@typeInfo(Z) == .optional) return sameAbi(@typeInfo(Z).optional.child, C);
    if (@typeInfo(Z) != .pointer or @typeInfo(C) != .pointer) return false;
    const a = @typeInfo(Z).pointer;
    const b = @typeInfo(C).pointer;
    return a.size != .slice and a.attrs.@"const" == b.attrs.@"const" and sameAbi(a.child, b.child);
}

fn checkSignature(comptime name: []const u8, comptime Z: type) void {
    const z = @typeInfo(Z).@"fn";
    const h = @typeInfo(@TypeOf(@field(header, name))).@"fn";
    if (z.return_type != h.return_type or z.param_types.len != h.param_types.len or
        !std.meta.eql(z.attrs, h.attrs)) @compileError("laccolith-sys ABI signature mismatch: " ++ name);
    for (z.param_types, h.param_types) |a, b| {
        if (!sameAbi(a.?, b.?)) @compileError("laccolith-sys ABI signature mismatch: " ++ name ++ " " ++ @typeName(a.?) ++ " vs " ++ @typeName(b.?));
    }
}

comptime {
    @setEvalBranchQuota(10000);
    if (ABI_VERSION != header.LACCOLITH_SYS_ABI_VERSION)
        @compileError("laccolith-sys ABI version mismatch");
    if (header.laccolith_sys_cancel_fn != ?*const fn (?*anyopaque) callconv(.c) c_int)
        @compileError("laccolith-sys ABI callback mismatch: cancellation");
    checkSignature("laccolith_sys_abi_version", @TypeOf(laccolith_sys_abi_version));
    checkSignature("laccolith_sys_term_size_v5", @TypeOf(laccolith_sys_term_size_v5));
    checkSignature("laccolith_sys_capabilities", @TypeOf(laccolith_sys_capabilities));
    checkSignature("laccolith_sys_open_workspace", @TypeOf(laccolith_sys_open_workspace));
    checkSignature("laccolith_sys_close_workspace", @TypeOf(laccolith_sys_close_workspace));
    checkSignature("laccolith_sys_sync_parent_v5", @TypeOf(laccolith_sys_sync_parent_v5));
    checkSignature("laccolith_sys_read_file_nofollow", @TypeOf(laccolith_sys_read_file_nofollow));
    checkSignature("laccolith_sys_read_file_mode_nofollow_v2", @TypeOf(laccolith_sys_read_file_mode_nofollow_v2));
    checkSignature("laccolith_sys_unlink_nofollow", @TypeOf(laccolith_sys_unlink_nofollow));
    checkSignature("laccolith_sys_move_nofollow_v2", @TypeOf(laccolith_sys_move_nofollow_v2));
    checkSignature("laccolith_sys_create_atomic_nofollow", @TypeOf(laccolith_sys_create_atomic_nofollow));
    checkSignature("laccolith_sys_create_atomic_mode_nofollow_v2", @TypeOf(laccolith_sys_create_atomic_mode_nofollow_v2));
    checkSignature("laccolith_sys_write_atomic_nofollow", @TypeOf(laccolith_sys_write_atomic_nofollow));
    checkSignature("laccolith_sys_create_observed_v6", @TypeOf(laccolith_sys_create_observed_v6));
    checkSignature("laccolith_sys_free", @TypeOf(laccolith_sys_free));
    checkSignature("laccolith_sys_run_process_v3", @TypeOf(laccolith_sys_run_process_v3));
    checkSignature("laccolith_sys_run_process_v4", @TypeOf(laccolith_sys_run_process_v4));
    checkSignature("laccolith_sys_run_process_v6", @TypeOf(laccolith_sys_run_process_v6));
    for (std.meta.fieldNames(Launch)) |field| {
        var upper: [field.len]u8 = undefined;
        for (field, 0..) |ch, i| upper[i] = std.ascii.toUpper(ch);
        const name = "LACCOLITH_LAUNCH_" ++ upper;
        if (@field(header, name) != @backingInt(@field(Launch, field)))
            @compileError("laccolith-sys ABI launch mismatch: " ++ name);
    }
    checkLayout(Caps, header.laccolith_sys_caps_t);
    checkLayout(ProcResult, header.laccolith_sys_proc_result_t);
    checkLayout(ProcMetadata, header.laccolith_sys_proc_metadata_t);
    for (std.meta.fieldNames(Err)) |field| {
        var upper: [field.len]u8 = undefined;
        for (field, 0..) |ch, i| upper[i] = std.ascii.toUpper(ch);
        const value = @backingInt(@field(Err, field));
        const name = if (value == 0) "LACCOLITH_OK" else "LACCOLITH_ERR_" ++ upper;
        if (@field(header, name) != value)
            @compileError("laccolith-sys ABI error mismatch: " ++ name);
    }
}

fn lastErrno() c.E {
    return @fromBackingInt(@intCast(c._errno().*));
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

export fn laccolith_sys_term_size_v5(cols: *u32, rows: *u32) void {
    var ws: c.winsize = std.mem.zeroes(c.winsize);
    const valid = c.ioctl(1, c.T.IOCGWINSZ, @intFromPtr(&ws)) == 0;
    cols.* = if (valid and ws.col > 0) ws.col else 80;
    rows.* = if (valid and ws.row > 0) ws.row else 24;
}

export fn laccolith_sys_capabilities(out_caps: ?*Caps) void {
    const caps = out_caps orelse return;
    const tty: u32 = @intFromBool(c.isatty(1) == 1);
    var cols: u32 = undefined;
    var rows: u32 = undefined;
    laccolith_sys_term_size_v5(&cols, &rows);
    const is_posix: u32 = if (builtin.os.tag == .linux or builtin.os.tag == .macos) 1 else 0;
    var probe: [2]c_int = undefined;
    const has_pty = openPty(&probe);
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
    const path = root_path orelse return @backingInt(Err.invalid_path);
    const out = out_dirfd orelse return @backingInt(Err.invalid_path);
    const flags: c.O = .{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
        .CLOEXEC = true,
    };
    const fd = c.open(path, flags);
    if (fd < 0) return @backingInt(mapErrno(lastErrno()));
    out.* = fd;
    return @backingInt(Err.ok);
}

export fn laccolith_sys_close_workspace(dirfd: i32) i32 {
    if (dirfd < 0) return @backingInt(Err.invalid_path);
    if (c.close(dirfd) != 0) return @backingInt(mapErrno(lastErrno()));
    return @backingInt(Err.ok);
}

const ParentWalk = struct {
    parent_fd: i32,
    owned_parent: bool,
    leaf: []const u8,
};

const FileError = error{
    InvalidPath,
    SymlinkRejected,
    NonRegularFile,
    NotFound,
    Permission,
    TooLarge,
    Io,
    NoMem,
    Unavailable,
};

fn asError(code: Err) FileError {
    return switch (code) {
        .invalid_path => error.InvalidPath,
        .symlink_rejected => error.SymlinkRejected,
        .non_regular_file => error.NonRegularFile,
        .not_found => error.NotFound,
        .permission => error.Permission,
        .too_large => error.TooLarge,
        .io => error.Io,
        .no_mem => error.NoMem,
        .unavailable => error.Unavailable,
        .ok, .durability_uncertain => unreachable,
    };
}

fn abiError(e: FileError) i32 {
    const code: Err = switch (e) {
        error.InvalidPath => .invalid_path,
        error.SymlinkRejected => .symlink_rejected,
        error.NonRegularFile => .non_regular_file,
        error.NotFound => .not_found,
        error.Permission => .permission,
        error.TooLarge => .too_large,
        error.Io => .io,
        error.NoMem => .no_mem,
        error.Unavailable => .unavailable,
    };
    return @backingInt(code);
}

fn walkParentDirs(root_dirfd: i32, rel: []const u8) FileError!ParentWalk {
    if (root_dirfd < 0) return error.InvalidPath;
    var fd = root_dirfd;
    errdefer if (fd != root_dirfd) {
        _ = c.close(fd);
    };
    var it = std.mem.splitScalar(u8, rel, '/');
    while (it.next()) |part| {
        if (part.len == 0 or part.len >= 256 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, ".."))
            return error.InvalidPath;
        if (it.index == null) return .{ .parent_fd = fd, .owned_parent = fd != root_dirfd, .leaf = part };
        var buf: [256]u8 = undefined;
        @memcpy(buf[0..part.len], part);
        buf[part.len] = 0;
        const next = c.openat(fd, @ptrCast(&buf), .{
            .ACCMODE = .RDONLY,
            .DIRECTORY = true,
            .NOFOLLOW = true,
            .CLOEXEC = true,
        });
        if (next < 0) return asError(mapErrno(lastErrno()));
        if (fd != root_dirfd) _ = c.close(fd);
        fd = next;
    }
    return error.InvalidPath;
}

// A failed sync after namespace installation cannot be reported as a
// pre-installation error. Injection points exist only in Zig test builds.
const SyncPoint = enum { file, parent, destination, source };
var injected_sync_failure: ?SyncPoint = null;

fn synced(fd: i32, point: SyncPoint) bool {
    if (builtin.is_test and injected_sync_failure == point) return false;
    while (c.fsync(fd) != 0) if (lastErrno() != .INTR) return false;
    return true;
}

// The ABI maps two distinct phases to integer codes. Keep them separate
// internally so a failed directory sync can never enter a cleanup path.
const Installation = union(enum) {
    failed: FileError,
    applied,
    durability_uncertain,

    fn code(self: Installation) i32 {
        return switch (self) {
            .failed => |err| abiError(err),
            .applied => @backingInt(Err.ok),
            .durability_uncertain => @backingInt(Err.durability_uncertain),
        };
    }

    fn installed(synced_all: bool) Installation {
        return if (synced_all) .applied else .durability_uncertain;
    }
};

export fn laccolith_sys_sync_parent_v5(dirfd: i32, rel_path: ?[*:0]const u8) i32 {
    const path = rel_path orelse return @backingInt(Err.invalid_path);
    const walk = walkParentDirs(dirfd, std.mem.span(path)) catch |e| return abiError(e);
    defer if (walk.owned_parent) {
        _ = c.close(walk.parent_fd);
    };
    return if (synced(walk.parent_fd, .parent)) @backingInt(Err.ok) else @backingInt(Err.io);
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
    const path_ptr = rel_path orelse return @backingInt(Err.invalid_path);
    const out_b = out_buf orelse return @backingInt(Err.invalid_path);
    const out_l = out_len orelse return @backingInt(Err.invalid_path);
    out_b.* = null;
    out_l.* = 0;

    const rel_slice = std.mem.span(path_ptr);
    const walk = walkParentDirs(dirfd, rel_slice) catch |e| return abiError(e);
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
    if (fd < 0) return @backingInt(mapErrno(lastErrno()));
    defer _ = c.close(fd);

    const st = statFd(fd) orelse return @backingInt(Err.io);

    const file_type = st.mode & c.S.IFMT;
    if (file_type == c.S.IFLNK) return @backingInt(Err.symlink_rejected);
    if (file_type != c.S.IFREG or st.nlink != 1) return @backingInt(Err.non_regular_file);
    // The receipt format covers ordinary permissions. Do not project away
    // set-id or sticky bits and then treat the resulting basis as unchanged.
    if (out_mode != null and st.mode & 0o7000 != 0) return @backingInt(Err.unavailable);

    const file_size: usize = if (st.size > 0) @intCast(st.size) else 0;
    if (file_size > max_bytes) return @backingInt(Err.too_large);

    const bytes = readSnapshot(fd, file_size, st, walk.parent_fd, @ptrCast(&leaf_buf)) catch |err| return abiError(err);
    out_b.* = bytes.ptr;
    out_l.* = bytes.len;
    if (out_mode) |mode| mode.* = st.mode & 0o777;
    return @backingInt(Err.ok);
}

fn readSnapshot(fd: i32, size: usize, before: StatInfo, parent: i32, leaf: [*:0]const u8) FileError![]u8 {
    const raw = c.malloc(@max(size, 1)) orelse return error.NoMem;
    errdefer c.free(raw);
    const bytes = @as([*]u8, @ptrCast(raw))[0..size];
    var total: usize = 0;
    while (total < size) {
        const remaining = bytes[total..];
        const n = c.read(fd, remaining.ptr, remaining.len);
        if (n < 0) {
            const e = lastErrno();
            if (e == .INTR) continue;
            return asError(mapErrno(e));
        }
        if (n == 0) return error.Io;
        total += @intCast(n);
    }
    if (!std.meta.eql(before, statFd(fd) orelse return error.Io)) return error.Io;
    switch (statAtNofollow(parent, leaf)) {
        .ok => |after| if (!std.meta.eql(before, after)) return error.Io,
        .not_found => return error.NotFound,
        .err => |e| return asError(e),
    }
    return bytes;
}

export fn laccolith_sys_unlink_nofollow(dirfd: i32, rel_path: ?[*:0]const u8) i32 {
    return unlinkNoFollow(dirfd, rel_path).code();
}

fn unlinkNoFollow(dirfd: i32, rel_path: ?[*:0]const u8) Installation {
    const path = rel_path orelse return .{ .failed = error.InvalidPath };
    const walk = walkParentDirs(dirfd, std.mem.span(path)) catch |e| return .{ .failed = e };
    defer if (walk.owned_parent) {
        _ = c.close(walk.parent_fd);
    };
    var buf: [256]u8 = undefined;
    @memcpy(buf[0..walk.leaf.len], walk.leaf);
    buf[walk.leaf.len] = 0;
    const leaf: [*:0]const u8 = @ptrCast(&buf);
    switch (statAtNofollow(walk.parent_fd, leaf)) {
        .ok => |st| {
            if (st.mode & c.S.IFMT != c.S.IFREG or st.nlink != 1) return .{ .failed = error.NonRegularFile };
        },
        .not_found => return .{ .failed = error.NotFound },
        .err => |e| return .{ .failed = asError(e) },
    }
    if (c.unlinkat(walk.parent_fd, leaf, 0) != 0) return .{ .failed = asError(mapErrno(lastErrno())) };
    return Installation.installed(synced(walk.parent_fd, .parent));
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
    return moveNoFollow(dirfd, src, dst).code();
}

fn moveNoFollow(dirfd: i32, src: ?[*:0]const u8, dst: ?[*:0]const u8) Installation {
    const from = walkParentDirs(dirfd, std.mem.span(src orelse return .{ .failed = error.InvalidPath })) catch |e| return .{ .failed = e };
    defer if (from.owned_parent) {
        _ = c.close(from.parent_fd);
    };
    const to = walkParentDirs(dirfd, std.mem.span(dst orelse return .{ .failed = error.InvalidPath })) catch |e| return .{ .failed = e };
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
            if (st.mode & c.S.IFMT != c.S.IFREG or st.nlink != 1) return .{ .failed = error.NonRegularFile };
        },
        .not_found => return .{ .failed = error.NotFound },
        .err => |e| return .{ .failed = asError(e) },
    }
    const result = renameExclusive(from.parent_fd, old, to.parent_fd, new);
    if (result != .ok) return .{ .failed = asError(result) };
    const destination = synced(to.parent_fd, .destination);
    const source = from.parent_fd == to.parent_fd or synced(from.parent_fd, .source);
    return Installation.installed(destination and source);
}

export fn laccolith_sys_create_atomic_nofollow(dirfd: i32, rel_path: ?[*:0]const u8, data: ?[*]const u8, len: usize) i32 {
    return writeAtomic(dirfd, rel_path, data, len, false, null, null).code();
}

export fn laccolith_sys_create_atomic_mode_nofollow_v2(dirfd: i32, rel_path: ?[*:0]const u8, data: ?[*]const u8, len: usize, mode: u32) i32 {
    if (mode > 0o777) return @backingInt(Err.invalid_path);
    return writeAtomic(dirfd, rel_path, data, len, false, @intCast(mode), null).code();
}

export fn laccolith_sys_write_atomic_nofollow(dirfd: i32, rel_path: ?[*:0]const u8, data: ?[*]const u8, len: usize) i32 {
    return writeAtomic(dirfd, rel_path, data, len, true, null, null).code();
}

export fn laccolith_sys_create_observed_v6(dirfd: i32, rel_path: ?[*:0]const u8, data: ?[*]const u8, len: usize, out_mode: *u32) i32 {
    return writeAtomic(dirfd, rel_path, data, len, false, null, out_mode).code();
}

fn writeAtomic(
    dirfd: i32,
    rel_path: ?[*:0]const u8,
    data: ?[*]const u8,
    len: usize,
    replace: bool,
    restore_mode: ?c.mode_t,
    out_mode: ?*u32,
) Installation {
    const path_ptr = rel_path orelse return .{ .failed = error.InvalidPath };
    if (len > 0 and data == null) return .{ .failed = error.InvalidPath };

    const rel_slice = std.mem.span(path_ptr);
    const walk = walkParentDirs(dirfd, rel_slice) catch |e| return .{ .failed = e };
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
            if (ftype == c.S.IFLNK) return .{ .failed = error.SymlinkRejected };
            if (ftype != c.S.IFREG or existing_st.nlink != 1) return .{ .failed = error.NonRegularFile };
            if (!replace) return .{ .failed = error.Io };
            if (existing_st.mode & 0o7000 != 0) return .{ .failed = error.Unavailable };
            exact_mode = @intCast(existing_st.mode & 0o777);
        },
        .not_found => {},
        .err => |e| return .{ .failed = asError(e) },
    }

    // Create unique temp file in parent directory without following symlinks.
    const pid: u64 = @intCast(c.getpid());
    const seq: u64 = tmp_counter.fetchAdd(1, .monotonic);
    var tmp_name_buf: [128]u8 = undefined;
    const tmp_slice = std.fmt.bufPrint(tmp_name_buf[0..127], ".laccolith.tmp.{d}.{d}", .{ pid, seq }) catch {
        return .{ .failed = error.Io };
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
    const bytes = if (data) |src| src[0..len] else &.{};
    installTemp(walk.parent_fd, tmp_ptr, @ptrCast(&leaf_buf), bytes, create_flags, initial_mode, exact_mode, replace, out_mode) catch |e| return .{ .failed = e };
    return Installation.installed(synced(walk.parent_fd, .parent));
}

// All fallible operations here precede the atomic rename. Cleanup must
// never remove a new object that reused the temporary name afterwards.
fn installTemp(parent: i32, tmp: [*:0]const u8, leaf: [*:0]const u8, data: []const u8, flags: c.O, initial_mode: c.mode_t, exact_mode: ?c.mode_t, replace: bool, out_mode: ?*u32) FileError!void {
    const fd = c.openat(parent, tmp, flags, initial_mode);
    if (fd < 0) return asError(mapErrno(lastErrno()));
    errdefer _ = c.unlinkat(parent, tmp, 0);
    {
        errdefer _ = c.close(fd);
        var written: usize = 0;
        while (written < data.len) {
            const n = c.write(fd, data.ptr + written, data.len - written);
            if (n < 0) {
                const e = lastErrno();
                if (e == .INTR) continue;
                return asError(mapErrno(e));
            }
            if (n == 0) return error.Io;
            written += @intCast(n);
        }
        if (exact_mode) |mode| {
            if (c.fchmod(fd, mode) != 0) return asError(mapErrno(lastErrno()));
        }
        if (out_mode) |mode| mode.* = (statFd(fd) orelse return error.Io).mode & 0o777;
        if (!synced(fd, .file)) return error.Io;
    }
    if (c.close(fd) != 0) return error.Io;
    if (replace) {
        if (c.renameat(parent, tmp, parent, leaf) != 0) return asError(mapErrno(lastErrno()));
    } else {
        const result = renameExclusive(parent, tmp, parent, leaf);
        if (result != .ok) return asError(result);
    }
}

export fn laccolith_sys_free(ptr: ?*anyopaque) void {
    if (ptr) |p| c.free(p);
}

const ProcMetadata = extern struct {
    launch: u32,
    capture_error: u32,
    stdout_omitted: usize,
    stderr_omitted: usize,
};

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
extern "c" fn openpty(master: *c_int, slave: *c_int, name: ?[*:0]u8, attrs: ?*const c.termios, size: ?*const c.winsize) c_int;
extern "c" fn closefrom(low_fd: c_int) void;
extern "c" fn getdtablesize() c_int;
extern "c" fn chdir(path: [*:0]const u8) c_int;
extern "c" fn setsid() c.pid_t;
extern "c" fn execve(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) c_int;
extern "c" fn kill(pid: c.pid_t, sig: c_int) c_int;
extern "c" fn waitpid(pid: c.pid_t, status: *c_int, options: c_int) c.pid_t;
extern "c" fn _exit(status: c_int) noreturn;

fn openPty(fds: *[2]c_int) bool {
    return openpty(&fds[0], &fds[1], null, null, null) == 0;
}

// Set up descriptors in the child without allocating. Descriptor 3 can
// carry one installer lock or a one-use report pipe to the exec relay.
fn childStdio(out: c_int, err: c_int, pty: bool, retained_lock_fd: c_int, report: c_int) error{Io}!c_int {
    const input = if (pty) out else c.open("/dev/null", .{ .ACCMODE = .RDONLY });
    if (input < 0 or (pty and c.ioctl(input, header.LACCOLITH_TIOCSCTTY, @as(usize, 0)) < 0)) return error.Io;
    if (c.dup2(input, 0) < 0 or c.dup2(out, 1) < 0 or c.dup2(if (pty) out else err, 2) < 0)
        return error.Io;
    const slot: c_int = if (retained_lock_fd >= 0) blk: {
        if (retained_lock_fd < 3 or c.dup2(retained_lock_fd, 3) < 0 or
            c.fcntl(3, c.F.SETFD, @as(c_int, 0)) < 0) return error.Io;
        break :blk 4;
    } else 3;
    if (c.dup2(report, slot) < 0 or c.fcntl(slot, c.F.SETFD, @as(c_int, c.FD_CLOEXEC)) < 0) return error.Io;
    const first = slot + 1;
    if (builtin.os.tag == .macos) {
        var fd = getdtablesize();
        if (fd < 0) return error.Io;
        while (fd > first) {
            fd -= 1;
            _ = c.close(fd);
        }
    } else closefrom(first);
    return slot;
}

const Launch = enum(u32) { unknown = 0, executed = 1, setup_failed = 2, exec_failed = 3, missing = 4 };
const Child = struct { pid: c.pid_t, stdout: c_int, stderr: c_int, report: c_int };

// One byte on failure, close-on-exec on success. No allocation or callbacks
// after fork. The parent never waits indefinitely for the status pipe.
fn childFailed(report: c_int, reason: Launch) noreturn {
    const byte: u8 = @intCast(@backingInt(reason));
    while (c.write(report, @ptrCast(&byte), 1) < 0 and lastErrno() == .INTR) {}
    _exit(if (reason == .setup_failed) 126 else 127);
}

fn launchStatus(fd: c_int) Launch {
    var reason: u8 = undefined;
    const n = c.read(fd, @ptrCast(&reason), 1);
    if (n == 0) return .executed;
    if (n < 0) return .unknown;
    return switch (reason) {
        @backingInt(Launch.setup_failed) => .setup_failed,
        @backingInt(Launch.exec_failed) => .exec_failed,
        @backingInt(Launch.missing) => .missing,
        else => .unknown,
    };
}

const GroupState = union(enum) { present, absent, unknown: c.E };
fn groupState(pid: c.pid_t) GroupState {
    if (kill(-pid, 0) == 0) return .present;
    const e = lastErrno();
    return if (e == .SRCH) .absent else .{ .unknown = e };
}

fn tick() void {
    var req: c.timespec = .{ .sec = 0, .nsec = 1_000_000 };
    _ = c.nanosleep(&req, null);
}

// Cleanup has its own small, fixed allowance even when execution consumed
// the entire deadline. Never spend it twice or use a blocking final wait.
fn cleanup(pid: c.pid_t, already_reaped: bool) bool {
    const started = monotonicMs();
    if (!already_reaped) {
        _ = kill(-pid, @intCast(@backingInt(c.SIG.TERM)));
        if (started) |start| {
            for (0..25) |_| {
                const now = monotonicMs() orelse break;
                if (now >= start +| 25) break;
                tick();
            }
        }
    }
    _ = kill(-pid, @intCast(@backingInt(c.SIG.KILL)));
    if (!already_reaped) _ = kill(pid, @intCast(@backingInt(c.SIG.KILL)));
    var reaped = already_reaped;
    var status: c_int = 0;
    // A failed clock cannot extend the grace period or trap the parent in
    // cleanup. Still allow a bounded number of nonblocking reap attempts.
    var stalled: usize = 0;
    while (stalled < 175) {
        if (started) |start| {
            if (monotonicMs()) |now| {
                if (now >= start +| 200) return false;
            } else stalled += 1;
        } else stalled += 1;
        if (!reaped) {
            const rc = waitpid(pid, &status, c.W.NOHANG);
            if (rc < 0 and lastErrno() != .INTR) return false;
            reaped = rc == pid;
        }
        if (reaped) switch (groupState(pid)) {
            .absent => return true,
            .unknown => return false,
            .present => {
                // An inherited subreaper role (e.g. dune exec on Linux)
                // can leave grandchildren waiting for us. Reap only this
                // private group, within the original cleanup allowance.
                if (waitpid(-pid, &status, c.W.NOHANG) > 0) continue;
            },
        };
        tick();
    }
    return false;
}

fn closePair(fds: [2]c_int) void {
    _ = c.close(fds[0]);
    _ = c.close(fds[1]);
}

fn spawnChild(
    cwd: ?[*:0]const u8,
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
    pty: bool,
    retained_lock_fd: c_int,
) FileError!Child {
    const prog = argv[0] orelse return error.InvalidPath;
    var out_pipe: [2]c_int = undefined;
    if (pty) {
        if (!openPty(&out_pipe)) return error.Unavailable;
    } else if (pipe(&out_pipe) != 0) return asError(mapErrno(lastErrno()));
    errdefer closePair(out_pipe);
    var err_pipe: [2]c_int = undefined;
    if (pipe(&err_pipe) != 0) return asError(mapErrno(lastErrno()));
    errdefer closePair(err_pipe);
    var status_pipe: [2]c_int = undefined;
    if (pipe(&status_pipe) != 0) return asError(mapErrno(lastErrno()));
    errdefer _ = c.close(status_pipe[0]);
    // Keep this writer above stdio and the optional installer lock slot.
    const report = c.fcntl(status_pipe[1], c.F.DUPFD_CLOEXEC, @as(c_int, 5));
    _ = c.close(status_pipe[1]);
    if (report < 0) return error.Io;
    defer _ = c.close(report);
    const nonblocking: u32 = @bitCast(c.O{ .NONBLOCK = true });
    if (c.fcntl(status_pipe[0], c.F.SETFL, nonblocking) < 0) return error.Io;
    const pid = c.fork();
    if (pid < 0) return asError(mapErrno(lastErrno()));
    if (pid == 0) {
        if (setsid() < 0) childFailed(report, .setup_failed);
        const slot = childStdio(out_pipe[1], err_pipe[1], pty, retained_lock_fd, report) catch childFailed(report, .setup_failed);
        if (cwd) |dir| {
            if (chdir(dir) != 0) childFailed(slot, .setup_failed);
        }
        _ = execve(prog, argv, envp);
        childFailed(slot, switch (lastErrno()) {
            // ENOENT can also mean that an existing script's interpreter
            // or the executable's dynamic loader was missing.
            .NOENT, .NOTDIR => if (c.access(prog, 0) == 0) .exec_failed else .missing,
            else => .exec_failed,
        });
    }
    _ = c.close(out_pipe[1]);
    _ = c.close(err_pipe[1]);
    return .{ .pid = pid, .stdout = out_pipe[0], .stderr = err_pipe[0], .report = status_pipe[0] };
}

fn monotonicMs() ?i64 {
    var ts: c.timespec = undefined;
    if (c.clock_gettime(c.CLOCK.MONOTONIC, &ts) != 0) return null;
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
    pty: i32,
    retained_lock_fd: i32,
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
    pty: i32,
    retained_lock_fd: i32,
    should_cancel: ?*const fn (?*anyopaque) callconv(.c) c_int,
    userdata: ?*anyopaque,
    out_res: ?*ProcResult,
) i32 {
    return laccolith_sys_run_process_v6(cwd, argv, timeout_ms, max_output_bytes, envp, pty, retained_lock_fd, should_cancel, userdata, out_res, null);
}

export fn laccolith_sys_run_process_v6(
    cwd: ?[*:0]const u8,
    argv: ?[*:null]const ?[*:0]const u8,
    timeout_ms: u32,
    max_output_bytes: usize,
    envp: [*:null]const ?[*:0]const u8,
    pty: i32,
    retained_lock_fd: i32,
    should_cancel: ?*const fn (?*anyopaque) callconv(.c) c_int,
    userdata: ?*anyopaque,
    out_res: ?*ProcResult,
    metadata: ?*ProcMetadata,
) i32 {
    var details = std.mem.zeroes(ProcMetadata);
    defer if (metadata) |dest| {
        dest.* = details;
    };
    const out = out_res orelse return @backingInt(Err.invalid_path);
    out.* = std.mem.zeroes(ProcResult);
    out.exit_code = -1;

    const argv_ptr = argv orelse return @backingInt(Err.invalid_path);
    const start = monotonicMs() orelse return @backingInt(Err.unavailable);
    const deadline_ms = start +| @as(i64, timeout_ms);
    const child = spawnChild(cwd, argv_ptr, envp, pty != 0, retained_lock_fd) catch |e| return abiError(e);
    const pid = child.pid;
    defer _ = c.close(child.report);

    var capacities: [2]usize = .{ 0, 0 };
    var limits: [2]usize = .{ max_output_bytes, max_output_bytes };
    var open_fds: usize = 2;
    var pfds: [2]c.pollfd = .{
        .{ .fd = child.stdout, .events = c.POLL.IN, .revents = 0 },
        .{ .fd = child.stderr, .events = c.POLL.IN, .revents = 0 },
    };
    var tmp_buf: [4096]u8 = undefined;

    var stopped = false;
    while (open_fds > 0) {
        var wait_ms: c_int = if (should_cancel != null) 50 else -1;
        if (timeout_ms > 0) {
            const now = monotonicMs() orelse {
                // The child may have run. Preserve the partial observation
                // and its cleanup, without inventing an exit or timeout.
                stopped = true;
                out.truncated = 1;
                details.capture_error = 1;
                break;
            };
            if (now >= deadline_ms) {
                out.timed_out = 1;
                break;
            }
            const rem = deadline_ms - now;
            wait_ms = if (rem > 50) 50 else @intCast(rem);
        }

        if (should_cancel) |check| {
            stopped = check(userdata) != 0;
            if (stopped) break;
        }
        const prc = c.poll(&pfds, 2, wait_ms);
        if (prc < 0) {
            if (lastErrno() == .INTR) continue;
            out.truncated = 1;
            details.capture_error = 1;
            break;
        }
        if (prc == 0) continue;

        for (0..2) |idx| {
            if (pfds[idx].fd < 0) continue;
            if ((pfds[idx].revents & (c.POLL.IN | c.POLL.HUP | c.POLL.ERR)) != 0) {
                const n = c.read(pfds[idx].fd, &tmp_buf, tmp_buf.len);
                if (n > 0) {
                    const chunk = tmp_buf[0..@intCast(n)];
                    const buf = if (idx == 0) &out.stdout_buf else &out.stderr_buf;
                    const len = if (idx == 0) &out.stdout_len else &out.stderr_len;
                    const omitted = if (idx == 0) &details.stdout_omitted else &details.stderr_omitted;
                    const before = len.*;
                    appendBounded(buf, len, &capacities[idx], chunk, limits[idx], &out.truncated);
                    if (len.* - before < @min(chunk.len, limits[idx] - before)) {
                        // Allocation failed. Do not concatenate later bytes across the gap.
                        details.capture_error = 1;
                        limits[idx] = len.*;
                    }
                    omitted.* +|= chunk.len - (len.* - before);
                } else if (n < 0 and lastErrno() == .INTR) {
                    continue;
                } else {
                    // Linux PTY masters report EIO when the last slave closes.
                    if (n < 0 and !(pty != 0 and idx == 0 and lastErrno() == .IO)) {
                        details.capture_error = 1;
                        out.truncated = 1;
                    }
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
    while (out.timed_out == 0 and !stopped) {
        if (timeout_ms > 0) {
            const now = monotonicMs() orelse break;
            if (now >= deadline_ms) {
                out.timed_out = 1;
                break;
            }
        }
        const rc = waitpid(pid, &status, c.W.NOHANG);
        if (rc == pid) {
            out.cleanup_observed = @intFromBool(cleanup(pid, true));
            out.exit_code = if ((status & 0x7f) == 0) (status >> 8) & 0xff else 128 + (status & 0x7f);
            details.launch = @backingInt(launchStatus(child.report));
            return @backingInt(Err.ok);
        }
        if (rc < 0 and lastErrno() != .INTR) return @backingInt(Err.ok);
        if (should_cancel) |check| {
            if (check(userdata) != 0) break;
        }
        tick();
    }
    out.cleanup_observed = @intFromBool(cleanup(pid, false));
    return @backingInt(Err.ok);
}

test "single-name operations distinguish a pre-install fault from failed directory sync" {
    const expect = std.testing.expect;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = tmp.dir.handle;
    defer injected_sync_failure = null;
    const uncertain = @backingInt(Err.durability_uncertain);

    injected_sync_failure = .file;
    try expect(laccolith_sys_create_atomic_nofollow(root, "target", "before", 6) == @backingInt(Err.io));
    try expect(statAtNofollow(root, "target") == .not_found);
    var iter = tmp.dir.iterate();
    try expect(try iter.next(std.testing.io) == null);
    injected_sync_failure = .parent;
    try expect(laccolith_sys_create_atomic_nofollow(root, "target", "before", 6) == uncertain);
    try expect(statAtNofollow(root, "target").ok.size == 6);
    try expect(laccolith_sys_write_atomic_nofollow(root, "target", "after", 5) == uncertain);
    try expect(statAtNofollow(root, "target").ok.size == 5);
    try expect(laccolith_sys_unlink_nofollow(root, "target") == uncertain);
    try expect(statAtNofollow(root, "target") == .not_found);
    try expect(laccolith_sys_sync_parent_v5(root, "target") == @backingInt(Err.io));
    injected_sync_failure = null;
    try expect(laccolith_sys_sync_parent_v5(root, "target") == 0);
    try expect(laccolith_sys_sync_parent_v5(root, "../target") == @backingInt(Err.invalid_path));
}

test "both directories must sync after a move" {
    const expect = std.testing.expect;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = tmp.dir.handle;
    defer injected_sync_failure = null;
    try expect(c.mkdirat(root, "src", 0o700) == 0);
    try expect(c.mkdirat(root, "dst", 0o700) == 0);
    try expect(laccolith_sys_create_atomic_nofollow(root, "src/file", "x", 1) == 0);
    for ([_]SyncPoint{ .destination, .source }) |point| {
        injected_sync_failure = point;
        try expect(laccolith_sys_move_nofollow_v2(root, "src/file", "dst/file") == @backingInt(Err.durability_uncertain));
        injected_sync_failure = null;
        try expect(laccolith_sys_move_nofollow_v2(root, "dst/file", "src/file") == 0);
    }
}
