//! The permission policy an application declared in its startup `Config`.
//!
//! An application's reach beyond its own resources -- network origins and
//! peers, directories, executables, environment variables, the clipboard -- is
//! whatever its source declares with `Permission.*`, and nothing else. There is
//! no launch flag that widens it. The host reads the declarations once, after
//! the config callback and before `init!`, validates every one into the fixed
//! table here, and then answers each hosted effect with `admit*`.
//!
//! An admission has three answers, and they mean different things:
//!
//! - `allow`: the declared scope covers the target.
//! - `out_of_scope`: the facility is declared, but not for this target. The
//!   target -- a URL, a path, a peer, a variable name -- may be runtime data,
//!   so this is a runtime outcome the effect reports as `PermissionDenied`.
//! - `path_invalid`: the facility is declared, but the target is a path whose
//!   text no declaration can cover -- one with a `..` component, with no
//!   `files_any` declared. The effect reports it as `PathInvalid`, because the
//!   path, not the grant, is what needs fixing.
//! - `undeclared`: the source never declared the facility at all. That is
//!   fixed by the source, so it is a programmer error, and the caller fails
//!   the application with `fix` naming the declaration to add.
//!
//! The policy is written once on the frame thread before any task or worker
//! starts and is only read afterwards, so workers that check a redirect may
//! read it without synchronization.
//!
//! Nothing here touches the filesystem or the network: every check is
//! lexical, over the declared text. That is what makes the table testable in
//! isolation and safe to consult from any thread.

const std = @import("std");

/// The most declarations one application may make. Exceeding it fails
/// startup rather than dropping a declaration, because a dropped declaration
/// would turn into a crash far from its cause.
pub const capacity: usize = 64;

/// Bytes available for the text of every declaration together.
pub const text_capacity: usize = 16 * 1024;

/// The longest application identifier accepted.
pub const app_id_max_bytes: usize = 128;

/// Whether a directory declaration permits writes.
pub const Mode = enum { read_only, read_write };

/// One IPv4 (host-order word) or IPv6 (16 network-order bytes) address.
pub const TcpIp = union(enum) {
    ipv4: u32,
    ipv6: [16]u8,

    const ipv6_loopback = [16]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };

    /// Build an IPv6 address from two big-endian 64-bit halves.
    pub fn fromIpv6Halves(hi: u64, lo: u64) TcpIp {
        var bytes: [16]u8 = undefined;
        std.mem.writeInt(u64, bytes[0..8], hi, .big);
        std.mem.writeInt(u64, bytes[8..16], lo, .big);
        return .{ .ipv6 = bytes };
    }

    /// Whether this address is IPv4 loopback (`127.0.0.0/8`) or IPv6 loopback (`::1`).
    pub fn isLoopback(self: TcpIp) bool {
        return switch (self) {
            .ipv4 => |ip| (ip >> 24) == 127,
            .ipv6 => |bytes| std.mem.eql(u8, &bytes, &ipv6_loopback),
        };
    }

    /// Whether two TCP IP addresses name the same IPv4 or IPv6 endpoint.
    pub fn eql(a: TcpIp, b: TcpIp) bool {
        return switch (a) {
            .ipv4 => |av| switch (b) {
                .ipv4 => |bv| av == bv,
                .ipv6 => false,
            },
            .ipv6 => |av| switch (b) {
                .ipv4 => false,
                .ipv6 => |bv| std.mem.eql(u8, &av, &bv),
            },
        };
    }
};

/// One TCP connection target: an ASCII DNS name or a parsed IP address.
pub const TcpHost = union(enum) {
    name: []const u8,
    ip: TcpIp,
};

/// One declaration as `platform/Permission.roc` spells it, with slices
/// borrowed from the caller. `add` validates it and copies what it keeps.
pub const Declaration = union(enum) {
    /// `scheme://host[:port]`, already reduced to an origin by the platform.
    http_origin: []const u8,
    http_any,
    udp_bind: u16,
    udp_peer: struct { address: []const u8, port: u16 },
    udp_loopback,
    udp_any,
    tcp_connect: struct { host: []const u8, port: u16 },
    tcp_listen: u16,
    tcp_loopback,
    tcp_any,
    command: []const u8,
    command_any,
    env_var: []const u8,
    env_any,
    clipboard_read,
    clipboard_write,
    working_directory: Mode,
    directory: struct { path: []const u8, mode: Mode },
    files_any: Mode,
};

/// A declaration's kind, which is what the table keeps and matches on.
pub const Kind = std.meta.Tag(Declaration);

/// A facility as the gate asks about it. Several kinds serve one facility --
/// an origin and `http_any` both answer for `http` -- which is why
/// "undeclared" is a question about facilities, not kinds.
pub const Facility = enum {
    http,
    udp,
    tcp,
    command,
    env,
    clipboard_read,
    clipboard_write,
    files,
};

/// How a policy answers one effect; see the module comment.
pub const Admission = enum { allow, out_of_scope, path_invalid, undeclared };

/// Why a declaration was refused at startup; `describe` phrases each one.
pub const ValidationError = error{
    TooManyDeclarations,
    DeclarationTextTooLong,
    InvalidOrigin,
    InvalidPort,
    InvalidPeer,
    InvalidTcpHost,
    InvalidCommand,
    InvalidEnvName,
    InvalidDirectory,
    InvalidAppId,
};

/// One validated declaration. Slices point into the policy's own text buffer.
const Entry = struct {
    kind: Kind,
    mode: Mode = .read_only,
    port: u16 = 0,
    /// Origin scheme (`http` or `https`), lowercased.
    scheme: []const u8 = "",
    /// Origin host or TCP DNS name, lowercased; a command, variable name, or directory.
    text: []const u8 = "",
    /// A UDP peer's IPv4 address in host order.
    ip: u32 = 0,
    /// A TCP connect target's parsed IPv4 or IPv6 address, or null for a DNS name.
    tcp_ip: ?TcpIp = null,
};

