//! Builds `native/math`, the Rust library that lays out LaTeX.
const std = @import("std");

/// The static library for the target, or null if math isn't supported there.
pub fn create(b: *std.Build, target: std.Target) ?std.Build.LazyPath {
    const triple = switch (target.os.tag) {
        .macos => switch (target.cpu.arch) {
            .aarch64 => "aarch64-apple-darwin",
            .x86_64 => "x86_64-apple-darwin",
            else => return null,
        },
        .linux => switch (target.cpu.arch) {
            .aarch64 => if (target.abi.isMusl()) "aarch64-unknown-linux-musl" else "aarch64-unknown-linux-gnu",
            .x86_64 => if (target.abi.isMusl()) "x86_64-unknown-linux-musl" else "x86_64-unknown-linux-gnu",
            else => return null,
        },
        else => return null,
    };

    const cargo = b.addSystemCommand(&.{ "cargo", "build", "--quiet", "--locked", "--release", "--target", triple });
    cargo.setName(b.fmt("cargo build math {s}", .{triple}));
    cargo.addArg("--manifest-path");
    cargo.addFileArg(b.path("native/math/Cargo.toml"));
    cargo.addFileInput(b.path("native/math/Cargo.lock"));
    cargo.addFileInput(b.path("native/math/src/lib.rs"));
    if (target.os.tag == .macos) cargo.setEnvironmentVariable("MACOSX_DEPLOYMENT_TARGET", "13.0");
    cargo.addArg("--target-dir");
    const out = cargo.addOutputDirectoryArg("math");
    return out.path(b, b.fmt("{s}/release/libghostty_math.a", .{triple}));
}
