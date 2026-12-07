//! `nullclaw config reseal`: load the config (decrypting every secret) and
//! save it back, so every secret field becomes `enc2:` ciphertext and
//! `gateway.paired_tokens` become hashes.
//!
//! The report carries only dotted field paths and counters — never values.
const std = @import("std");
const std_compat = @import("compat");
const config_mod = @import("config.zig");
const secrets = @import("security/secrets.zig");
const pairing = @import("security/pairing.zig");

const Config = config_mod.Config;

const MAX_CONFIG_BYTES = 1024 * 1024;

pub const Report = struct {
    arena: std.heap.ArenaAllocator,
    /// Paths whose value is `enc2:` after the save.
    encrypted_paths: []const []const u8 = &.{},
    /// How many of `encrypted_paths` were plaintext before the save.
    newly_encrypted: usize = 0,
    /// Secret-looking string fields (by key name) still plaintext after save.
    plaintext_suspects: []const []const u8 = &.{},
    paired_tokens_total: usize = 0,
    /// Paired tokens that were stored unhashed before the save.
    paired_tokens_newly_hashed: usize = 0,
    external_key: bool = false,

    pub fn deinit(self: *Report) void {
        self.arena.deinit();
    }
};

const Scan = struct {
    encrypted: std.ArrayListUnmanaged([]const u8) = .empty,
    suspects: std.ArrayListUnmanaged([]const u8) = .empty,
    paired_total: usize = 0,
    paired_unhashed: usize = 0,
};

/// Key names that indicate a credential when holding a non-empty string.
const secret_key_markers = [_][]const u8{ "token", "secret", "password", "api_key", "apikey", "auth_key", "private_key", "aes_key", "encrypt_key" };
/// Key names that match a marker but name non-secret data.
const non_secret_keys = [_][]const u8{ "token_env", "api_key_env", "webhook_secret_env", "secret_env" };

fn looksSecretKey(key: []const u8) bool {
    for (non_secret_keys) |name| {
        if (std.ascii.eqlIgnoreCase(key, name)) return false;
    }
    for (secret_key_markers) |marker| {
        if (std.ascii.indexOfIgnoreCase(key, marker) != null) return true;
    }
    return false;
}

fn scanValue(
    allocator: std.mem.Allocator,
    scan: *Scan,
    path: []const u8,
    key: []const u8,
    value: std.json.Value,
) !void {
    switch (value) {
        .string => |str| {
            if (secrets.SecretStore.isEncrypted(str)) {
                try scan.encrypted.append(allocator, path);
            } else if (str.len > 0 and looksSecretKey(key)) {
                try scan.suspects.append(allocator, path);
            }
        },
        .array => |arr| for (arr.items, 0..) |item, i| {
            const child = try std.fmt.allocPrint(allocator, "{s}[{d}]", .{ path, i });
            // Array items inherit the parent key for the secret heuristic.
            try scanValue(allocator, scan, child, key, item);
        },
        .object => |obj| {
            var it = obj.iterator();
            while (it.next()) |entry| {
                const child = if (path.len == 0)
                    try allocator.dupe(u8, entry.key_ptr.*)
                else
                    try std.fmt.allocPrint(allocator, "{s}.{s}", .{ path, entry.key_ptr.* });
                try scanValue(allocator, scan, child, entry.key_ptr.*, entry.value_ptr.*);
            }
        },
        else => {},
    }
}

fn scanPairedTokens(scan: *Scan, root: std.json.Value) void {
    if (root != .object) return;
    const gateway = root.object.get("gateway") orelse return;
    if (gateway != .object) return;
    const tokens = gateway.object.get("paired_tokens") orelse return;
    if (tokens != .array) return;
    for (tokens.array.items) |item| {
        if (item != .string) continue;
        scan.paired_total += 1;
        if (!pairing.isTokenHash(item.string)) scan.paired_unhashed += 1;
    }
}

fn scanContent(allocator: std.mem.Allocator, content: []const u8) !Scan {
    const root = try std.json.parseFromSliceLeaky(std.json.Value, allocator, content, .{});
    var scan = Scan{};
    try scanValue(allocator, &scan, "", "", root);
    scanPairedTokens(&scan, root);
    // Drop paired token items from the suspect list (they are reported as
    // hashed/unhashed counts instead).
    var kept: std.ArrayListUnmanaged([]const u8) = .empty;
    for (scan.suspects.items) |path| {
        if (std.mem.startsWith(u8, path, "gateway.paired_tokens[")) continue;
        try kept.append(allocator, path);
    }
    scan.suspects = kept;
    return scan;
}

fn readFile(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const file = try std_compat.fs.openFileAbsolute(path, .{});
    defer file.close();
    return try file.readToEndAlloc(allocator, MAX_CONFIG_BYTES);
}