/// The validated declarations of one application lifetime.
pub const Policy = struct {
    entries: [capacity]Entry = undefined,
    len: usize = 0,
    text: [text_capacity]u8 = undefined,
    text_len: usize = 0,
    app_id_buffer: [app_id_max_bytes]u8 = undefined,
    app_id_len: usize = 0,

    /// The declared application identifier, or null when none was declared.
    pub fn appId(self: *const Policy) ?[]const u8 {
        if (self.app_id_len == 0) return null;
        return self.app_id_buffer[0..self.app_id_len];
    }

    /// Record the application identifier. Empty means none; anything else must
    /// be a reverse-DNS style name that is safe as one path component.
    pub fn setAppId(self: *Policy, id: []const u8) ValidationError!void {
        if (id.len == 0) {
            self.app_id_len = 0;
            return;
        }
        if (!isValidAppId(id)) return error.InvalidAppId;
        @memcpy(self.app_id_buffer[0..id.len], id);
        self.app_id_len = id.len;
    }

    /// Validate one declaration and add it to the table.
    pub fn add(self: *Policy, declaration: Declaration) ValidationError!void {
        if (self.len == capacity) return error.TooManyDeclarations;
        var entry: Entry = .{ .kind = declaration };
        switch (declaration) {
            .http_any, .udp_any, .udp_loopback, .tcp_any, .tcp_loopback, .command_any, .env_any, .clipboard_read, .clipboard_write => {},
            .working_directory, .files_any => |mode| entry.mode = mode,
            .http_origin => |text| {
                const origin = parseOrigin(text) orelse return error.InvalidOrigin;
                entry.scheme = if (origin.https) "https" else "http";
                entry.port = origin.port;
                entry.text = try self.lowerCopy(origin.host);
            },
            .udp_bind => |port| {
                if (port == 0) return error.InvalidPort;
                entry.port = port;
            },
            .udp_peer => |peer| {
                if (peer.port == 0) return error.InvalidPort;
                entry.port = peer.port;
                entry.ip = parseIp4(peer.address) orelse return error.InvalidPeer;
            },
            .tcp_listen => |port| {
                if (port == 0) return error.InvalidPort;
                entry.port = port;
            },
            .tcp_connect => |target| {
                if (target.port == 0) return error.InvalidPort;
                entry.port = target.port;
                if (parseIp4(target.host)) |v4| {
                    entry.tcp_ip = .{ .ipv4 = v4 };
                } else if (parseIp6(target.host)) |v6| {
                    entry.tcp_ip = .{ .ipv6 = v6 };
                } else if (isValidDnsName(target.host)) {
                    entry.text = try self.lowerCopy(target.host);
                } else {
                    return error.InvalidTcpHost;
                }
            },
            .command => |program| {
                if (program.len == 0 or std.mem.indexOfScalar(u8, program, 0) != null) return error.InvalidCommand;
                entry.text = try self.copy(program);
            },
            .env_var => |name| {
                if (!isValidEnvName(name)) return error.InvalidEnvName;
                entry.text = try self.copy(name);
            },
            .directory => |directory| {
                if (!isSafeDeclaredDirectory(directory.path)) return error.InvalidDirectory;
                entry.mode = directory.mode;
                entry.text = try self.copy(trimTrailingSeparators(directory.path));
            },
        }
        self.entries[self.len] = entry;
        self.len += 1;
    }

    fn copy(self: *Policy, bytes: []const u8) ValidationError![]const u8 {
        if (bytes.len > text_capacity - self.text_len) return error.DeclarationTextTooLong;
        const out = self.text[self.text_len..][0..bytes.len];
        @memcpy(out, bytes);
        self.text_len += bytes.len;
        return out;
    }

    fn lowerCopy(self: *Policy, bytes: []const u8) ValidationError![]const u8 {
        const out = try self.copy(bytes);
        const writable = self.text[self.text_len - out.len .. self.text_len];
        for (writable) |*byte| byte.* = std.ascii.toLower(byte.*);
        return writable;
    }

    /// Whether the app declared the facility at all, in any scope.
    pub fn declares(self: *const Policy, facility: Facility) bool {
        for (self.entries[0..self.len]) |entry| {
            if (facilityOf(entry.kind) == facility) return true;
        }
        return false;
    }

    /// Whether any declaration of this exact kind was made.
    fn declaresKind(self: *const Policy, kind: Kind) bool {
        for (self.entries[0..self.len]) |entry| {
            if (entry.kind == kind) return true;
        }
        return false;
    }

    /// Admit an HTTP request, or a redirect hop, to `uri`.
    pub fn admitHttp(self: *const Policy, uri: std.Uri) Admission {
        if (!self.declares(.http)) return .undeclared;
        const https = std.ascii.eqlIgnoreCase(uri.scheme, "https");
        if (!https and !std.ascii.eqlIgnoreCase(uri.scheme, "http")) return .out_of_scope;
        const component = uri.host orelse return .out_of_scope;
        var host_buffer: [std.Io.net.HostName.max_len]u8 = undefined;
        const host = component.toRaw(&host_buffer) catch return .out_of_scope;
        const port = uri.port orelse @as(u16, if (https) 443 else 80);
        for (self.entries[0..self.len]) |entry| switch (entry.kind) {
            .http_any => return .allow,
            .http_origin => {
                if (!std.mem.eql(u8, entry.scheme, if (https) "https" else "http")) continue;
                if (entry.port != port) continue;
                if (std.ascii.eqlIgnoreCase(entry.text, host)) return .allow;
            },
            else => {},
        };
        return .out_of_scope;
    }

    /// Admit binding a UDP socket to a local IPv4 address and port. Port `0`
    /// asks the system for an ephemeral port, which a declared peer permits.
    pub fn admitUdpBind(self: *const Policy, ip: u32, port: u16) Admission {
        if (!self.declares(.udp)) return .undeclared;
        for (self.entries[0..self.len]) |entry| switch (entry.kind) {
            .udp_any => return .allow,
            .udp_loopback => if (isLoopback(ip)) return .allow,
            .udp_bind => if (entry.port == port) return .allow,
            .udp_peer => if (port == 0) return .allow,
            else => {},
        };
        return .out_of_scope;
    }

    /// Admit sending a datagram to an IPv4 peer.
    pub fn admitUdpPeer(self: *const Policy, ip: u32, port: u16) Admission {
        if (!self.declares(.udp)) return .undeclared;
        for (self.entries[0..self.len]) |entry| switch (entry.kind) {
            .udp_any => return .allow,
            .udp_loopback => if (isLoopback(ip)) return .allow,
            .udp_peer => if (entry.ip == ip and entry.port == port) return .allow,
            else => {},
        };
        return .out_of_scope;
    }

    /// Admit binding a TCP listener to a local IPv4 or IPv6 address and port.
    /// Port `0` requests an ephemeral port and is permitted only by `TcpLoopback`
    /// (on loopback addresses) or `TcpAny`.
    pub fn admitTcpListen(self: *const Policy, ip: TcpIp, port: u16) Admission {
        if (!self.declares(.tcp)) return .undeclared;
        for (self.entries[0..self.len]) |entry| switch (entry.kind) {
            .tcp_any => return .allow,
            .tcp_loopback => if (ip.isLoopback()) return .allow,
            .tcp_listen => if (port != 0 and entry.port == port) return .allow,
            else => {},
        };
        return .out_of_scope;
    }

    /// Admit an outbound TCP connection before any DNS lookup or socket call.
    pub fn admitTcpConnect(self: *const Policy, host: TcpHost, port: u16) Admission {
        if (!self.declares(.tcp)) return .undeclared;
        if (port == 0) return .out_of_scope;
        for (self.entries[0..self.len]) |entry| switch (entry.kind) {
            .tcp_any => return .allow,
            .tcp_loopback => switch (host) {
                .ip => |ip| if (ip.isLoopback()) return .allow,
                .name => |name| if (std.ascii.eqlIgnoreCase(name, "localhost")) return .allow,
            },
            .tcp_connect => if (entry.port == port and tcpHostMatchesEntry(entry, host)) return .allow,
            else => {},
        };
        return .out_of_scope;
    }

    /// Whether an admitted TCP connect target relies solely on `TcpLoopback`,
    /// meaning every resolved address must also be loopback before connecting.
    pub fn tcpConnectLoopbackOnly(self: *const Policy, host: TcpHost, port: u16) bool {
        if (port == 0) return false;
        var loopback_match = false;
        for (self.entries[0..self.len]) |entry| switch (entry.kind) {
            .tcp_any => return false,
            .tcp_connect => if (entry.port == port and tcpHostMatchesEntry(entry, host)) return false,
            .tcp_loopback => switch (host) {
                .ip => |ip| if (ip.isLoopback()) {
                    loopback_match = true;
                },
                .name => |name| if (std.ascii.eqlIgnoreCase(name, "localhost")) {
                    loopback_match = true;
                },
            },
            else => {},
        };
        return loopback_match;
    }

    /// Admit running `program` exactly as the application named it. The check
    /// precedes any `PATH` lookup, so declaring `git` permits `git` and not
    /// `/tmp/git`.
    pub fn admitCommand(self: *const Policy, program: []const u8) Admission {
        if (!self.declares(.command)) return .undeclared;
        for (self.entries[0..self.len]) |entry| switch (entry.kind) {
            .command_any => return .allow,
            .command => if (std.mem.eql(u8, entry.text, program)) return .allow,
            else => {},
        };
        return .out_of_scope;
    }

    /// Admit reading one environment variable.
    pub fn admitEnv(self: *const Policy, name: []const u8) Admission {
        if (!self.declares(.env)) return .undeclared;
        for (self.entries[0..self.len]) |entry| switch (entry.kind) {
            .env_any => return .allow,
            .env_var => if (std.mem.eql(u8, entry.text, name)) return .allow,
            else => {},
        };
        return .out_of_scope;
    }

    /// Admit a clipboard read or write.
    pub fn admitClipboard(self: *const Policy, write: bool) Admission {
        return if (self.declares(if (write) .clipboard_write else .clipboard_read)) .allow else .undeclared;
    }

    /// Admit a filesystem path as the application wrote it, for reading or
    /// writing.
    ///
    /// The check is lexical. A relative path is covered by
    /// `working_directory` or by a relative `directory` it lies beneath; an
    /// absolute path by an absolute `directory` it lies beneath. A path with a
    /// `..` component is covered only by `files_any`, because lexically
    /// it can name anything; without one declared it is `path_invalid`.
    pub fn admitPath(self: *const Policy, path: []const u8, write: bool) Admission {
        if (!self.declares(.files)) return .undeclared;
        const absolute = isAbsolute(path);
        const has_parent = hasParentComponent(path);
        if (has_parent and !self.declaresKind(.files_any)) return .path_invalid;
        for (self.entries[0..self.len]) |entry| {
            if (write and entry.mode != .read_write) continue;
            switch (entry.kind) {
                .files_any => return .allow,
                .working_directory => if (!absolute and !has_parent) return .allow,
                .directory => {
                    if (has_parent) continue;
                    if (isAbsolute(entry.text) != absolute) continue;
                    if (isBeneath(entry.text, path)) return .allow;
                },
                else => {},
            }
        }
        return .out_of_scope;
    }

    /// The directories whose declarations admit `path`, so the host can open
    /// the path beneath one of them without following a link out of it.
    /// Coverage is decided from the text, and a link inside a declared
    /// directory could otherwise lead anywhere. Null when `FilesAny` admits
    /// the path, which grants every destination. An empty root stands for the
    /// working directory.
    pub fn coveringRoots(self: *const Policy, path: []const u8, write: bool, out: *[capacity][]const u8) ?[]const []const u8 {
        const absolute = isAbsolute(path);
        var count: usize = 0;
        for (self.entries[0..self.len]) |entry| {
            if (write and entry.mode != .read_write) continue;
            switch (entry.kind) {
                .files_any => return null,
                .working_directory => if (!absolute) {
                    out[count] = "";
                    count += 1;
                },
                .directory => if (isAbsolute(entry.text) == absolute and isBeneath(entry.text, path)) {
                    out[count] = entry.text;
                    count += 1;
                },
                else => {},
            }
        }
        return out[0..count];
    }

    /// Whether the working directory is declared readable (in any mode).
    pub fn admitWorkingDirectory(self: *const Policy, write: bool) Admission {
        if (!self.declares(.files)) return .undeclared;
        for (self.entries[0..self.len]) |entry| {
            if (write and entry.mode != .read_write) continue;
            switch (entry.kind) {
                .files_any, .working_directory => return .allow,
                else => {},
            }
        }
        return .out_of_scope;
    }
};

