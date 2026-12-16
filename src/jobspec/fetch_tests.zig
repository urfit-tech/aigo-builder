const std = @import("std");

const setup =
    \\export HOME="$PWD/home" XDG_CONFIG_HOME="$PWD/home"
    \\export GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0 GIT_ALLOW_PROTOCOL=file
    \\export GIT_AUTHOR_NAME=a GIT_AUTHOR_EMAIL=a@example.com
    \\export GIT_COMMITTER_NAME=a GIT_COMMITTER_EMAIL=a@example.com
    \\export LC_ALL=C
    \\mkdir home
    \\commit() {
    \\  git -C "$1" add -A
    \\  git -C "$1" commit -qm test
    \\}
    \\repo() {
    \\  git init -q "$1"
    \\  echo "$3" > "$1/$2"
    \\  commit "$1"
    \\}
    \\
;

fn check(comptime scenario: []const u8) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const credentials = try std.mem.replaceOwned(u8, a, @embedFile("fetch.sh"), "/etc/aigo-builder/git", "./git");
    const script = try std.mem.replaceOwned(u8, a, credentials, "/workspace", "./workspace");
    try tmp.dir.writeFile(io, .{ .sub_path = "fetch.sh", .data = script });
    const result = try std.process.run(a, io, .{
        .cwd = .{ .dir = tmp.dir },
        .argv = &.{ "env", "-i", "PATH=/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin", "sh", "-eu", "-c", setup ++ scenario },
        .timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(30) } },
    });
    if (!result.term.success()) {
        std.debug.print("fetch fixture {f}\n{s}\n{s}", .{ result.term, result.stdout, result.stderr });
        return error.FetchFixtureFailed;
    }
}

test "fetch checks out nested submodules at their recorded commits" {
    try check(
        \\repo icons icon.svg '<svg/>'
        \\repo theme style.css v1
        \\git -C theme submodule -q add ../icons icons
        \\commit theme
        \\repo site hugo.toml paper
        \\git -C site submodule -q add ../theme themes/paper
        \\commit site
        \\echo v2 > theme/style.css
        \\commit theme
        \\sh fetch.sh "file://$PWD/site" "$(git -C site rev-parse HEAD)"
        \\test "$(cat workspace/src/themes/paper/style.css)" = v1
        \\test "$(cat workspace/src/themes/paper/icons/icon.svg)" = '<svg/>'
    );
}

test "fetch fails and identifies an unavailable submodule" {
    try check(
        \\repo theme style.css v1
        \\repo site hugo.toml paper
        \\git -C site submodule -q add ../theme themes/paper
        \\git -C site config -f .gitmodules submodule.themes/paper.url ../gone
        \\commit site
        \\if sh fetch.sh "file://$PWD/site" "$(git -C site rev-parse HEAD)" 2>fetch.err; then exit 1; fi
        \\grep -q "'themes/paper'" fetch.err
    );
}

test "the basic auth helper is scoped to the original protocol, host, and port" {
    try check(
        \\mkdir git
        \\touch git/password
        \\if sh fetch.sh https://user@git.example:4443/acme/app.git HEAD 2>fetch.err; then exit 1; fi
        \\grep -q "transport 'https' not allowed" fetch.err
        \\git config --get-urlmatch credential.helper https://git.example:4443/acme/theme.git | grep -q 'git/password'
        \\for other in https://git.example:4444 http://git.example:4443 https://other.example:4443; do
        \\  if git config --get-urlmatch credential.helper "$other/acme/theme.git"; then exit 1; fi
        \\done
    );
}
