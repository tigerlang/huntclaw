const std = @import("std");
const builtin = @import("builtin");
const search = @import("search.zig");
const rcfile = @import("rcfile.zig");
const Io = std.Io;
const Dir = std.Io.Dir;

const skip_dirs = [_][]const u8{ ".git", "node_modules", ".zig-cache", "zig-out", "target", ".svn", ".hg" };

fn shouldSkipDir(name: []const u8, opts: *const search.Options) bool {
    if (opts.no_skip_list) return false;
    for (skip_dirs) |d| {
        if (std.mem.eql(u8, name, d)) return true;
    }
    for (opts.extra_skip_dirs) |d| {
        if (std.mem.eql(u8, name, d)) return true;
    }
    return false;
}

fn extMatches(path: []const u8, exts: []const []const u8) bool {
    if (std.mem.eql(u8, path, ".huntclaw-rc")) return false;
    if (exts.len == 0) return true;
    const dot = std.mem.lastIndexOfScalar(u8, path, '.') orelse return false;
    const ext = path[dot + 1 ..];
    for (exts) |e| {
        const want = if (e.len > 0 and e[0] == '.') e[1..] else e;
        if (std.mem.eql(u8, ext, want)) return true;
    }
    return false;
}

fn looksBinary(data: []const u8) bool {
    const n = @min(data.len, 8192);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        if (data[i] == 0) return true;
    }
    return false;
}

const max_file_size = 256 * 1024 * 1024;
const parallel_threshold = 8;

pub const SeenFiles = struct {
    map: std.StringHashMap(void),
    allocator: std.mem.Allocator,
};

fn markSeen(seen: *SeenFiles, key: []const u8) !bool {
    const gop = try seen.map.getOrPut(key);
    return !gop.found_existing;
}

pub fn process(
    gpa: std.mem.Allocator,
    io: Io,
    path: []const u8,
    compiled: *const search.Compiled,
    replacement: []const u8,
    opts: *const search.Options,
    stats: *search.Stats,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
    seen_files: ?*SeenFiles,
) !void {
    if (std.mem.eql(u8, path, "-")) {
        processStdin(gpa, io, compiled, replacement, opts, stats, stdout, stderr);
        return;
    }
    const cwd = Dir.cwd();
    const stat = cwd.statFile(io, path, .{}) catch |err| {
        stats.incErrors();
        try stderr.print("huntclaw: cannot access {s}: {t}\n", .{ path, err });
        return;
    };

    var canon_root: []const u8 = path;
    if (seen_files) |seen| {
        const resolved = cwd.realPathFileAlloc(io, path, seen.allocator) catch null;
        if (resolved) |r| canon_root = r;
    }

    if (stat.kind != .directory) {
        if (seen_files) |seen| {
            if (!try markSeen(seen, canon_root)) return;
        }
        try processFile(gpa, io, path, compiled, replacement, opts, stats, stdout, stderr);
        return;
    }

    var files = std.ArrayList([]const u8).empty;
    defer {
        for (files.items) |f| gpa.free(f);
        files.deinit(gpa);
    }
    try collect(gpa, io, path, opts, &files, stats, stderr, 0, "", canon_root, seen_files);

    if (files.items.len < parallel_threshold) {
        for (files.items) |f| try processFile(gpa, io, f, compiled, replacement, opts, stats, stdout, stderr);
        return;
    }

    try processParallel(gpa, io, files.items, compiled, replacement, opts, stats, stdout, stderr);
}