fn facilityOf(kind: Kind) Facility {
    return switch (kind) {
        .http_origin, .http_any => .http,
        .udp_bind, .udp_peer, .udp_any, .udp_loopback => .udp,
        .tcp_connect, .tcp_listen, .tcp_any, .tcp_loopback => .tcp,
        .command, .command_any => .command,
        .env_var, .env_any => .env,
        .clipboard_read => .clipboard_read,
        .clipboard_write => .clipboard_write,
        .working_directory, .directory, .files_any => .files,
    };
}

/// The declaration that would permit a facility, phrased for the message an
/// undeclared use fails with.
pub fn fix(facility: Facility) []const u8 {
    return switch (facility) {
        .http => "Declare the origin it talks to: permissions: [HttpOrigin(\"https://example.com\")].",
        .udp => "Declare the port it binds and the peers it sends to: permissions: [UdpBind(port), UdpPeer({ address: \"192.168.1.20\", port })], or UdpLoopback for this machine only.",
        .tcp => "Declare the ports it listens on and the hosts it connects to: permissions: [TcpListen(port), TcpConnect({ host: \"example.com\", port })], or TcpLoopback for this machine only.",
        .command => "Declare the executable it runs: permissions: [Command(\"name\")].",
        .env => "Declare the variable it reads: permissions: [EnvVar(\"NAME\")].",
        .clipboard_read => "Declare clipboard reads: permissions: [ClipboardRead].",
        .clipboard_write => "Declare clipboard writes: permissions: [ClipboardWrite].",
        .files => "Declare the directory it uses: permissions: [WorkingDirectory(ReadOnly)] or use a Directory(\"path\", ReadWrite) declaration.",
    };
}

