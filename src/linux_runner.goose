// Fixed Linux TCP options for a checked stream. The runner owns all
// pointers passed to wtime's typed setsockopt binding.
export fn gh_stream_options(fd: i64) -> i64 {
    if fd < 0 || fd > 2147483647 { return -9; }
    var on: u32[1] = [1];
    let rc = sys_set_option(fd, 6, 1, on, 4); // IPPROTO_TCP, TCP_NODELAY
    if rc < 0 { return rc; }

    // Ask Linux for backpressure after one 64 KiB chunk of unsent data.
    // This controls writability and leaves buffer autotuning enabled.
    var threshold: u32[1] = [65536];
    let limit = sys_set_option(fd, 6, 25, threshold, 4); // TCP_NOTSENT_LOWAT
    return if limit == -92 { 0 } else { limit }; // ENOPROTOOPT before Linux 3.12
}