fn collect(
    gpa: std.mem.Allocator,
    io: Io,
    dir_path: []const u8,
    opts: *const search.Options,
    files: *std.ArrayList([]const u8),
    stats: *search.Stats,
    stderr: *Io.Writer,
    depth: usize,
    rel: []const u8,
    root: []const u8,
    seen_files: ?*SeenFiles,
) !void {
    var dir = Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch |err| {
        stats.incErrors();
        try stderr.print("huntclaw: cannot open {s}: {t}\n", .{ dir_path, err });
        return;
    };
    defer dir.close(io);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind == .directory) {
            if (shouldSkipDir(entry.name, opts)) continue;
            if (opts.max_depth) |max_d| {
                if (depth >= max_d) continue;
            }
            const child_rel = if (rel.len == 0) entry.name else try std.fs.path.join(gpa, &.{ rel, entry.name });
            defer if (rel.len != 0) gpa.free(child_rel);
            if (rcfile.anyMatch(opts.excludes, child_rel, true)) continue;
            const sub = try std.fs.path.join(gpa, &.{ dir_path, entry.name });
            defer gpa.free(sub);
            try collect(gpa, io, sub, opts, files, stats, stderr, depth + 1, child_rel, root, seen_files);
        } else if (entry.kind == .file) {
            if (!extMatches(entry.name, opts.exts)) continue;
            const child_rel = if (rel.len == 0) entry.name else try std.fs.path.join(gpa, &.{ rel, entry.name });
            defer if (rel.len != 0) gpa.free(child_rel);
            if (rcfile.anyMatch(opts.excludes, child_rel, false)) continue;
            const full = try std.fs.path.join(gpa, &.{ dir_path, entry.name });
            if (seen_files) |seen| {
                const key = try std.fs.path.resolve(seen.allocator, &.{ root, child_rel });
                if (!try markSeen(seen, key)) {
                    gpa.free(full);
                    continue;
                }
            }
            try files.append(gpa, full);
        }
    }
}

const Worker = struct {
    gpa: std.mem.Allocator,
    io: Io,
    files: []const []const u8,
    next: std.atomic.Value(usize),
    compiled: *const search.Compiled,
    replacement: []const u8,
    opts: *const search.Options,
    stats: *search.Stats,
    out_mutex: *Io.Mutex,
    stdout: *Io.Writer,
    stderr: *Io.Writer,

    fn run(self: *Worker) void {
        var line_buf: [4096]u8 = undefined;
        while (true) {
            const idx = self.next.fetchAdd(1, .monotonic);
            if (idx >= self.files.len) break;
            processFileBuffered(self.gpa, self.io, self.files[idx], self.compiled, self.replacement, self.opts, self.stats, &line_buf, self.out_mutex, self.stdout, self.stderr);
        }
    }
};

fn processParallel(
    gpa: std.mem.Allocator,
    io: Io,
    files: []const []const u8,
    compiled: *const search.Compiled,
    replacement: []const u8,
    opts: *const search.Options,
    stats: *search.Stats,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
) !void {
    const cpu_count = std.Thread.getCpuCount() catch 4;
    const n_threads = @max(1, @min(cpu_count, files.len));

    var out_mutex = Io.Mutex.init;
    var worker = Worker{
        .gpa = gpa,
        .io = io,
        .files = files,
        .next = std.atomic.Value(usize).init(0),
        .compiled = compiled,
        .replacement = replacement,
        .opts = opts,
        .stats = stats,
        .out_mutex = &out_mutex,
        .stdout = stdout,
        .stderr = stderr,
    };

    const threads = try gpa.alloc(std.Thread, n_threads - 1);
    defer gpa.free(threads);

    for (threads) |*t| {
        t.* = try std.Thread.spawn(.{}, Worker.run, .{&worker});
    }
    worker.run();
    for (threads) |t| t.join();
}

fn processStdin(
    gpa: std.mem.Allocator,
    io: Io,
    compiled: *const search.Compiled,
    replacement: []const u8,
    opts: *const search.Options,
    stats: *search.Stats,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
) void {
    var read_buf: [64 * 1024]u8 = undefined;
    var reader = Io.File.stdin().readerStreaming(io, &read_buf);
    const data = reader.interface.allocRemaining(gpa, .limited(max_file_size)) catch |err| {
        stats.incErrors();
        stderr.print("huntclaw: cannot read stdin: {t}\n", .{err}) catch {};
        return;
    };
    defer gpa.free(data);

    stats.incFilesScanned();
    if (data.len == 0) return;

    if (looksBinary(data)) {
        if (!opts.pattern_only and !opts.dry_run and !opts.stats_json) {
            stdout.writeAll(data) catch {
                stats.incErrors();
            };
        }
        return;
    }

    var matcher = search.Matcher.init(gpa, compiled) catch {
        stats.incErrors();
        return;
    };
    defer matcher.deinit();

    if (opts.pattern_only) {
        if (opts.show_lines) {
            var dummy_mutex = Io.Mutex.init;
            const n = printMatchLines("-", data, &matcher, &dummy_mutex, io, stdout, opts.quiet);
            if (n > 0) {
                stats.addMatches(n);
                stats.incFilesMatched();
            }
            return;
        }
        const n = matcher.count(data);
        if (n > 0) {
            stats.addMatches(n);
            stats.incFilesMatched();
            if (!opts.quiet) {
                stdout.print("-: {d}\n", .{n}) catch {};
            }
        }
        return;
    }

    const result = search.replaceAll(gpa, data, &matcher, replacement) catch {
        stats.incErrors();
        stderr.writeAll("huntclaw: cannot process stdin: out of memory\n") catch {};
        return;
    };
    defer result.deinit(gpa);

    if (result.matches > 0) {
        stats.addMatches(result.matches);
        stats.incFilesMatched();
    }
    if (opts.dry_run) {
        if (!opts.quiet and result.matches > 0) {
            stdout.print("-: {d} would replace\n", .{result.matches}) catch {};
        }
        return;
    }
    if (!opts.stats_json) {
        stdout.writeAll(result.output) catch {
            stats.incErrors();
        };
    }
}