/// Describe a validation failure for the startup message that names it.
pub fn describe(err: ValidationError) []const u8 {
    return switch (err) {
        error.TooManyDeclarations => "more permission declarations than the host holds",
        error.DeclarationTextTooLong => "permission declarations are longer in total than the host holds",
        error.InvalidOrigin => "an HTTP origin must be scheme://host[:port] with an http or https scheme and no path, query, or credentials",
        error.InvalidPort => "a network port must be between 1 and 65535",
        error.InvalidPeer => "a UDP peer must be a dotted-quad IPv4 address",
        error.InvalidTcpHost => "a TCP host must be an ASCII DNS name, dotted-quad IPv4 address, or IPv6 address",
        error.InvalidCommand => "a command must be a non-empty executable name",
        error.InvalidEnvName => "an environment variable name must be non-empty and contain no '=' or NUL",
        error.InvalidDirectory => "a directory must be non-empty, contain no '..' component or NUL, and not be the filesystem root",
        error.InvalidAppId => "an app id must be 1-128 ASCII letters, digits, '.', '-', or '_', not starting with '.' or '-', and not containing '..'",
    };
}

fn tcpHostMatchesEntry(entry: Entry, host: TcpHost) bool {
    return switch (host) {
        .ip => |host_ip| if (entry.tcp_ip) |entry_ip| entry_ip.eql(host_ip) else false,
        .name => |host_name| entry.tcp_ip == null and std.ascii.eqlIgnoreCase(entry.text, host_name),
    };
}

const Origin = struct { https: bool, host: []const u8, port: u16 };

fn parseOrigin(text: []const u8) ?Origin {
    const uri = std.Uri.parse(text) catch return null;
    const https = std.ascii.eqlIgnoreCase(uri.scheme, "https");
    if (!https and !std.ascii.eqlIgnoreCase(uri.scheme, "http")) return null;
    if (uri.user != null or uri.password != null or uri.query != null or uri.fragment != null) return null;
    const path = switch (uri.path) {
        .raw, .percent_encoded => |p| p,
    };
    if (path.len != 0 and !std.mem.eql(u8, path, "/")) return null;
    const host = switch (uri.host orelse return null) {
        .raw, .percent_encoded => |h| h,
    };
    if (host.len == 0 or host.len > std.Io.net.HostName.max_len) return null;
    if (std.mem.indexOfScalar(u8, host, '%') != null) return null;
    return .{ .https = https, .host = host, .port = uri.port orelse @as(u16, if (https) 443 else 80) };
}

/// Parse a dotted-quad IPv4 literal into host order, refusing leading zeros.
pub fn parseIp4(text: []const u8) ?u32 {
    var octets: [4]u8 = undefined;
    var count: usize = 0;
    var parts = std.mem.splitScalar(u8, text, '.');
    while (parts.next()) |part| {
        if (count == 4) return null;
        if (part.len == 0 or part.len > 3) return null;
        if (part.len > 1 and part[0] == '0') return null;
        var value: u16 = 0;
        for (part) |byte| {
            if (byte < '0' or byte > '9') return null;
            value = value * 10 + (byte - '0');
        }
        if (value > 255) return null;
        octets[count] = @intCast(value);
        count += 1;
    }
    if (count != 4) return null;
    return (@as(u32, octets[0]) << 24) | (@as(u32, octets[1]) << 16) | (@as(u32, octets[2]) << 8) | octets[3];
}

/// Whether an IPv4 address, in host order, is in `127.0.0.0/8`.
fn isLoopback(ip: u32) bool {
    return (ip >> 24) == 127;
}

/// Parse an unbracketed IPv6 literal (eight 1-to-4-digit hex groups with at
/// most one `::` elision) into 16 network-order bytes.
pub fn parseIp6(text: []const u8) ?[16]u8 {
    if (text.len == 0) return null;
    if (std.mem.indexOfAny(u8, text, "[]%") != null) return null;
    var groups: [8]u16 = @splat(0);
    var count: usize = 0;
    var gap: ?usize = null;
    var rest = text;
    if (std.mem.startsWith(u8, rest, "::")) {
        gap = 0;
        rest = rest[2..];
        if (rest.len > 0 and rest[0] == ':') return null;
    } else if (rest[0] == ':') {
        return null;
    }
    while (rest.len > 0) {
        const end = std.mem.indexOfScalar(u8, rest, ':') orelse rest.len;
        const part = rest[0..end];
        if (part.len == 0 or part.len > 4 or count == 8) return null;
        var value: u16 = 0;
        for (part) |byte| {
            const digit = std.fmt.charToDigit(byte, 16) catch return null;
            value = (value << 4) | @as(u16, digit);
        }
        groups[count] = value;
        count += 1;
        rest = rest[end..];
        if (rest.len == 0) break;
        rest = rest[1..];
        if (rest.len == 0) return null;
        if (rest[0] == ':') {
            if (gap != null) return null;
            gap = count;
            rest = rest[1..];
            if (rest.len > 0 and rest[0] == ':') return null;
        }
    }
    if (gap) |g| {
        if (count >= 8) return null;
        const tail = count - g;
        @memmove(groups[8 - tail ..], groups[g..count]);
        @memset(groups[g .. 8 - tail], 0);
    } else if (count != 8) {
        return null;
    }
    var bytes: [16]u8 = undefined;
    for (groups, 0..) |group, i| {
        std.mem.writeInt(u16, bytes[i * 2 ..][0..2], group, .big);
    }
    return bytes;
}

