import platform
import subprocess
from pathlib import Path

exe = Path("build/echo.exe" if platform.system() == "Windows" else "build/echo")
print(platform.system(), platform.machine(), exe.stat().st_size, "bytes", flush=True)
assert subprocess.check_output([exe], timeout=10).strip() == b"8"
print("Wake delivered")
