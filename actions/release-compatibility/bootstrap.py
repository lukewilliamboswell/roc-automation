"""Build the pinned Roc controller with native paths on every hosted OS."""
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import time

# Match the bounded package-download retry policy in scripts/src/Examples.roc (PR #169):
# up to 3 total attempts with 1s and 3s backoff, only on explicit download diagnostics.
BUILD_RETRY_DELAYS = (1, 3)
_DOWNLOAD_FAILED_PATTERNS = (
    re.compile(r"(?m)^\s*Error:\s*DownloadFailed\.?\s*$"),
    re.compile(r"(?m)^\s*(?:Error:\s*|error:\s*)?Failed to download\b"),
)
_RELEASE_TOOLING_DIR = re.compile(
    r"roc-(?:linux_x86_64|linux_arm64|macos_apple_silicon|macos_x86_64|windows_x86_64)-"
    r"(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)(?:-[0-9A-Za-z]+(?:\.[0-9A-Za-z]+)*)?"
)


def _decode(stream) -> str:
    if isinstance(stream, bytes):
        return stream.decode("utf-8", errors="replace")
    if isinstance(stream, str):
        return stream
    return ""


def format_command(command: list[str]) -> str:
    return " ".join(shlex.quote(arg) for arg in command)


def is_package_download_failure(stderr: str) -> bool:
    if not isinstance(stderr, str) or not stderr:
        return False
    return any(pattern.search(stderr) for pattern in _DOWNLOAD_FAILED_PATTERNS)


def is_expected_tooling_dir(tooling: Path, installs: Path) -> bool:
    return (
        tooling.parent.parent == installs
        and tooling.parent.name.startswith("roc-nightly-")
        and (tooling.name.startswith("roc_nightly-") or bool(_RELEASE_TOOLING_DIR.fullmatch(tooling.name)))
    )


def build_runner(command: list[str], *, runner=None, sleep=time.sleep, stdout=None, stderr=None) -> None:
    run = subprocess.run if runner is None else runner
    out = sys.stdout if stdout is None else stdout
    err = sys.stderr if stderr is None else stderr
    total_attempts = len(BUILD_RETRY_DELAYS) + 1
    formatted = format_command(command)

    for attempt in range(1, total_attempts + 1):
        print(f"Building compatibility runner (attempt {attempt}/{total_attempts}): {formatted}",
              file=err, flush=True)
        try:
            completed = run(command, check=True, capture_output=True, text=True)
            returncode = getattr(completed, "returncode", 0)
            if isinstance(returncode, int) and returncode != 0:
                raise subprocess.CalledProcessError(
                    returncode, command,
                    output=getattr(completed, "stdout", None),
                    stderr=getattr(completed, "stderr", None),
                )
        except subprocess.CalledProcessError as error:
            captured_out = _decode(error.stdout)
            captured_err = _decode(error.stderr)
            if captured_out:
                out.write(captured_out)
                out.flush()
            if captured_err:
                err.write(captured_err)
                err.flush()
            if attempt <= len(BUILD_RETRY_DELAYS) and is_package_download_failure(captured_err):
                delay = BUILD_RETRY_DELAYS[attempt - 1]
                print(
                    f"Compatibility runner build attempt {attempt}/{total_attempts} failed with a "
                    f"package download error (exit {error.returncode}); retrying in {delay}s",
                    file=err, flush=True,
                )
                sleep(delay)
                continue
            print(
                f"Compatibility runner build failed on attempt {attempt}/{total_attempts} "
                f"(exit {error.returncode}): {formatted}",
                file=err, flush=True,
            )
            raise
        captured_out = _decode(getattr(completed, "stdout", None))
        captured_err = _decode(getattr(completed, "stderr", None))
        if captured_out:
            out.write(captured_out)
            out.flush()
        if captured_err:
            err.write(captured_err)
            err.flush()
        return


def main(*, runner=None, sleep=time.sleep, stdout=None, stderr=None):
    directory = Path(tempfile.mkdtemp(prefix="roc-compatibility.", dir=os.environ["RUNNER_TEMP"]))
    action = Path(__file__).resolve().parent
    with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as outputs:
        outputs.write(f"directory={directory}\npython={sys.executable}\narchive-helper={action / 'archive.py'}\n")
    compiler = shutil.which("roc")
    if not compiler:
        raise RuntimeError("tooling compiler not on PATH")
    executable = directory / ("runner.exe" if os.name == "nt" else "runner")
    command = [compiler, "build", str(action / "../../scripts/release_compatibility.roc"),
               "--output=" + str(executable)]
    build_runner(command, runner=runner, sleep=sleep, stdout=stdout, stderr=stderr)
    # Move the installation setup-roc-nightly made aside, so no later step
    # running the package's code can resolve `roc` to the tooling compiler.
    tooling = Path(compiler).resolve().parent
    installs = Path(os.environ["RUNNER_TEMP"]).resolve()
    if not is_expected_tooling_dir(tooling, installs):
        raise RuntimeError("unexpected tooling compiler directory")
    shutil.move(str(tooling), directory / "tooling")


if __name__ == "__main__":
    try:
        main()
    except subprocess.CalledProcessError as error:
        sys.exit(error.returncode or 1)