/// Validate a strict ASCII RFC 1123 DNS hostname matching `platform/Tcp.roc`.
pub fn isValidDnsName(text: []const u8) bool {
    if (text.len == 0 or text.len > 253) return false;
    var all_digits_or_dot = true;
    for (text) |byte| {
        if (byte > 0x7F) return false;
        if (!(std.ascii.isDigit(byte) or byte == '.')) all_digits_or_dot = false;
    }
    if (all_digits_or_dot) return false;
    var labels = std.mem.splitScalar(u8, text, '.');
    while (labels.next()) |label| {
        if (label.len == 0 or label.len > 63) return false;
        if (!std.ascii.isAlphanumeric(label[0]) or !std.ascii.isAlphanumeric(label[label.len - 1])) return false;
        for (label) |byte| {
            if (!(std.ascii.isAlphanumeric(byte) or byte == '-')) return false;
        }
    }
    return true;
}

fn isValidEnvName(name: []const u8) bool {
    if (name.len == 0) return false;
    return std.mem.indexOfAny(u8, name, "=\x00") == null;
}

fn isValidAppId(id: []const u8) bool {
    if (id.len == 0 or id.len > app_id_max_bytes) return false;
    if (id[0] == '.' or id[0] == '-') return false;
    if (std.mem.indexOf(u8, id, "..") != null) return false;
    for (id) |byte| {
        if (std.ascii.isAlphanumeric(byte)) continue;
        if (byte == '.' or byte == '-' or byte == '_') continue;
        return false;
    }
    return true;
}

fn isSeparator(byte: u8) bool {
    return byte == '/' or byte == '\\';
}

fn isAbsolute(path: []const u8) bool {
    if (path.len == 0) return false;
    if (isSeparator(path[0])) return true;
    // A Windows drive path, `C:\...` or `C:/...`.
    return path.len >= 3 and std.ascii.isAlphabetic(path[0]) and path[1] == ':' and isSeparator(path[2]);
}

fn hasParentComponent(path: []const u8) bool {
    var parts = std.mem.tokenizeAny(u8, path, "/\\");
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return true;
    }
    return false;
}

fn trimTrailingSeparators(path: []const u8) []const u8 {
    var end = path.len;
    while (end > 1 and isSeparator(path[end - 1])) end -= 1;
    return path[0..end];
}

fn isSafeDeclaredDirectory(path: []const u8) bool {
    if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null) return false;
    if (hasParentComponent(path)) return false;
    // The filesystem root is `files_any`, which says so.
    var parts = std.mem.tokenizeAny(u8, path, "/\\");
    const first = parts.next() orelse return false;
    if (isAbsolute(path) and first.len == 2 and first[1] == ':' and parts.peek() == null) return false;
    return true;
}

/// Whether `path` names `root` or something beneath it, comparing components
/// so `/data` does not cover `/database`. `.` components are ignored.
fn isBeneath(root: []const u8, path: []const u8) bool {
    var root_parts = std.mem.tokenizeAny(u8, root, "/\\");
    var path_parts = std.mem.tokenizeAny(u8, path, "/\\");
    while (nextComponent(&root_parts)) |root_part| {
        const path_part = nextComponent(&path_parts) orelse return false;
        if (!std.mem.eql(u8, root_part, path_part)) return false;
    }
    return true;
}

/// The components of `path` past those of `root`, joined with `/`, for a path
/// `isBeneath` already admitted: the part to walk beneath the opened root.
/// Empty when the path names the root itself. The caller frees it.
pub fn remainderBeneath(allocator: std.mem.Allocator, root: []const u8, path: []const u8) ![]u8 {
    var root_parts = std.mem.tokenizeAny(u8, root, "/\\");
    var path_parts = std.mem.tokenizeAny(u8, path, "/\\");
    while (nextComponent(&root_parts)) |_| _ = nextComponent(&path_parts);
    var rest: std.ArrayList(u8) = .empty;
    errdefer rest.deinit(allocator);
    while (nextComponent(&path_parts)) |part| {
        if (rest.items.len != 0) try rest.append(allocator, '/');
        try rest.appendSlice(allocator, part);
    }
    return rest.toOwnedSlice(allocator);
}

test "a path's remainder beneath the directory that covers it" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { root: []const u8, path: []const u8, rest: []const u8 }{
        .{ .root = "/srv/data", .path = "/srv/data/levels/one", .rest = "levels/one" },
        .{ .root = "/srv/data/", .path = "/srv/./data//levels", .rest = "levels" },
        .{ .root = "/srv/data", .path = "/srv/data", .rest = "" },
        .{ .root = "", .path = "assets/sprites", .rest = "assets/sprites" },
        .{ .root = "assets", .path = "assets\\sprites", .rest = "sprites" },
    };
    for (cases) |case| {
        const rest = try remainderBeneath(allocator, case.root, case.path);
        defer allocator.free(rest);
        try std.testing.expectEqualStrings(case.rest, rest);
    }
}

test "the roots covering a path, and FilesAny covering everything" {
    var policy: Policy = .{};
    try policy.add(.{ .directory = .{ .path = "/srv/data", .mode = .read_only } });
    try policy.add(.{ .directory = .{ .path = "/srv/data/levels", .mode = .read_write } });
    try policy.add(.{ .working_directory = .read_only });
    var out: [capacity][]const u8 = undefined;
    const read = policy.coveringRoots("/srv/data/levels/one", false, &out).?;
    try std.testing.expectEqual(@as(usize, 2), read.len);
    const write = policy.coveringRoots("/srv/data/levels/one", true, &out).?;
    try std.testing.expectEqual(@as(usize, 1), write.len);
    try std.testing.expectEqualStrings("/srv/data/levels", write[0]);
    const relative = policy.coveringRoots("assets", false, &out).?;
    try std.testing.expectEqualStrings("", relative[0]);
    try policy.add(.{ .files_any = .read_only });
    try std.testing.expectEqual(@as(?[]const []const u8, null), policy.coveringRoots("/anywhere", false, &out));
}

fn nextComponent(parts: *std.mem.TokenIterator(u8, .any)) ?[]const u8 {
    while (parts.next()) |part| {
        if (!std.mem.eql(u8, part, ".")) return part;
    }
    return null;
}

