#!/usr/bin/env python3
"""Check CLI initialization contracts without sending a prompt or starting inference."""
import argparse
import json
import os
import selectors
import shutil
import signal
import subprocess
import time


class ProbeFailure(Exception):
    pass


def probe(provider, executable, timeout=20):
    arguments = ["app-server"] if provider == "codex" else [
        "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
        "--strict-mcp-config", "--mcp-config", '{"mcpServers":{}}',
        "--no-session-persistence", "--settings", '{"disableAllHooks":true}', "--tools", "",
    ]
    environment = {key: value for key, value in os.environ.items()
                   if not key.startswith(("OTTO_", "MUSE_", "CLAUDECODE", "CLAUDE_CODE_ENTRYPOINT"))}
    with subprocess.Popen([executable, *arguments], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL, env=environment, start_new_session=True) as process:
        selector = selectors.DefaultSelector()
        selector.register(process.stdout, selectors.EVENT_READ)
        deadline = time.monotonic() + timeout
        pending = bytearray()
        total = 0

        def send(message):
            try:
                process.stdin.write(json.dumps(message).encode() + b"\n")
                process.stdin.flush()
            except BrokenPipeError as error:
                raise ProbeFailure("CLI exited before initialization completed") from error

        def response(identifier):
            nonlocal total
            while time.monotonic() < deadline:
                while b"\n" in pending:
                    line, _, rest = pending.partition(b"\n")
                    pending[:] = rest
                    try:
                        message = json.loads(line)
                    except (ValueError, UnicodeDecodeError):
                        continue
                    if not isinstance(message, dict):
                        continue
                    if provider == "codex" and message.get("id") == identifier:
                        return message
                    body = message.get("response")
                    if (provider == "claude" and message.get("type") == "control_response"
                            and isinstance(body, dict) and body.get("request_id") == identifier):
                        return body
                if not selector.select(min(0.1, max(0, deadline - time.monotonic()))):
                    continue
                data = os.read(process.stdout.fileno(), 8192)
                if not data:
                    raise ProbeFailure("CLI closed its output before initialization completed")
                total += len(data)
                if total > 1024 * 1024:
                    raise ProbeFailure("CLI initialization exceeded the output budget")
                pending.extend(data)
            raise ProbeFailure("CLI initialization timed out")

        try:
            if provider == "codex":
                send({"id": 1, "method": "initialize", "params": {
                    "clientInfo": {"name": "otto_protocol_canary", "version": "1"}}})
                result = response(1)
                if result.get("error") is not None or not isinstance(result.get("result"), dict):
                    raise ProbeFailure("Codex initialize response no longer matches Otto's contract")
                send({"method": "initialized"})
                send({"id": 2, "method": "account/read", "params": {"refreshToken": False}})
                result = response(2)
                if result.get("error") is not None or not isinstance(result.get("result"), dict):
                    raise ProbeFailure("Codex account/read response no longer matches Otto's contract")
                send({"id": 3, "method": "model/list", "params": {"limit": 100}})
                result = response(3)
                body = result.get("result")
                if result.get("error") is not None or not isinstance(body, dict) or not isinstance(body.get("data"), list):
                    raise ProbeFailure("Codex model/list response no longer matches Otto's contract")
            else:
                send({"type": "control_request", "request_id": "otto-canary",
                      "request": {"subtype": "initialize"}})
                result = response("otto-canary")
                body = result.get("response")
                if result.get("subtype") != "success" or not isinstance(body, dict) or not isinstance(body.get("models"), list):
                    raise ProbeFailure("Claude initialize response no longer matches Otto's contract")
        finally:
            selector.close()
            try:
                os.killpg(process.pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
            try:
                process.wait(timeout=2)
            except subprocess.TimeoutExpired:
                pass
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            process.wait(timeout=2)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--codex", default="codex")
    parser.add_argument("--claude", default="claude")
    arguments = parser.parse_args()
    failures = []
    for provider, command in (("codex", arguments.codex), ("claude", arguments.claude)):
        executable = shutil.which(command)
        if executable is None:
            failures.append(f"{provider}: CLI not installed")
            continue
        try:
            probe(provider, executable)
            print(f"PASS {provider}: initialization contract (no inference)")
        except (ProbeFailure, OSError, subprocess.SubprocessError) as error:
            failures.append(f"{provider}: {type(error).__name__}: {error}" if isinstance(error, ProbeFailure)
                            else f"{provider}: CLI could not start or stop cleanly")
    for failure in failures:
        print(f"FAIL {failure}")
    return bool(failures)


if __name__ == "__main__":
    raise SystemExit(main())
