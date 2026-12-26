"""Run the published quick start or an official Python SDK interop suite."""

import argparse
import http.client
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time


ROOT = Path(__file__).resolve().parent.parent
EXAMPLES = ROOT / "_build" / "default" / "examples"


def free_port():
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        return listener.getsockname()[1]


def wait_for_agent(agent, port):
    deadline = time.monotonic() + 30
    while time.monotonic() < deadline:
        if agent.poll() is not None:
            raise RuntimeError(f"Agent exited with status {agent.returncode}")
        connection = http.client.HTTPConnection("127.0.0.1", port, timeout=1)
        try:
            connection.request("GET", "/.well-known/agent-card.json")
            response = connection.getresponse()
            if response.status == 200:
                return
        except (OSError, http.client.HTTPException):
            pass
        finally:
            connection.close()
        time.sleep(0.5)
    raise RuntimeError("Agent did not become ready")


def check_quick_start():
    result = subprocess.run(
        [str(EXAMPLES / "quick_start.exe")],
        cwd=ROOT,
        capture_output=True,
        text=True,
        check=False,
        timeout=70,
    )
    print(result.stdout, end="")
    if result.returncode != 0 or result.stdout.strip() != "You said: Hello":
        print(result.stderr, file=sys.stderr, end="")
        raise RuntimeError("The quick start did not return the expected answer")


def stop_agent(agent):
    if agent.poll() is not None:
        return
    agent.terminate()
    try:
        agent.wait(timeout=5)
    except subprocess.TimeoutExpired:
        agent.kill()
        agent.wait(timeout=5)


def run(mode):
    if mode == "echo":
        port = 9999
        agent_command = [str(EXAMPLES / "echo_agent.exe")]
        check = check_quick_start
    else:
        port = free_port()
        agent_command = [
            sys.executable,
            str(ROOT / "interop" / f"agent_{mode}.py"),
            str(port),
        ]
        url = f"http://127.0.0.1:{port}"

        def check():
            subprocess.run(
                ["dune", "exec", f"interop/interop_{mode}.exe", "--", url],
                cwd=ROOT,
                check=True,
                timeout=300,
            )

    with tempfile.TemporaryFile() as log:
        agent = subprocess.Popen(
            agent_command, cwd=ROOT, stdout=log, stderr=subprocess.STDOUT
        )
        try:
            wait_for_agent(agent, port)
            check()
        except Exception:
            log.seek(0)
            print(log.read().decode(errors="replace"), file=sys.stderr)
            raise
        finally:
            stop_agent(agent)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=["echo", "v1", "v0_3"])
    run(parser.parse_args().mode)