fn testPolicy(declarations: []const Declaration) !Policy {
    var policy: Policy = .{};
    for (declarations) |declaration| try policy.add(declaration);
    return policy;
}

test "an empty policy reports every facility undeclared" {
    const policy: Policy = .{};
    try std.testing.expectEqual(Admission.undeclared, policy.admitHttp(try std.Uri.parse("https://example.com/")));
    try std.testing.expectEqual(Admission.undeclared, policy.admitUdpBind(0x7f000001, 4000));
    try std.testing.expectEqual(Admission.undeclared, policy.admitUdpPeer(0x7f000001, 4000));
    try std.testing.expectEqual(Admission.undeclared, policy.admitTcpListen(.{ .ipv4 = 0x7f000001 }, 7000));
    try std.testing.expectEqual(Admission.undeclared, policy.admitTcpConnect(.{ .name = "localhost" }, 7000));
    try std.testing.expectEqual(Admission.undeclared, policy.admitCommand("git"));
    try std.testing.expectEqual(Admission.undeclared, policy.admitEnv("HOME"));
    try std.testing.expectEqual(Admission.undeclared, policy.admitClipboard(false));
    try std.testing.expectEqual(Admission.undeclared, policy.admitClipboard(true));
    try std.testing.expectEqual(Admission.undeclared, policy.admitPath("save.json", false));
    try std.testing.expectEqual(Admission.undeclared, policy.admitWorkingDirectory(false));
}

test "http origins match scheme, host, and port exactly" {
    const policy = try testPolicy(&.{.{ .http_origin = "https://API.Example.com" }});
    try std.testing.expectEqual(Admission.allow, policy.admitHttp(try std.Uri.parse("https://api.example.com/v1?q=1")));
    try std.testing.expectEqual(Admission.allow, policy.admitHttp(try std.Uri.parse("https://api.example.com:443/")));
    try std.testing.expectEqual(Admission.out_of_scope, policy.admitHttp(try std.Uri.parse("http://api.example.com/")));
    try std.testing.expectEqual(Admission.out_of_scope, policy.admitHttp(try std.Uri.parse("https://api.example.com:8443/")));
    try std.testing.expectEqual(Admission.out_of_scope, policy.admitHttp(try std.Uri.parse("https://evil.example.com/")));
    try std.testing.expectEqual(Admission.out_of_scope, policy.admitHttp(try std.Uri.parse("https://api.example.com.evil.net/")));
    try std.testing.expectEqual(Admission.out_of_scope, policy.admitHttp(try std.Uri.parse("ftp://api.example.com/")));
}

test "http_any admits any http or https target and nothing else" {
    const policy = try testPolicy(&.{.http_any});
    try std.testing.expectEqual(Admission.allow, policy.admitHttp(try std.Uri.parse("http://127.0.0.1:8080/x")));
    try std.testing.expectEqual(Admission.out_of_scope, policy.admitHttp(try std.Uri.parse("file:///etc/passwd")));
}

test "origins with a path, query, or credentials are refused at startup" {
    var policy: Policy = .{};
    const bad = [_][]const u8{ "https://example.com/api", "https://u:p@example.com", "https://example.com?x", "example.com", "ftp://example.com", "https://" };
    for (bad) |origin| {
        try std.testing.expectError(error.InvalidOrigin, policy.add(.{ .http_origin = origin }));
    }
    try policy.add(.{ .http_origin = "http://localhost:8080/" });
    try std.testing.expectEqual(Admission.allow, policy.admitHttp(try std.Uri.parse("http://localhost:8080/path")));
}

test "udp binds and peers are scoped separately" {
    const policy = try testPolicy(&.{
        .{ .udp_bind = 40000 },
        .{ .udp_peer = .{ .address = "127.0.0.1", .port = 40001 } },
    });
    try std.testing.expectEqual(Admission.allow, policy.admitUdpBind(0, 40000));
    try std.testing.expectEqual(Admission.allow, policy.admitUdpBind(0x7f000001, 0));
    try std.testing.expectEqual(Admission.out_of_scope, policy.admitUdpBind(0x7f000001, 40002));
    try std.testing.expectEqual(Admission.allow, policy.admitUdpPeer(0x7f000001, 40001));
    try std.testing.expectEqual(Admission.out_of_scope, policy.admitUdpPeer(0x7f000001, 40000));
    try std.testing.expectEqual(Admission.out_of_scope, policy.admitUdpPeer(0x0a000001, 40001));
}

test "an ephemeral bind needs a peer or udp_any, not just any udp declaration" {
    const binds_only = try testPolicy(&.{.{ .udp_bind = 40000 }});
    try std.testing.expectEqual(Admission.out_of_scope, binds_only.admitUdpBind(0x7f000001, 0));
    const any = try testPolicy(&.{.udp_any});
    try std.testing.expectEqual(Admission.allow, any.admitUdpBind(0, 0));
    try std.testing.expectEqual(Admission.allow, any.admitUdpPeer(0x08080808, 53));
}

test "loopback covers every port on 127.0.0.0/8 and nothing beyond it" {
    const policy = try testPolicy(&.{.udp_loopback});
    try std.testing.expectEqual(Admission.allow, policy.admitUdpBind(0x7f000001, 0));
    try std.testing.expectEqual(Admission.allow, policy.admitUdpBind(0x7f000001, 7001));
    try std.testing.expectEqual(Admission.allow, policy.admitUdpPeer(0x7f000002, 9));
    try std.testing.expectEqual(Admission.out_of_scope, policy.admitUdpBind(0, 7001));
    try std.testing.expectEqual(Admission.out_of_scope, policy.admitUdpPeer(0xc0a80101, 7001));
}

test "udp declarations are validated" {
    var policy: Policy = .{};
    try std.testing.expectError(error.InvalidPort, policy.add(.{ .udp_bind = 0 }));
    try std.testing.expectError(error.InvalidPeer, policy.add(.{ .udp_peer = .{ .address = "localhost", .port = 9 } }));
    try std.testing.expectError(error.InvalidPeer, policy.add(.{ .udp_peer = .{ .address = "010.0.0.1", .port = 9 } }));
}