fn processFile(
    gpa: std.mem.Allocator,
    io: Io,
    path: []const u8,
    compiled: *const search.Compiled,
    replacement: []const u8,
    opts: *const search.Options,
    stats: *search.Stats,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
) !void {
    var dummy_mutex = Io.Mutex.init;
    var line_buf: [4096]u8 = undefined;
    processFileBuffered(gpa, io, path, compiled, replacement, opts, stats, &line_buf, &dummy_mutex, stdout, stderr);
}

const mmap_min_size = 64 * 1024;

const Opened = struct {
    file: Io.File,
    data: []const u8,
    mapped: ?[]align(std.heap.page_size_min) u8 = null,
    owned: ?[]u8 = null,
};

fn readFileFast(gpa: std.mem.Allocator, io: Io, path: []const u8, mode: Dir.OpenFileOptions.Mode, try_map: bool) !?Opened {
    var file = Dir.cwd().openFile(io, path, .{ .allow_directory = true, .mode = mode }) catch |err| {
        if (err == error.IsDir) return null;
        return err;
    };
    errdefer file.close(io);

    const st = file.stat(io) catch return error.Unexpected;
    if (st.kind == .directory) {
        file.close(io);
        return null;
    }

    const size = st.size;
    if (size == 0) return .{ .file = file, .data = &.{} };
    if (size > max_file_size) {
        file.close(io);
        return error.FileTooLarge;
    }

    if (comptime builtin.os.tag != .windows) {
        if (try_map and size >= mmap_min_size) {
            const map_len = std.mem.alignForward(usize, size, std.heap.page_size_min);
            if (std.posix.mmap(null, map_len, .{ .READ = true }, .{ .TYPE = .PRIVATE }, file.handle, 0)) |mapped| {
                return .{ .file = file, .data = mapped[0..@intCast(size)], .mapped = mapped };
            } else |_| {}
        }
    }

    const buf = try gpa.alloc(u8, size);
    errdefer gpa.free(buf);

    const got = try file.readPositionalAll(io, buf, 0);
    if (got == buf.len) return .{ .file = file, .data = buf, .owned = buf };
    const shrunk = try gpa.realloc(buf, got);
    return .{ .file = file, .data = shrunk, .owned = shrunk };
}

fn printMatchLines(path: []const u8, data: []const u8, matcher: *search.Matcher, out_mutex: *Io.Mutex, io: Io, stdout: *Io.Writer, quiet: bool) usize {
    var count: usize = 0;
    var pos: usize = 0;
    var line_no: usize = 1;
    var line_start: usize = 0;
    var scanned_to: usize = 0;
    var last_printed_line: usize = 0;

    out_mutex.lockUncancelable(io);
    defer out_mutex.unlock(io);

    while (matcher.findSpan(data, pos)) |span| {
        count += 1;
        if (!quiet) {
            while (scanned_to < span.start) {
                if (data[scanned_to] == '\n') {
                    line_no += 1;
                    line_start = scanned_to + 1;
                }
                scanned_to += 1;
            }
            if (line_no != last_printed_line) {
                const line_end = std.mem.indexOfScalarPos(u8, data, line_start, '\n') orelse data.len;
                const line = std.mem.trimEnd(u8, data[line_start..line_end], "\r");
                stdout.print("{s}:{d}: {s}\n", .{ path, line_no, line }) catch return count;
                last_printed_line = line_no;
            }
        }
        pos = if (span.end > span.start) span.end else span.end + 1;
        if (pos > data.len) break;
    }
    return count;
}

