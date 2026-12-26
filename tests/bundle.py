"""Package only the tested native echo, then exercise the extracted copy."""
import hashlib
import os
import platform
import shutil
import socket
import subprocess
import tempfile
from pathlib import Path

from contract import EXE, LIMIT, WINDOWS, receive, server


def bundle():
    target = {
        ("Linux", "x86_64"): "linux-x64",
        ("Darwin", "arm64"): "macos-arm64",
        ("Windows", "amd64"): "windows-x64",
    }[platform.system(), platform.machine().lower()]
    out = EXE.parent
    files = (EXE, out / "LICENSE-goose", out / "LICENSE-wtime")
    with tempfile.TemporaryDirectory(dir=out) as directory:
        stage = Path(directory) / "stage"
        stage.mkdir()
        hashes = []
        for source in files:
            shutil.copy(source, stage / source.name)
            hashes.append(f"{hashlib.sha256(source.read_bytes()).hexdigest()}  {source.name}")
        (stage / "SHA256SUMS").write_text("\n".join(hashes) + "\n", encoding="ascii", newline="\n")
        launch = r".\echo.exe" if WINDOWS else "./echo"
        (stage / "RUN.txt").write_text(
            f"Goose loopback echo for {target}\n"
            f"Source revision {os.environ.get('GITHUB_SHA', 'local build')}\n\n"
            f"Run {launch} --check for a self-test.\n"
            f"Run {launch} to print an ephemeral 127.0.0.1 endpoint.\n"
            "Connect one TCP client within 30 seconds. Bytes echo until FIN or idle timeout.\n",
            encoding="utf-8",
        )
        archive = shutil.make_archive(str(out / f"goose-host-{target}"),
                                      "zip" if WINDOWS else "gztar", stage)
        extracted = Path(directory) / "unpacked"
        shutil.unpack_archive(archive, extracted, filter=None if WINDOWS else "data")
        for source in files:
            if source.read_bytes() != (extracted / source.name).read_bytes():
                raise AssertionError(f"archive changed {source.name}")
        binary = extracted / EXE.name
        subprocess.run([binary, "--check"], check=True, timeout=LIMIT)
        with server(exe=binary) as (client, _):
            message = b"hello from the extracted echo\n"
            client.sendall(message)
            client.shutdown(socket.SHUT_WR)
            if receive(client, len(message)) != message or client.recv(1):
                raise AssertionError("incorrect echo or missing EOF in packaged program")
        print(f"Verified {Path(archive).name} through the extracted executable")


if __name__ == "__main__":
    bundle()
