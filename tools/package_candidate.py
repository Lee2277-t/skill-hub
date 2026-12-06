"""Build and verify a Skill Hub candidate ZIP from a Git commit on Windows."""

import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import re
import runpy
import subprocess
import sys
import tempfile
import zipfile


REPO = Path(__file__).resolve().parent.parent
ENGINES = ("powershell.exe", "pwsh.exe")
SUITES = {
    "selftest": r"通过\s+(\d+)\s*·\s*失败\s+0",
    "release": r"Passed (\d+) release checks\.",
    "upgrade": r"Passed (\d+) upgrade checks\.",
    "legacy": r"Passed (\d+) legacy checks\.",
}


def git(*args):
    return subprocess.check_output(["git", *args], cwd=REPO)


def decoder(raw):
    try:
        return raw.decode("utf8")
    except UnicodeDecodeError:
        return raw.decode("gb18030", errors="replace")


def verify_engine(engine, extracted, baselines, temp):
    scratch = temp / engine
    scratch.mkdir()
    env = dict(os.environ, TEMP=str(scratch), TMP=str(scratch))
    runs = []
    for suite, pattern in SUITES.items():
        command = [engine, "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", str(extracted / f"tests/{suite}.ps1")]
        if suite in baselines:
            command += ["-PreviousScript", str(baselines[suite])]
        try:
            result = subprocess.run(command, cwd=extracted, env=env, capture_output=True, timeout=600)
        except subprocess.TimeoutExpired as error:
            partial = decoder((error.stdout or b"") + (error.stderr or b""))
            raise RuntimeError(f"{engine} {suite} timed out after {error.timeout} seconds\n{partial[-4000:]}") from error
        output = decoder(result.stdout + result.stderr)
        summary = re.search(pattern, output)
        if result.returncode or not summary:
            raise RuntimeError(f"{engine} {suite} failed (exit {result.returncode})\n{output[-4000:]}")
        count = int(summary.group(1))
        print(f"{engine} {suite}: {count} checks passed", file=sys.stderr, flush=True)
        runs.append({"engine": engine, "suite": suite, "passed": count})
    return runs


def verify_codex_engine(engine, extracted, codex, case_names):
    cases = []
    for name in case_names:
        command = [sys.executable, str(extracted / "tests/codex-loopback.py"),
                   "--codex", str(codex), "--pwsh", engine, "--case", name]
        if name == "release":
            command.append("--split-calls")
        result = subprocess.run(command, cwd=extracted, capture_output=True, timeout=180)
        if result.returncode:
            output = decoder(result.stdout + result.stderr)
            raise RuntimeError(f"{engine} Codex {name} failed (exit {result.returncode})\n{output[-4000:]}")
        evidence = json.loads(result.stdout)
        if not evidence.get("ok") or evidence.get("case") != name:
            raise RuntimeError(f"{engine} Codex {name} did not produce a passing case report.")
        cases.append(evidence)
    print(f"{engine} Codex: {len(cases)} local protocol cases passed", file=sys.stderr, flush=True)
    return {"engine": engine, "cases": cases}


def check_existing_artifacts(output, artifacts):
    for name, content in artifacts.items():
        target = output / name
        if target.exists() and target.read_bytes() != content:
            raise FileExistsError(f"Existing artifact differs: {target}")


def publish_local(output, artifacts):
    output.mkdir(parents=True, exist_ok=True)
    check_existing_artifacts(output, artifacts)
    with tempfile.TemporaryDirectory(prefix=".skill-hub-stage-", dir=output) as directory:
        stage = Path(directory)
        for name, content in artifacts.items():
            target = output / name
            if target.exists() and target.read_bytes() == content:
                continue
            source = stage / name
            source.write_bytes(content)
            try:
                source.rename(target)
            except FileExistsError:
                if target.read_bytes() != content:
                    raise


