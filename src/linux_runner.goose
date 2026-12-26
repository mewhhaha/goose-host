// Linux x64 runner extension. Only expose TCP_NODELAY on a checked fd.
// Reuse wtime's typed setsockopt binding and keep the pointer in the runner.
export fn gh_nodelay(fd: i64) -> i64 {
    if fd < 0 || fd > 2147483647 { return -9; }
    var on: u32[1] = [1];
    return sys_set_option(fd, 6, 1, on, 4);
}
