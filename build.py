"""Produce native echo binaries and an Apple Silicon object on Linux x86-64."""
import argparse
import hashlib
import importlib.util
import platform
import subprocess
import tarfile
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent
OUT = ROOT / "build"
GOOSE = "goose-to-wasm-v2026.6-29-linux-x64"
WT = "7f63f82672c5a792fc0517cf405eb9b6057dcd83"
LINUX = "83cfb769d43ca0da64b79d6b6a7ad69b26a19f1c"
ARCHIVES = {
    "goose": (f"https://github.com/mewhhaha/goose-to-wasm/releases/download/v2026.6-29/{GOOSE}.tar.gz",
              "1adcbdf884ec828d938e394fb051c3f5f0171d0bba7e9cbc670ce5e50e7bce69"),
    "aot": ("https://github.com/mewhhaha/wtime/releases/download/v0.18.55/"
            "wtime-aot-v0.18.55-x86_64-unknown-linux-gnu.tar.gz",
            "b5923846735f2866b38fe68813a3d6961e8da2bf81fc02adabf26398e0fc64b3"),
    "wtime": (f"https://codeload.github.com/mewhhaha/wtime/tar.gz/{WT}",
              "5ca225aef0426275ad970f01e8545603935e420ee57edde1f1974510c59ad71b"),
    "linux": (f"https://codeload.github.com/mewhhaha/goose-linux/tar.gz/{LINUX}",
              "a56cabfdee18525e0a22d6343526b7b94b8f0cf535b58a7a23ca8060ab4776fe"),
}


def tools(stage):
    for name, (url, sha) in ARCHIVES.items():
        path = OUT / (sha + ".tar.gz")
        if not path.exists():
            tmp = stage / "download"
            subprocess.run(["curl", "-fsSL", "--retry", "3", url, "-o", tmp], check=True)
            if hashlib.sha256(tmp.read_bytes()).hexdigest() != sha:
                raise SystemExit(f"Bad download checksum for {url}")
            tmp.replace(path)
        if hashlib.sha256(path.read_bytes()).hexdigest() != sha:
            raise SystemExit(f"Bad archive checksum, remove {path}")
        with tarfile.open(path) as archive:
            members = archive.getmembers()
            if name == "linux":
                members = [m for m in members if m.name.startswith(f"goose-linux-{LINUX}/src/linux/")]
            elif name == "wtime":
                members = [m for m in members if m.name.startswith(
                    (f"wtime-{WT}/src/", f"wtime-{WT}/scripts/"))]
            archive.extractall(stage, members=members, filter="data")
            if name in ("wtime", "goose"):
                source = f"wtime-{WT}/LICENSE-MIT" if name == "wtime" else f"{GOOSE}/LICENSE"
                (OUT / f"LICENSE-{name}").write_bytes(archive.extractfile(source).read())
    wt = stage / f"wtime-{WT}"
    spec = importlib.util.spec_from_file_location("wtime_build", wt / "scripts/build.py")
    build = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(build)
    return build, str(stage / GOOSE / "bin/goosew"), str(stage / "wtime-aot")


def register_stream_options(wt):
    """Register one fixed socket operation in the temporary Linux linker."""
    aot = wt.ROOT / "src/aot"
    imports = aot / "x64_process.goose"
    source = imports.read_text()
    marker = 'name == "wt_socket" ||'
    if source.count(marker) != 1:
        raise SystemExit("Unexpected wtime socket import table")
    imports.write_text(source.replace(marker, marker + ' name == "gh_stream_options" ||'))
    with (aot / "support/runner.goose").open("a") as out:
        out.write("\n" + (ROOT / "src/linux_runner.goose").read_text())


def build(target, stage, wt, goose, aot):
    print(f"Building {target}", flush=True)
    src = stage / target
    src.mkdir()
    for name in ("echo", "host"):
        (src / f"{name}.goose").symlink_to(ROOT / f"src/{name}.goose")
    (src / "backend.goose").symlink_to(ROOT / f"src/{target}.goose")
    if target == "linux":
        (src / "linux").symlink_to(stage / f"goose-linux-{LINUX}/src/linux")
    else:
        (src / "platform").symlink_to(wt.ROOT / "src/platform")
        (src / "desktop.goose").symlink_to(ROOT / "src/desktop.goose")
    cache = OUT / "cache"
    cache.mkdir(exist_ok=True)
    wasm = src / "echo.wasm"
    flags = ["--cache-dir", str(cache), *wt.WASM_OPT_FLAGS, "-O2"]
    # The echo owns a few bounded stacks. Use the compiler's native memory64
    # layout for it and leave the bootstrap linkers on wtime's pinned layout.
    wt.run([goose, str(src / "echo.goose"), "--target", "wasm-direct", "--wasm-memory64",
            "--wasm-sparse-stacks", *flags, "--wasm-max-pages", "65536", "-o", str(wasm)])
    if target == "linux":
        result = OUT / "echo"
        register_stream_options(wt)
        # link_linux_host defaults to the builder's native extensions.
        # Use wtime's release baseline for transfer between x64 machines.
        compiler = wt.linux_linker(goose, aot, wt.tool_digest(aot), cache, "-O2", src)
        wt.compile_native(*compiler, wasm, "x64", result,
                          "--guard-pages", "--target-cpu", "x86-64-v2")
        result.chmod(0o755)
    else:
        linker = src / "link"
        module = src / "link.wasm"
        wt.build_goose(goose, "src/tool_link.goose",
                       [*wt.WASM_MEM64_FLAGS, *flags, "--wasm-max-pages", wt.AOT_PAGES, "-o", str(module)],
                       tool_os="windows" if target == "windows" else "macos_arm")
        wt.compile_native(aot, wt.tool_digest(aot), module, "x64", linker)
        linker.chmod(0o700)
        result = OUT / ("echo.exe" if target == "windows" else "echo.macos.o")
        wt.run([str(linker), "--allow-files", str(OUT), "--", str(wasm), str(result)])
    print(f"{result.name} {result.stat().st_size} bytes", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("target", choices=["linux", "windows", "macos", "all"], default="linux", nargs="?")
    args = parser.parse_args()
    if (platform.system(), platform.machine()) != ("Linux", "x86_64"):
        parser.error("build on Linux x86-64")
    OUT.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=OUT) as directory:
        stage = Path(directory)
        toolchain = tools(stage)
        for target in (["linux", "macos", "windows"] if args.target == "all" else [args.target]):
            build(target, stage, *toolchain)
