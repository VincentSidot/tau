//! Translates raw Neutrino / Zig image backend error strings into clear, actionable
//! English guidance for the Art Director and classifies error causes for loop breaking (`#74.3`, `#74.4`).

const std = @import("std");

const Allocator = std.mem.Allocator;

/// Translated error message + stable short cause key for repeat-failure detection.
pub const TranslatedError = struct {
    cause_key: []const u8,
    message: []u8,

    /// Releases owned message string.
    pub fn deinit(self: *TranslatedError, gpa: Allocator) void {
        gpa.free(self.message);
    }
};

/// Translates a raw error string from `/v1/images/*` into a concise actionable sentence
/// (never exposing raw Zig error names like `RegionSizeMismatch` or `OutOfMemory`, `#74.3`).
pub fn translateImageError(gpa: Allocator, raw_err: []const u8) Allocator.Error!TranslatedError {
    if (containsIgnoreCase(raw_err, "RegionSizeMismatch")) {
        return .{
            .cause_key = "region_size_mismatch",
            .message = try gpa.dupe(u8, "The local region edit must match the exact pixel dimensions of the source image. Keep the source size for the region edit and upscale only at finish."),
        };
    }
    if (containsIgnoreCase(raw_err, "OutOfMemory") or containsIgnoreCase(raw_err, "VramExhausted") or
        containsIgnoreCase(raw_err, "out of memory") or containsIgnoreCase(raw_err, "CUDA") or
        containsIgnoreCase(raw_err, "VRAM"))
    {
        return .{
            .cause_key = "vram_oom",
            .message = try gpa.dupe(u8, "The graphics card ran out of memory at this image size. Keep a smaller draft or ask the user if they want to lower the resolution."),
        };
    }
    if (containsIgnoreCase(raw_err, "ModelNotFound") or containsIgnoreCase(raw_err, "unknown model")) {
        return .{
            .cause_key = "model_not_found",
            .message = try gpa.dupe(u8, "The requested image model is not installed on the image server. Switch to an available model or ask the user."),
        };
    }
    if (containsIgnoreCase(raw_err, "InvalidRegion") or containsIgnoreCase(raw_err, "region")) {
        return .{
            .cause_key = "invalid_region",
            .message = try gpa.dupe(u8, "The marked edit region could not be applied to this image. Check the coordinates or ask the user to mark the region again."),
        };
    }
    if (containsIgnoreCase(raw_err, "Cancelled") or containsIgnoreCase(raw_err, "cancelled")) {
        return .{
            .cause_key = "cancelled",
            .message = try gpa.dupe(u8, "The image generation was cancelled before finishing."),
        };
    }
    if (containsIgnoreCase(raw_err, "InvalidDimensions") or containsIgnoreCase(raw_err, "multiple of")) {
        return .{
            .cause_key = "invalid_dimensions",
            .message = try gpa.dupe(u8, "The image dimensions are not supported by this model (sides must be a valid multiple of 16 within model limits)."),
        };
    }
    return .{
        .cause_key = "image_backend_error",
        .message = try gpa.print("The image server could not complete this request ({s}). Check the parameters or tell the user if the issue persists.", .{
            raw_err[0..@min(raw_err.len, 180)],
        }),
    };
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}
