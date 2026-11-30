"""Offline round trip through the installed engine and its session bus."""

import json
import os
import signal
import socket
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from gi.repository import Gio, GLib
from shani_chronoa.config import ChronoaConfig
from shani_chronoa.tui.agent import BUS_NAME, AgentClient

REPLY = "Chronoa integration reply."
BLOCKING_PROMPT = "Please respond to the cancellation probe."
request_waiting = threading.Event()
release_request = threading.Event()


class Model(BaseHTTPRequestHandler):
    def send_json(self, value):
        body = json.dumps(value).encode() + b"\n"
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        try:
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def do_GET(self):
        self.send_json({"version": "0.35.0", "models": []})

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        messages = request.get("messages", [])
        if messages and messages[-1].get("content") == BLOCKING_PROMPT:
            request_waiting.set()
            release_request.wait(20)
        self.send_json({"message": {"role": "assistant", "content": REPLY}, "done": True})


def wait_for(client, predicate, message, seconds=15):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if predicate():
            return
        client.tick()
    raise RuntimeError(message)


def finish(client, turn):
    events = []

    def done():
        events.extend(event for event in client.drain() if event.get("turn") == turn)
        return any(event["event"] == "done" for event in events)

    wait_for(client, done, f"turn {turn} did not finish")
    return events


def assert_reply(client):
    events = finish(client, client.turn("Please give the integration fixture reply."))
    reply = "".join(event.get("text", "") for event in events if event["event"] == "reply")
    if reply != REPLY:
        raise RuntimeError(f"expected {REPLY!r}, got {reply!r}; events={events!r}")


def owner_pid(client):
    reply = client.connect().call_sync(
        "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus",
        "GetConnectionUnixProcessID", GLib.Variant("(s)", (BUS_NAME,)),
        GLib.VariantType("(u)"), Gio.DBusCallFlags.NONE, 3000, None,
    )
    return reply.unpack()[0]


def check_shell_bridge(client, bridge_command):
    path = os.path.join(os.environ["XDG_RUNTIME_DIR"], "shani-testbed-chronoa.sock")
    with subprocess.Popen(bridge_command, env=dict(os.environ, SHANI_CHRONOA_SOCK=path)) as process:
        try:
            wait_for(client, lambda: os.path.exists(path), "Shell bridge socket did not appear")
            with socket.socket(socket.AF_UNIX) as sock:
                sock.settimeout(15)
                sock.connect(path)

                def send(**message):
                    sock.sendall((json.dumps(message) + "\n").encode())

                def until(reader, match):
                    events = []
                    for line in reader:
                        event = json.loads(line)
                        events.append(event)
                        if match(event):
                            return events
                        if event.get("type") == "error":
                            raise RuntimeError(f"Shell bridge error: {event}")
                    raise RuntimeError("Shell bridge disconnected")

                with sock.makefile() as reader:
                    send(op="ask", text="Disabled example", enabled=False)
                    until(reader, lambda event: event.get("type") == "error")
                    if client.available():
                        raise RuntimeError("Shell activated the disabled engine")
                    print("RESULT chronoa-shell-respects-disabled PASS")

                    def ask_and_check_reply():
                        send(op="ask", text="Please give the integration fixture reply.", enabled=True)
                        events = until(reader, lambda event: event.get("event") == "done")
                        reply = "".join(event.get("text", "") for event in events if event.get("event") == "reply")
                        if reply != REPLY:
                            raise RuntimeError(f"Shell bridge reply was {reply!r}")

                    ask_and_check_reply()
                    print("RESULT chronoa-shell-cold-reply PASS")

                    def blocked_turn():
                        request_waiting.clear()
                        release_request.clear()
                        send(op="ask", text=BLOCKING_PROMPT, enabled=True)
                        turn = until(reader, lambda event: event.get("type") == "turn")[-1]["id"]
                        wait_for(client, request_waiting.is_set, "Shell turn never reached the fixture")
                        return turn

                    turn = blocked_turn()
                    send(op="cancel", id=turn)
                    events = until(reader, lambda event: event.get("event") == "done")
                    if any(event.get("event") == "reply" for event in events):
                        raise RuntimeError("Shell's cancelled turn delivered a reply")
                    release_request.set()
                    print("RESULT chronoa-shell-cancel PASS")

                    # The engine dies before it can send a final event.
                    turn = blocked_turn()
                    os.kill(owner_pid(client), signal.SIGKILL)
                    until(reader, lambda event: event.get("type") == "interrupted" and event.get("id") == turn)
                    release_request.set()
                    ask_and_check_reply()
                    print("RESULT chronoa-shell-recovers-after-engine-exit PASS")
        finally:
            process.terminate()
            process.wait(timeout=5)


def main():
    with ThreadingHTTPServer(("127.0.0.1", 0), Model) as model:
        threading.Thread(target=model.serve_forever, daemon=True).start()
        config = ChronoaConfig()
        config.set("ollama-host", f"http://127.0.0.1:{model.server_port}")
        config.set("model", "chronoa-integration")
        config.set("privacy-mode", "true")

        client = AgentClient()
        try:
            if client.available():
                raise RuntimeError("the isolated session already has a Chronoa owner")
            client.ensure_started()
            assert_reply(client)
            print("RESULT chronoa-cold-activation-and-reply PASS")

            turn = client.turn(BLOCKING_PROMPT)
            wait_for(client, request_waiting.is_set, "the cancellable turn never reached the fixture")
            if client.cancel("unknown-turn") or not client.cancel(turn):
                raise RuntimeError("Cancel accepted an unknown turn or rejected the active one")
            events = finish(client, turn)
            if any(event["event"] == "reply" for event in events):
                raise RuntimeError("the cancelled turn delivered a reply")
            release_request.set()
            assert_reply(client)
            print("RESULT chronoa-cancel-and-next-turn PASS")

            os.kill(owner_pid(client), signal.SIGTERM)
            wait_for(client, lambda: not client.available(), "the engine did not release its bus name")
            client.ensure_started()
            assert_reply(client)
            print("RESULT chronoa-reactivation-after-stop PASS")

            if len(sys.argv) > 1:
                os.kill(owner_pid(client), signal.SIGTERM)
                wait_for(client, lambda: not client.available(), "the engine did not release its bus name")
                check_shell_bridge(client, sys.argv[1:])
        finally:
            release_request.set()
            if client.available():
                os.kill(owner_pid(client), signal.SIGTERM)
                wait_for(client, lambda: not client.available(), "engine cleanup timed out")
            client.close()
            model.shutdown()


if __name__ == "__main__":
    main()