test "tcp connect and listen declarations are scoped separately and normalize IPv6 and DNS" {
    const policy = try testPolicy(&.{
        .{ .tcp_listen = 7000 },
        .{ .tcp_connect = .{ .host = "Lobby.Example.COM", .port = 7001 } },
        .{ .tcp_connect = .{ .host = "192.168.1.20", .port = 7002 } },
        .{ .tcp_connect = .{ .host = "0:0:0:0:0:0:0:1", .port = 7003 } },
    });
    const v4_loopback: TcpIp = .{ .ipv4 = 0x7f000001 };
    const v6_loopback: TcpIp = TcpIp.fromIpv6Halves(0, 1);

    try std.testing.expectEqual(Admission.allow, policy.admitTcpListen(.{ .ipv4 = 0 }, 7000));
    try std.testing.expectEqual(Admission.out_of_scope, policy.admitTcpListen(v4_loopback, 0));
    try std.testing.expectEqual(Admission.out_of_scope, policy.admitTcpListen(v4_loopback, 7001));

    try std.testing.expectEqual(Admission.allow, policy.admitTcpConnect(.{ .name = "lobby.example.com" }, 7001));
    try std.testing.expectEqual(Admission.out_of_scope, policy.admitTcpConnect(.{ .name = "lobby.example.com" }, 7002));
    try std.testing.expectEqual(Admission.out_of_scope, policy.admitTcpConnect(.{ .name = "other.example.com" }, 7001));
    try std.testing.expectEqual(Admission.allow, policy.admitTcpConnect(.{ .ip = .{ .ipv4 = 0xc0a80114 } }, 7002));
    try std.testing.expectEqual(Admission.allow, policy.admitTcpConnect(.{ .ip = v6_loopback }, 7003));
    try std.testing.expectEqual(Admission.out_of_scope, policy.admitTcpConnect(.{ .ip = v4_loopback }, 7003));
    try std.testing.expect(!policy.tcpConnectLoopbackOnly(.{ .ip = v6_loopback }, 7003));
}

test "tcp loopback covers IPv4 loopback, IPv6 loopback, and localhost only" {
    const policy = try testPolicy(&.{.tcp_loopback});
    const v4_loopback: TcpIp = .{ .ipv4 = 0x7f000001 };
    const v4_lan: TcpIp = .{ .ipv4 = 0xc0a80101 };
    const v6_loopback: TcpIp = TcpIp.fromIpv6Halves(0, 1);
    const v6_other: TcpIp = TcpIp.fromIpv6Halves(0x20010db800000000, 1);

    try std.testing.expectEqual(Admission.allow, policy.admitTcpListen(v4_loopback, 0));
    try std.testing.expectEqual(Admission.allow, policy.admitTcpListen(v6_loopback, 7000));
    try std.testing.expectEqual(Admission.out_of_scope, policy.admitTcpListen(.{ .ipv4 = 0 }, 7000));
    try std.testing.expectEqual(Admission.out_of_scope, policy.admitTcpListen(v6_other, 7000));

    try std.testing.expectEqual(Admission.allow, policy.admitTcpConnect(.{ .ip = v4_loopback }, 7000));
    try std.testing.expectEqual(Admission.allow, policy.admitTcpConnect(.{ .ip = v6_loopback }, 7000));
    try std.testing.expectEqual(Admission.allow, policy.admitTcpConnect(.{ .name = "LOCALHOST" }, 7000));
    try std.testing.expect(policy.tcpConnectLoopbackOnly(.{ .name = "localhost" }, 7000));
    try std.testing.expectEqual(Admission.out_of_scope, policy.admitTcpConnect(.{ .ip = v4_lan }, 7000));
    try std.testing.expectEqual(Admission.out_of_scope, policy.admitTcpConnect(.{ .name = "example.com" }, 7000));
    try std.testing.expectEqual(Admission.out_of_scope, policy.admitTcpConnect(.{ .ip = v4_loopback }, 0));

    const any = try testPolicy(&.{.tcp_any});
    try std.testing.expectEqual(Admission.allow, any.admitTcpListen(.{ .ipv4 = 0 }, 0));
    try std.testing.expectEqual(Admission.allow, any.admitTcpConnect(.{ .name = "example.com" }, 443));
    try std.testing.expect(!any.tcpConnectLoopbackOnly(.{ .name = "localhost" }, 7000));
}

test "tcp declarations are validated at startup" {
    var policy: Policy = .{};
    try std.testing.expectError(error.InvalidPort, policy.add(.{ .tcp_listen = 0 }));
    try std.testing.expectError(error.InvalidPort, policy.add(.{ .tcp_connect = .{ .host = "127.0.0.1", .port = 0 } }));
    for ([_][]const u8{ "", "[::1]", "256.0.0.1", "010.0.0.1", "127.0.0", "bad host", "-bad.example", "a..b", ":::1", "fe80::1%eth0" }) |bad| {
        try std.testing.expectError(error.InvalidTcpHost, policy.add(.{ .tcp_connect = .{ .host = bad, .port = 7000 } }));
    }
}

test "commands and environment variables match exactly" {
    const policy = try testPolicy(&.{
        .{ .command = "git" },
        .{ .env_var = "GITHUB_TOKEN" },
    });
    try std.testing.expectEqual(Admission.allow, policy.admitCommand("git"));
    try std.testing.expectEqual(Admission.out_of_scope, policy.admitCommand("/tmp/git"));
    try std.testing.expectEqual(Admission.out_of_scope, policy.admitCommand("sh"));
    try std.testing.expectEqual(Admission.allow, policy.admitEnv("GITHUB_TOKEN"));
    try std.testing.expectEqual(Admission.out_of_scope, policy.admitEnv("HOME"));
    try std.testing.expectEqual(Admission.out_of_scope, policy.admitEnv("github_token"));
}

test "clipboard reads and writes are declared independently" {
    const read_only = try testPolicy(&.{.clipboard_read});
    try std.testing.expectEqual(Admission.allow, read_only.admitClipboard(false));
    try std.testing.expectEqual(Admission.undeclared, read_only.admitClipboard(true));
}

test "the working directory covers relative paths without parent components" {
    const policy = try testPolicy(&.{.{ .working_directory = .read_only }});
    try std.testing.expectEqual(Admission.allow, policy.admitPath("assets/logo.png", false));
    try std.testing.expectEqual(Admission.allow, policy.admitWorkingDirectory(false));
    try std.testing.expectEqual(Admission.out_of_scope, policy.admitPath("assets/logo.png", true));
    try std.testing.expectEqual(Admission.out_of_scope, policy.admitWorkingDirectory(true));
    try std.testing.expectEqual(Admission.path_invalid, policy.admitPath("../secret", false));
    try std.testing.expectEqual(Admission.path_invalid, policy.admitPath("assets/../../secret", false));
    try std.testing.expectEqual(Admission.out_of_scope, policy.admitPath("/etc/passwd", false));
}

