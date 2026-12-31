#!/usr/bin/env python3
"""build した checkout の絶対 path を、runtime job の checkout を指す symlink として作る・消す。

test は #filePath の絶対 path で fixture を探すため、build と違う path の runner では別名が要る。
sudo は使い捨ての hosted runtime job だけで使う。checkout の root で実行する。
"""

import argparse
from pathlib import Path
import subprocess
import sys
import tempfile


RECORD = Path(".build/ci-runtime/checkout-path.txt")


def sudo(*arguments):
    subprocess.run(["sudo", *arguments], check=True)


def create(workspace, run=sudo):
    checkout = (workspace / RECORD).read_text().strip()
    source = Path(checkout)
    if not source.is_absolute() or source.name != workspace.name or ".." in source.parts:
        raise RuntimeError(f"Invalid build checkout path: {checkout}")
    if source.resolve() != workspace:
        if source.exists() or source.is_symlink():
            raise RuntimeError(f"Build checkout alias already exists: {source}")
        run("mkdir", "-p", str(source.parent))
        run("ln", "-s", str(workspace), str(source))
    if source.resolve() != workspace:
        raise RuntimeError(f"Build checkout alias does not resolve to {workspace}")


def remove(workspace, run=sudo):
    recorded = workspace / RECORD
    if recorded.is_file():
        source = Path(recorded.read_text().strip())
        # この workspace を指す symlink だけを消す。checkout そのものと他の path には触れない。
        if source.is_absolute() and source != workspace and source.is_symlink() and source.resolve() == workspace:
            run("unlink", str(source))


def self_test():
    commands = []

    def run(*arguments):
        # 一時 directory の中だけなので、同じ command を sudo なしで実行する。
        commands.append(arguments[0])
        subprocess.run(arguments, check=True)

    def must_fail(message, workspace):
        before = list(commands)
        try:
            create(workspace, run)
        except RuntimeError as error:
            assert message in str(error), f"unexpected self-test failure: {error}"
            assert commands == before
            return
        raise AssertionError("self-test accepted: " + message)

    with tempfile.TemporaryDirectory() as temporary:
        base = Path(temporary).resolve()
        workspace = base / "run/Repo"
        record = workspace / RECORD
        record.parent.mkdir(parents=True)

        # 記録がなければ(展開前の失敗など)、消すものはない。
        remove(workspace, run)
        assert commands == []

        alias = base / "build/nested/Repo"
        record.write_text(f"{alias}\n")
        create(workspace, run)
        assert commands == ["mkdir", "ln"] and alias.is_symlink() and alias.resolve() == workspace
        create(workspace, run)
        assert commands == ["mkdir", "ln"]
        remove(workspace, run)
        assert commands == ["mkdir", "ln", "unlink"] and not alias.is_symlink() and record.is_file()
        remove(workspace, run)
        assert commands == ["mkdir", "ln", "unlink"]

        # build と同じ path なら別名は作らず、checkout 自体も消さない。
        record.write_text(f"{workspace}\n")
        create(workspace, run)
        remove(workspace, run)
        assert commands == ["mkdir", "ln", "unlink"] and record.is_file()

        # 既にある別の directory・symlink は置き換えず、消しもしない。
        other = base / "other/Repo"
        other.mkdir(parents=True)
        dangling = base / "dangling/Repo"
        dangling.parent.mkdir()
        dangling.symlink_to(base / "missing", target_is_directory=True)
        for existing in (other, dangling):
            record.write_text(f"{existing}\n")
            must_fail("alias already exists", workspace)
            remove(workspace, run)
        assert commands == ["mkdir", "ln", "unlink"] and other.is_dir() and dangling.is_symlink()

        for invalid in ("build/Repo", f"{base}/build/Other", f"{base}/build/../escape/Repo", ""):
            record.write_text(invalid + "\n")
            must_fail("Invalid build checkout path", workspace)
            remove(workspace, run)
        assert commands == ["mkdir", "ln", "unlink"]
    print("checkout alias self-test OK")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--self-test", action="store_true")
    parser.add_argument("mode", choices=("create", "remove"), nargs="?")
    args = parser.parse_args()
    if args.self_test:
        self_test()
    elif args.mode == "create":
        create(Path.cwd().resolve())
    elif args.mode == "remove":
        remove(Path.cwd().resolve())
    else:
        parser.error("create, remove or --self-test is required")


if __name__ == "__main__":
    sys.exit(main())