def package(revision, output, codex=None):
    commit = git("rev-parse", "--verify", "--end-of-options", revision + "^{commit}").decode("ascii").strip()
    source = git("show", f"{commit}:skill-hub.ps1").decode("utf-8-sig")
    match = re.search(r"(?m)^\$script:Version = '([0-9]+\.[0-9]+\.[0-9]+)'$", source)
    if not match:
        raise ValueError("The selected commit has no supported Skill Hub version.")
    label = f"skill-hub-v{match.group(1)}"
    baseline_commits = {
        check: git("show", f"{commit}:tests/{check}-baseline.txt").decode("ascii").strip()
        for check in ("upgrade", "legacy")
    }

    with tempfile.TemporaryDirectory(prefix="skill-hub-package-") as directory:
        temp = Path(directory)
        archive = temp / f"{label}.zip"
        repeat = temp / "repeat.zip"
        for target in (archive, repeat):
            git("archive", "--format=zip", f"--prefix={label}/", "-o", str(target), commit)
        data = archive.read_bytes()
        if data != repeat.read_bytes():
            raise RuntimeError("Repeated archives differ.")
        digest = hashlib.sha256(data).hexdigest()
        artifacts = {
            archive.name: data,
            archive.name + ".sha256": f"{digest}  {archive.name}\n".encode("ascii"),
        }
        check_existing_artifacts(output, artifacts)
        with zipfile.ZipFile(archive) as bundle:
            bundle.extractall(temp)
        extracted = temp / label
        for private in ("skill-hub.config.json", ".demo", ".git"):
            if (extracted / private).exists():
                raise RuntimeError(f"Unexpected private entry in the source archive: {private}")
        if codex:
            harness = extracted / "tests/codex-loopback.py"
            case_names = tuple(runpy.run_path(str(harness)).get("CASES", ())) if harness.is_file() else ()
            if not case_names:
                raise ValueError("--verify-codex requires an archived Codex harness with named cases (v1.22.1 or newer).")

        baselines = {}
        for check, parent in baseline_commits.items():
            previous = temp / f"{check}-skill-hub.ps1"
            previous.write_bytes(git("show", f"{parent}:skill-hub.ps1"))
            baselines[check] = previous
        with ThreadPoolExecutor(max_workers=2) as pool:
            batches = pool.map(lambda engine: verify_engine(engine, extracted, baselines, temp), ENGINES)
            checks = [run for engine_runs in batches for run in engine_runs]
            if codex:
                native = {
                    "commit": commit, "archiveSha256": digest,
                    "clientVersion": decoder(subprocess.check_output([str(codex), "--version"], timeout=20)).strip(),
                    "runs": list(pool.map(lambda engine: verify_codex_engine(engine, extracted, codex, case_names), ENGINES)),
                }
                artifacts["native-codex-verification.json"] = (json.dumps(native, indent=2) + "\n").encode("utf8")
        report = {"commit": commit, "baselines": baseline_commits, "sha256": digest, "tests": checks}
        artifacts["release-verification.json"] = (json.dumps(report, indent=2) + "\n").encode("utf8")
        publish_local(output, artifacts)
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--revision", default="HEAD", help="Git commit or tag to archive")
    parser.add_argument("--output", required=True, type=Path, help="Output directory for this candidate")
    parser.add_argument("--verify-codex", type=Path, metavar="CODEX_EXE",
                        help="Also run the installed Codex CLI against the archived local protocol fixture")
    args = parser.parse_args()
    if os.name != "nt":
        parser.error("Candidate checks need Windows PowerShell and PowerShell 7 on Windows.")
    codex = args.verify_codex.resolve() if args.verify_codex else None
    if codex and (codex.suffix.lower() != ".exe" or not codex.is_file()):
        parser.error("--verify-codex expects the path to an existing native Codex executable.")
    try:
        report = package(args.revision, args.output.resolve(), codex)
    except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as error:
        print(str(error), file=sys.stderr)
        return 1
    print(json.dumps(report, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