fn processFileBuffered(
    gpa: std.mem.Allocator,
    io: Io,
    path: []const u8,
    compiled: *const search.Compiled,
    replacement: []const u8,
    opts: *const search.Options,
    stats: *search.Stats,
    line_buf: []u8,
    out_mutex: *Io.Mutex,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
) void {
    const will_write = !opts.pattern_only and !opts.dry_run;
    const mode: Dir.OpenFileOptions.Mode = if (will_write) .read_write else .read_only;

    const opened = (readFileFast(gpa, io, path, mode, !will_write) catch |err| {
        stats.incErrors();
        out_mutex.lockUncancelable(io);
        defer out_mutex.unlock(io);
        if (err == error.FileTooLarge) {
            const size = (Dir.cwd().statFile(io, path, .{}) catch null);
            if (size) |s| {
                stderr.print("huntclaw: skipping {s}: {d} bytes exceeds the {d} byte limit (huntclaw reads whole files into memory, no streaming)\n", .{ path, s.size, max_file_size }) catch {};
            } else {
                stderr.print("huntclaw: skipping {s}: file exceeds the {d} byte limit\n", .{ path, max_file_size }) catch {};
            }
        } else {
            stderr.print("huntclaw: cannot read {s}: {t}\n", .{ path, err }) catch {};
        }
        return;
    }) orelse return;
    var file = opened.file;
    const data = opened.data;
    defer file.close(io);
    defer if (comptime builtin.os.tag != .windows) {
        if (opened.mapped) |mapped| std.posix.munmap(mapped);
    };
    defer if (opened.owned) |owned| gpa.free(owned);
    if (data.len == 0) return;

    stats.incFilesScanned();
    if (looksBinary(data)) return;

    var matcher = search.Matcher.init(gpa, compiled) catch {
        stats.incErrors();
        return;
    };
    defer matcher.deinit();

    if (opts.pattern_only) {
        if (opts.show_lines) {
            const n = printMatchLines(path, data, &matcher, out_mutex, io, stdout, opts.quiet);
            if (n > 0) {
                stats.addMatches(n);
                stats.incFilesMatched();
            }
            return;
        }
        const n = matcher.count(data);
        if (n > 0) {
            stats.addMatches(n);
            stats.incFilesMatched();
            if (!opts.quiet) {
                const msg = std.fmt.bufPrint(line_buf, "{s}: {d}\n", .{ path, n }) catch return;
                out_mutex.lockUncancelable(io);
                defer out_mutex.unlock(io);
                stdout.writeAll(msg) catch {};
            }
        }
        return;
    }

    const result = search.replaceAll(gpa, data, &matcher, replacement) catch {
        stats.incErrors();
        out_mutex.lockUncancelable(io);
        defer out_mutex.unlock(io);
        stderr.print("huntclaw: cannot process {s}: out of memory\n", .{path}) catch {};
        return;
    };
    defer result.deinit(gpa);
    if (result.matches == 0) return;

    stats.addMatches(result.matches);
    stats.incFilesMatched();
    if (!opts.quiet) {
        const verb = if (opts.dry_run) "would replace" else "replaced";
        const msg = std.fmt.bufPrint(line_buf, "{s}: {d} {s}\n", .{ path, result.matches, verb }) catch null;
        out_mutex.lockUncancelable(io);
        if (msg) |m| stdout.writeAll(m) catch {};
        out_mutex.unlock(io);
    }

    if (opts.dry_run) return;

    if (opts.backup) {
        writeBackup(gpa, io, path, data) catch |err| {
            stats.incErrors();
            out_mutex.lockUncancelable(io);
            defer out_mutex.unlock(io);
            stderr.print("huntclaw: backup failed for {s}, skipping write: {t}\n", .{ path, err }) catch {};
            return;
        };
    }

    file.writePositionalAll(io, result.output, 0) catch {
        stats.incErrors();
        out_mutex.lockUncancelable(io);
        defer out_mutex.unlock(io);
        stderr.print("huntclaw: failed to write {s}\n", .{path}) catch {};
        return;
    };
    file.setLength(io, result.output.len) catch {};
}

fn writeBackup(gpa: std.mem.Allocator, io: Io, path: []const u8, data: []const u8) !void {
    const bak_path = try std.fmt.allocPrint(gpa, "{s}.bak", .{path});
    defer gpa.free(bak_path);
    try Dir.cwd().writeFile(io, .{ .sub_path = bak_path, .data = data, .flags = .{} });
}
