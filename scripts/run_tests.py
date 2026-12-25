#!/usr/bin/env python3
"""一键跑完 scripts/ 下所有 test_*.py 和 test_*.js。

用法：
  python3 scripts/run_tests.py            跑全部
  python3 scripts/run_tests.py live like  只跑文件名含这些词的
  python3 scripts/run_tests.py --chrome   连同要启动本机 Chrome 的一起跑
有失败时退出码为 1。
"""
import argparse
import concurrent.futures
import os
import pathlib
import subprocess
import sys
import time

SCRIPTS = pathlib.Path(__file__).resolve().parent
ROOT = SCRIPTS.parent
NEEDS_CHROME = {"test_chat_appearance.py", "test_message_composer.py"}


def run(path, timeout):
    command = ["node", str(path)] if path.suffix == ".js" else [sys.executable, str(path)]
    env = dict(os.environ, PYTHONDONTWRITEBYTECODE="1")
    started = time.monotonic()
    try:
        done = subprocess.run(command, cwd=ROOT, env=env, stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT, text=True, errors="replace", timeout=timeout)
        code, output = done.returncode, done.stdout
    except subprocess.TimeoutExpired as error:
        output = error.stdout or ""
        if isinstance(output, bytes):
            output = output.decode(errors="replace")
        code, output = -1, output + f"\n超过 {timeout} 秒"
    except OSError as error:
        code, output = -1, str(error)
    return path.name, code, output, time.monotonic() - started


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("words", nargs="*")
    parser.add_argument("--chrome", action="store_true")
    parser.add_argument("--jobs", type=int, default=4)
    parser.add_argument("--timeout", type=int, default=300)
    args = parser.parse_args()

    tests = sorted(p for p in SCRIPTS.iterdir() if p.name.startswith("test_") and p.suffix in (".py", ".js"))
    if args.words:
        tests = [p for p in tests if any(w in p.name for w in args.words)]
    skipped = [] if args.chrome else [p.name for p in tests if p.name in NEEDS_CHROME]
    tests = [p for p in tests if p.name not in skipped]
    if not tests:
        print("没有可跑的测试")
        return 1

    failed = []
    with concurrent.futures.ThreadPoolExecutor(max(1, args.jobs)) as pool:
        for name, code, output, seconds in pool.map(lambda p: run(p, args.timeout), tests):
            print(f"{'通过' if code == 0 else '失败'}  {name}  {seconds:.1f}s", flush=True)
            if code != 0:
                failed.append((name, output))
    for name, output in failed:
        print(f"\n===== {name}\n{output.strip()[-3000:]}")
    print(f"\n共 {len(tests)}：通过 {len(tests) - len(failed)}，失败 {len(failed)}，跳过 {len(skipped)}"
          + (f"（要启动 Chrome：{'、'.join(skipped)}）" if skipped else ""))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
