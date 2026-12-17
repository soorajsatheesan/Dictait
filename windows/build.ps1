$ErrorActionPreference = "Stop"
$repo = Split-Path $PSScriptRoot -Parent
Set-Location $repo
$version = (Get-Content desktop/package.json -Raw | ConvertFrom-Json).version
python -m pip install -r windows/requirements.txt "pyinstaller>=6.16,<7"
if ($LASTEXITCODE -ne 0) { throw "Dependency installation failed" }
python -m unittest discover -s windows/tests -v
if ($LASTEXITCODE -ne 0) { throw "Desktop tests failed" }

# PyAV (av) bundles ~80 MB of FFmpeg DLLs; voice_shortcuts.stt imports faster_whisper without it
# and decodes live/WAV audio directly via numpy + stdlib wave.
$excludes = @(
    "av", "sympy", "mpmath", "pytest", "pydoc", "doctest", "lib2to3",
    "pip", "wheel", "setuptools", "IPython", "matplotlib", "scipy", "PIL",
    "torch", "pandas", "cv2", "xmlrpc", "ftplib", "imaplib", "poplib",
    "smtplib", "turtle", "turtledemo", "tkinter.test", "idlelib", "ensurepip",
    "venv", "sqlite3", "curses", "numpy.testing", "numpy.f2py", "numpy.tests",
    "ctranslate2.converters", "onnxruntime.quantization", "onnxruntime.tools",
    "onnxruntime.transformers", "onnxruntime.training",
    "huggingface_hub.inference", "huggingface_hub.commands", "tokenizers.tools"
)
$excludeArgs = @()
foreach ($mod in $excludes) { $excludeArgs += @("--exclude-module", $mod) }

python -m PyInstaller --noconfirm --clean --onedir --windowed --optimize 1 --name Dictait `
    --paths $repo --distpath dist/windows --workpath dist/windows-work --specpath dist `
    --collect-all soxr --collect-all transcribe_cpp --collect-all transcribe_cpp_native --collect-all uiautomation `
    --copy-metadata transcribe-cpp --copy-metadata transcribe-cpp-native `
    --collect-all faster_whisper --collect-all ctranslate2 --collect-all tokenizers `
    --collect-all onnxruntime --collect-all sounddevice --collect-all _sounddevice_data `
    --copy-metadata faster-whisper @excludeArgs windows/app.py
if ($LASTEXITCODE -ne 0) { throw "Windows packaging failed" }

# Prune headers, static libs, debug symbols, 32-bit/non-Windows binaries, tests, Tcl/Tk locales, and any PyAV leftovers.
@'
from pathlib import Path
import shutil

internal = Path("dist/windows/Dictait/_internal")
drop_dirs = {"tests", "test", "testing", "include", "benchmarks", "examples", "demos", "tzdata", "msgs", "av", "av.libs"}
drop_exts = {".h", ".hpp", ".lib", ".a", ".pdb", ".cmake", ".pyi", ".c", ".cpp", ".pyx", ".pxd", ".dylib", ".so"}
drop_names = {"libportaudio32bit.dll", "UIAutomationClient_X86.dll"}
removed_bytes = 0

def dir_size(p: Path) -> int:
    return sum(f.stat().st_size for f in p.rglob("*") if f.is_file())

for entry in list(internal.rglob("*")):
    if not entry.exists():
        continue
    if entry.is_dir():
        if entry.name in drop_dirs or entry.name.startswith(("av-", "sympy-", "mpmath-")):
            removed_bytes += dir_size(entry)
            shutil.rmtree(entry, ignore_errors=True)
    elif entry.is_file():
        if entry.suffix.lower() in drop_exts or entry.name in drop_names or entry.name.lower().startswith("libportaudio32bit"):
            removed_bytes += entry.stat().st_size
            entry.unlink(missing_ok=True)
        elif entry.name.lower().startswith(("avcodec-", "avformat-", "avutil-", "avfilter-", "avdevice-", "swresample-", "swscale-")) and entry.suffix.lower() == ".dll":
            removed_bytes += entry.stat().st_size
            entry.unlink(missing_ok=True)

total = dir_size(Path("dist/windows/Dictait"))
print(f"Pruned {removed_bytes / 1048576:.1f} MB from _internal; unpacked app = {total / 1048576:.1f} MB")
sizes = []
for child in internal.iterdir():
    sz = dir_size(child) if child.is_dir() else child.stat().st_size
    sizes.append((sz, child.name))
for sz, name in sorted(sizes, reverse=True)[:12]:
    print(f"  {sz / 1048576:6.1f} MB  {name}")
'@ | python -
if ($LASTEXITCODE -ne 0) { throw "Windows bundle pruning failed" }

Copy-Item LICENSE dist/windows/Dictait/LICENSE.txt
Copy-Item windows/README.md dist/windows/Dictait/README.txt
$smokeLog = "$repo/dist/windows-smoke.log"
Remove-Item $smokeLog -ErrorAction SilentlyContinue
$env:DICTAIT_SMOKE_LOG = $smokeLog
$smoke = Start-Process -FilePath "$repo/dist/windows/Dictait/Dictait.exe" -ArgumentList "--self-test" -PassThru
if (-not $smoke.WaitForExit(90000)) { $smoke.Kill(); throw "Packaged app smoke test timed out" }
if ($smoke.ExitCode -ne 0) {
    if (Test-Path $smokeLog) { Get-Content $smokeLog }
    throw "Packaged app failed its import smoke check (exit $($smoke.ExitCode))"
}
New-Item -ItemType Directory -Force dist/release | Out-Null
$zipPath = "dist/release/Dictait-$version-windows-x64.zip"
@'
from pathlib import Path
import sys
import zipfile

zip_path = Path(sys.argv[1])
zip_path.unlink(missing_ok=True)
root = Path("dist/windows")
with zipfile.ZipFile(zip_path, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as zf:
    for item in sorted((root / "Dictait").rglob("*")):
        if item.is_file():
            zf.write(item, item.relative_to(root).as_posix())
print(f"Wrote {zip_path} ({zip_path.stat().st_size / 1048576:.2f} MB)")
'@ | python - "$zipPath"
if ($LASTEXITCODE -ne 0) { throw "Windows ZIP creation failed" }