fn containsPath(list: []const []const u8, path: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, path)) return true;
    }
    return false;
}

/// Re-save `cfg` (already loaded, secrets decrypted in memory) and report
/// what changed on disk. Refuses when `secrets.encrypt` is off, since the
/// save would then write secrets as plaintext.
pub fn reseal(allocator: std.mem.Allocator, cfg: *const Config) !Report {
    if (!cfg.secrets.encrypt) return error.EncryptionDisabled;

    var report = Report{ .arena = std.heap.ArenaAllocator.init(allocator) };
    errdefer report.deinit();
    const a = report.arena.allocator();

    const config_dir = std_compat.fs.path.dirname(cfg.config_path) orelse ".";
    const store = secrets.SecretStore.init(config_dir, true);
    report.external_key = store.external_key;
    // Fail before writing anything if an external key is configured but unusable.
    try store.checkKey();

    const before_content = try readFile(a, cfg.config_path);
    const before = try scanContent(a, before_content);

    try cfg.save();

    const after_content = try readFile(a, cfg.config_path);
    const after = try scanContent(a, after_content);

    for (after.encrypted.items) |path| {
        if (!containsPath(before.encrypted.items, path)) report.newly_encrypted += 1;
    }
    report.encrypted_paths = after.encrypted.items;
    report.plaintext_suspects = after.suspects.items;
    report.paired_tokens_total = after.paired_total;
    report.paired_tokens_newly_hashed = before.paired_unhashed -| after.paired_unhashed;
    if (after.paired_unhashed != 0) return error.PairedTokensNotHashed;
    return report;
}

/// Print the report: field names and counters only.
pub fn printReport(w: *std.Io.Writer, config_path: []const u8, report: *const Report) !void {
    try w.print("Resealed {s}\n", .{config_path});
    try w.print("  key source:        {s}\n", .{if (report.external_key) secrets.SECRET_KEY_FILE_ENV else "local .secret_key"});
    try w.print("  encrypted fields:  {d} (newly encrypted: {d})\n", .{ report.encrypted_paths.len, report.newly_encrypted });
    for (report.encrypted_paths) |path| {
        try w.print("    enc2: {s}\n", .{path});
    }
    try w.print("  paired_tokens:     {d} hashed (newly hashed: {d})\n", .{ report.paired_tokens_total, report.paired_tokens_newly_hashed });
    if (report.plaintext_suspects.len > 0) {
        try w.print("  WARNING: {d} secret-looking field(s) still plaintext (not covered by encryption):\n", .{report.plaintext_suspects.len});
        for (report.plaintext_suspects) |path| {
            try w.print("    plain: {s}\n", .{path});
        }
    } else {
        try w.print("  plaintext secret-looking fields: 0\n", .{});
    }
}

// ── Tests ──────────────────────────────────────────────────────────────

test "looksSecretKey flags credential names but not env references" {
    try std.testing.expect(looksSecretKey("bot_token"));
    try std.testing.expect(looksSecretKey("api_key"));
    try std.testing.expect(looksSecretKey("webhook_secret"));
    try std.testing.expect(looksSecretKey("sasl_password"));
    try std.testing.expect(!looksSecretKey("token_env"));
    try std.testing.expect(!looksSecretKey("api_key_env"));
    try std.testing.expect(!looksSecretKey("model"));
    try std.testing.expect(!looksSecretKey("allow_from"));
}

