//! A codec or container specific setting, such as `profile=main` or `movflags=frag_keyframe`.

const av = @import("av");

const Option = @This();

key: [*:0]const u8,
value: [*:0]const u8,

/// Free the result with `free` once ffmpeg has consumed it.
pub fn dictionary(options: []const Option) error{OutOfMemory}!av.Dictionary.Mutable {
    var result: av.Dictionary.Mutable = .empty;
    errdefer result.free();

    for (options) |option| {
        try result.set(option.key, option.value, .{});
    }

    return result;
}

/// ffmpeg leaves the options it did not use in the dictionary.
pub fn rejectUnused(options: av.Dictionary.Mutable) error{OptionNotFound}!void {
    if (options.count() > 0) {
        return error.OptionNotFound;
    }
}
