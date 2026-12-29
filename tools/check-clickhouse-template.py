#!/usr/bin/env python3
"""Verify Phantom-style clones keep ClickHouse runtime state in the instance."""

import os
from pathlib import Path
import shutil
import socket
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parent.parent
TEMPLATE = ROOT / "test/clickhouse/.clickhouse/servers/template"
CLICKHOUSE = shutil.which(os.environ.get("CLICKHOUSE", "clickhouse"))
if CLICKHOUSE is None:
    raise SystemExit("ClickHouse binary not found")


def check_instance(work, name):
    instance = work / name
    # Atomic database metadata uses relative symlinks. Preserve them on cloning.
    shutil.copytree(TEMPLATE, instance, symlinks=True)
    cwd = work / (name + "-cwd")
    cwd.mkdir()
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]

    with (work / (name + ".log")).open("w+") as log:
        server = subprocess.Popen(
            [CLICKHOUSE, "server", f"--config-file={instance}/config.xml", "--",
             f"--path={instance}", f"--tcp_port={port}"],
            cwd=cwd, stdout=log, stderr=log,
            env={**os.environ, "CLICKHOUSE_WATCHDOG_ENABLE": "0"},
        )
        try:
            deadline = time.monotonic() + 15
            while True:
                result = subprocess.run(
                    [CLICKHOUSE, "client", "--host", "127.0.0.1", "--port", str(port),
                     "--password", "clickhouse", "--database", "audit_log",
                     "--query", "SELECT * FROM entries LIMIT 0"],
                    capture_output=True, text=True, timeout=5,
                )
                if result.returncode == 0:
                    break
                if server.poll() is not None or time.monotonic() >= deadline:
                    raise RuntimeError(result.stderr)
                time.sleep(0.1)

            # Each process has its own writable in-memory access storage.
            # The same user can be created independently in both clones.
            subprocess.run(
                [CLICKHOUSE, "client", "--host", "127.0.0.1", "--port", str(port),
                 "--password", "clickhouse", "--query",
                 "CREATE USER instance_path_check IDENTIFIED BY 'instance-test-password'"],
                check=True, capture_output=True, text=True, timeout=5,
            )
            for directory in ("tmp", "user_files", "format_schemas", "preprocessed_configs"):
                if not (instance / directory).is_dir():
                    raise RuntimeError(f"Missing instance runtime directory: {directory}")
        except Exception as error:
            if isinstance(error, subprocess.CalledProcessError):
                print(error.stderr)
            log.flush()
            log.seek(0)
            print(log.read())
            raise
        finally:
            if server.poll() is None:
                server.terminate()
            try:
                server.wait(timeout=15)
            except subprocess.TimeoutExpired:
                server.kill()
                server.wait()
        if list(cwd.iterdir()):
            raise RuntimeError(f"ClickHouse wrote outside the instance: {list(cwd.iterdir())}")
    print(f"Verified isolated ClickHouse instance: {name}")


with tempfile.TemporaryDirectory(prefix=".instance-check-", dir=TEMPLATE.parent) as temp:
    work = Path(temp)
    # Two independent clones also catch accidentally shared access-control paths.
    check_instance(work, "first")
    check_instance(work, "second")