test "directories cover what lies beneath them by component" {
    const policy = try testPolicy(&.{
        .{ .directory = .{ .path = "/srv/data/", .mode = .read_write } },
        .{ .directory = .{ .path = "saves", .mode = .read_only } },
    });
    try std.testing.expectEqual(Admission.allow, policy.admitPath("/srv/data/a.txt", true));
    try std.testing.expectEqual(Admission.allow, policy.admitPath("/srv/data", false));
    try std.testing.expectEqual(Admission.out_of_scope, policy.admitPath("/srv/database/a.txt", false));
    try std.testing.expectEqual(Admission.path_invalid, policy.admitPath("/srv/data/../etc", false));
    try std.testing.expectEqual(Admission.allow, policy.admitPath("./saves/slot1.json", false));
    try std.testing.expectEqual(Admission.out_of_scope, policy.admitPath("saves/slot1.json", true));
    try std.testing.expectEqual(Admission.out_of_scope, policy.admitPath("other/slot1.json", false));
    try std.testing.expectEqual(Admission.out_of_scope, policy.admitWorkingDirectory(false));
}

test "files_any covers every path in its mode" {
    const policy = try testPolicy(&.{.{ .files_any = .read_only }});
    try std.testing.expectEqual(Admission.allow, policy.admitPath("../x", false));
    try std.testing.expectEqual(Admission.allow, policy.admitPath("/etc/hosts", false));
    try std.testing.expectEqual(Admission.out_of_scope, policy.admitPath("/tmp/x", true));
    // A `..` path under a read-only `files_any` is refused for its mode, not
    // its shape: the declaration could cover it, but not for writing.
    try std.testing.expectEqual(Admission.out_of_scope, policy.admitPath("../x", true));
}

test "directory declarations are validated" {
    var policy: Policy = .{};
    for ([_][]const u8{ "", "../up", "a/../b", "/", "C:\\" }) |dir| {
        try std.testing.expectError(error.InvalidDirectory, policy.add(.{ .directory = .{ .path = dir, .mode = .read_only } }));
    }
}

test "the table is bounded" {
    var policy: Policy = .{};
    for (0..capacity) |_| try policy.add(.clipboard_read);
    try std.testing.expectError(error.TooManyDeclarations, policy.add(.clipboard_read));
    var long: Policy = .{};
    const big = @as([4096]u8, @splat('a'));
    for (0..4) |_| try long.add(.{ .command = &big });
    try std.testing.expectError(error.DeclarationTextTooLong, long.add(.{ .command = "x" }));
}

test "app ids are one safe path component" {
    var policy: Policy = .{};
    try policy.setAppId("dev.roc-ray.sqlite_scores");
    try std.testing.expectEqualStrings("dev.roc-ray.sqlite_scores", policy.appId().?);
    for ([_][]const u8{ ".hidden", "-x", "a/b", "a..b", "a b", "a\\b" }) |id| {
        try std.testing.expectError(error.InvalidAppId, policy.setAppId(id));
    }
    try policy.setAppId("");
    try std.testing.expect(policy.appId() == null);
}

test "fuzz parser input: permission scope remains tied to declared names and mode" {
    for ([_][]const u8{
        "",
        "assets",
        "assets/leaf",
        "assets-other/leaf",
        "demo-tool",
        "ROCRAY_TEST",
        "192.0.2.1",
        "https://example.test:8443",
    }) |input| {
        try expectPermissionFuzzProperties(input);
    }
    try std.testing.fuzz({}, fuzzPermissionInput, .{});
}

fn fuzzPermissionInput(_: void, smith: *std.testing.Smith) !void {
    var bytes: [192]u8 = undefined;
    const len = smith.slice(&bytes);
    try expectPermissionFuzzProperties(bytes[0..len]);
}

fn expectPermissionFuzzProperties(input: []const u8) !void {
    var policy: Policy = .{};
    try policy.add(.{ .directory = .{ .path = "assets", .mode = .read_only } });
    try policy.add(.{ .command = "demo-tool" });
    try policy.add(.{ .env_var = "ROCRAY_TEST" });
    try policy.setAppId("example.app");

    if (policy.setAppId(input)) |_| {
        if (input.len == 0) {
            try std.testing.expectEqual(null, policy.appId());
        } else {
            try std.testing.expectEqualSlices(u8, input, policy.appId().?);
        }
    } else |err| {
        try std.testing.expectEqual(error.InvalidAppId, err);
        try std.testing.expectEqualStrings("example.app", policy.appId().?);
    }

    try std.testing.expectEqual(std.mem.eql(u8, input, "demo-tool"), policy.admitCommand(input) == .allow);
    try std.testing.expectEqual(std.mem.eql(u8, input, "ROCRAY_TEST"), policy.admitEnv(input) == .allow);
    try std.testing.expect(policy.admitPath(input, true) != .allow);
    if (policy.admitPath(input, false) == .allow) {
        var roots: [capacity][]const u8 = undefined;
        const covering = policy.coveringRoots(input, false, &roots).?;
        try std.testing.expectEqual(@as(usize, 1), covering.len);
        try std.testing.expectEqualStrings("assets", covering[0]);
        // Confirm a component grant can only cover a path whose first
        // significant component is that grant.
        var components = std.mem.tokenizeAny(u8, input, "/\\");
        const first = while (components.next()) |part| {
            if (!std.mem.eql(u8, part, ".")) break part;
        } else "";
        try std.testing.expectEqualStrings("assets", first);
    }

    var origins: Policy = .{};
    if (origins.add(.{ .http_origin = input })) |_| {
        try std.testing.expectEqual(Admission.allow, origins.admitHttp(try std.Uri.parse(input)));
    } else |err| {
        try std.testing.expectEqual(error.InvalidOrigin, err);
        try std.testing.expect(!origins.declares(.http));
    }

    if (parseIp4(input)) |ip| {
        var canonical: [15]u8 = undefined;
        const text = try std.fmt.bufPrint(&canonical, "{d}.{d}.{d}.{d}", .{
            ip >> 24, (ip >> 16) & 255, (ip >> 8) & 255, ip & 255,
        });
        try std.testing.expectEqualStrings(text, input);
    }
}