test "reseal encrypts plaintext channel and provider secrets and hashes paired tokens" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try std_compat.fs.Dir.wrap(tmp.dir).realpathAlloc(allocator, ".");
    defer allocator.free(base);
    const config_path = try std.fmt.allocPrint(allocator, "{s}/config.json", .{base});
    defer allocator.free(config_path);

    const legacy =
        \\{"models": {"providers": {"openrouter": {"api_key": "sk-plain-provider"}}},
        \\ "channels": {"telegram": {"accounts": {"main": {"bot_token": "123:PLAIN", "webhook_secret": "telegram-webhook-secret-012345"}}}},
        \\ "gateway": {"paired_tokens": ["nbt_plain_paired_token"]}}
    ;
    try std_compat.fs.Dir.wrap(tmp.dir).writeFile(.{ .sub_path = "config.json", .data = legacy });

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var cfg = Config{ .workspace_dir = base, .config_path = config_path, .allocator = arena.allocator() };
    try cfg.parseJson(legacy);

    var report = try reseal(allocator, &cfg);
    defer report.deinit();

    try std.testing.expectEqual(@as(usize, 3), report.encrypted_paths.len);
    try std.testing.expectEqual(@as(usize, 3), report.newly_encrypted);
    try std.testing.expect(containsPath(report.encrypted_paths, "models.providers.openrouter.api_key"));
    try std.testing.expect(containsPath(report.encrypted_paths, "channels.telegram.accounts.main.bot_token"));
    try std.testing.expect(containsPath(report.encrypted_paths, "channels.telegram.accounts.main.webhook_secret"));
    try std.testing.expectEqual(@as(usize, 1), report.paired_tokens_total);
    try std.testing.expectEqual(@as(usize, 1), report.paired_tokens_newly_hashed);
    try std.testing.expectEqual(@as(usize, 0), report.plaintext_suspects.len);

    const content = try readFile(allocator, config_path);
    defer allocator.free(content);
    for ([_][]const u8{ "sk-plain-provider", "123:PLAIN", "telegram-webhook-secret-012345", "nbt_plain_paired_token" }) |secret| {
        try std.testing.expect(std.mem.indexOf(u8, content, secret) == null);
    }

    // The printed report never contains secret values.
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try printReport(&out.writer, config_path, &report);
    for ([_][]const u8{ "sk-plain-provider", "123:PLAIN", "telegram-webhook-secret-012345", "nbt_plain", "enc2:0", "enc2:1" }) |needle| {
        try std.testing.expect(std.mem.indexOf(u8, out.written(), needle) == null);
    }

    // Second reseal is idempotent: nothing newly encrypted or hashed.
    var reloaded_arena = std.heap.ArenaAllocator.init(allocator);
    defer reloaded_arena.deinit();
    var reloaded = Config{ .workspace_dir = base, .config_path = config_path, .allocator = reloaded_arena.allocator() };
    try reloaded.parseJson(content);
    try std.testing.expectEqualStrings("123:PLAIN", reloaded.channels.telegram[0].bot_token);
    var second = try reseal(allocator, &reloaded);
    defer second.deinit();
    try std.testing.expectEqual(@as(usize, 3), second.encrypted_paths.len);
    try std.testing.expectEqual(@as(usize, 0), second.newly_encrypted);
    try std.testing.expectEqual(@as(usize, 0), second.paired_tokens_newly_hashed);
}

test "reseal refuses when secrets.encrypt is disabled" {
    var cfg = Config{ .workspace_dir = "/tmp/yc", .config_path = "/tmp/yc/config.json", .allocator = std.testing.allocator };
    cfg.secrets.encrypt = false;
    try std.testing.expectError(error.EncryptionDisabled, reseal(std.testing.allocator, &cfg));
}

test "reseal keeps api_key_env as plain text and never persists the env-sourced key" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try std_compat.fs.Dir.wrap(tmp.dir).realpathAlloc(allocator, ".");
    defer allocator.free(base);
    const config_path = try std.fmt.allocPrint(allocator, "{s}/config.json", .{base});
    defer allocator.free(config_path);

    const platform = @import("platform.zig");
    try platform.setProcessEnv(allocator, "NULLCLAW_TEST_RESEAL_PROVIDER_KEY", "test-env-key-reseal");
    defer platform.setProcessEnv(allocator, "NULLCLAW_TEST_RESEAL_PROVIDER_KEY", null) catch {};

    const legacy =
        \\{"models": {"providers": {
        \\  "tokenplan": {"api_key_env": "NULLCLAW_TEST_RESEAL_PROVIDER_KEY", "base_url": "https://example.com/v1"},
        \\  "openrouter": {"api_key": "sk-plain-provider"}}}}
    ;
    try std_compat.fs.Dir.wrap(tmp.dir).writeFile(.{ .sub_path = "config.json", .data = legacy });

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var cfg = Config{ .workspace_dir = base, .config_path = config_path, .allocator = arena.allocator() };
    try cfg.parseJson(legacy);
    try cfg.resolveProviderApiKeyEnv(); // as Config.load does

    var report = try reseal(allocator, &cfg);
    defer report.deinit();

    try std.testing.expectEqual(@as(usize, 1), report.encrypted_paths.len);
    try std.testing.expect(containsPath(report.encrypted_paths, "models.providers.openrouter.api_key"));
    try std.testing.expect(!containsPath(report.encrypted_paths, "models.providers.tokenplan.api_key_env"));
    try std.testing.expectEqual(@as(usize, 0), report.plaintext_suspects.len);

    const content = try readFile(allocator, config_path);
    defer allocator.free(content);
    try std.testing.expect(std.mem.indexOf(u8, content, "test-env-key-reseal") == null);
    try std.testing.expect(std.mem.indexOf(u8, content, "\"api_key_env\": \"NULLCLAW_TEST_RESEAL_PROVIDER_KEY\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "\"tokenplan\": {\"api_key\"") == null);
}
