"""Security checks for the agent (v2.4.1, from Corey Klass's report).

1. An outside relay in config.json (the removed relay/ server) is refused:
   load_config falls back to the built-in relay, which has the Allow
   prompt and tokens, and says so in the log.
2. Two pairing requests at once: the Allow/Deny prompt shows the first,
   keeps the second queued (no busy loop freezing the Tk thread), then
   shows the second once the first is answered.

No display needed: the Tk window is stubbed out.

Usage: python -I scripts/test_security.py
"""

import asyncio
import contextlib
import io
import json
import os
import sys
import tempfile
import threading
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "agent"))

passed, failed = 0, 0


def check(name, cond, extra=""):
    global passed, failed
    if cond:
        passed += 1
        print(f"  PASS  {name} {extra}")
    else:
        failed += 1
        print(f"  FAIL  {name} {extra}")


def test_outside_relay_refused():
    import agent
    print("outside relay in config.json")
    with tempfile.TemporaryDirectory() as d:
        path = Path(d) / "config.json"
        old_path = agent.CONFIG_PATH
        agent.CONFIG_PATH = path
        try:
            for relay in ("wss://relay.example.com", "ws://192.168.1.5:8080",
                          "ws://0.0.0.0:8080"):
                path.write_text(json.dumps({"relay": relay, "code": "ABC123",
                                            "device_id": "x", "name": "pc"}))
                out = io.StringIO()
                with contextlib.redirect_stdout(out):
                    cfg = agent.load_config()
                check(f"{relay} -> built-in relay",
                      cfg["relay"] == agent.DEFAULT_RELAY, cfg["relay"])
                check(f"{relay} -> logged", "SECURITY" in out.getvalue())
            # a local relay on another port is kept as it is
            path.write_text(json.dumps({"relay": "ws://127.0.0.1:8090",
                                        "code": "ABC123", "device_id": "x",
                                        "name": "pc"}))
            with contextlib.redirect_stdout(io.StringIO()):
                cfg = agent.load_config()
            check("local relay kept", cfg["relay"] == "ws://127.0.0.1:8090",
                  cfg["relay"])
            os.environ["RELAY_URL"] = "wss://relay.example.com"
            try:
                with contextlib.redirect_stdout(io.StringIO()):
                    cfg = agent.load_config()
            finally:
                del os.environ["RELAY_URL"]
            check("RELAY_URL ignored", cfg["relay"] == "ws://127.0.0.1:8090",
                  cfg["relay"])
        finally:
            agent.CONFIG_PATH = old_path
    check("no outbound relay path left",
          not hasattr(agent.Agent, "_run_outbound"))


class FakeRoot:
    def after(self, ms, fn):
        pass  # the test calls _poll itself, one tick at a time


def test_overlapping_approvals():
    from approval import ApprovalManager
    print("two phones pairing at once")
    loop = asyncio.new_event_loop()
    m = ApprovalManager()
    m._loop = loop
    m._root = FakeRoot()
    shown = []

    def fake_show(desc, fut):
        shown.append(desc)
        m._dialog = object()  # a dialog is now on screen

    m._show = fake_show
    fut_a = loop.create_future()
    fut_b = loop.create_future()
    m._requests.put(("phone A", fut_a))
    m._requests.put(("phone B", fut_b))

    def tick():
        t = threading.Thread(target=m._poll, daemon=True)
        t.start()
        t.join(2)
        return not t.is_alive()

    check("first tick returns", tick())
    check("first tick shows phone A", shown == ["phone A"], str(shown))
    check("tick with a dialog open returns", tick())
    check("phone B waits while A is open", shown == ["phone A"], str(shown))
    check("phone B still queued", m._requests.qsize() == 1,
          f"qsize={m._requests.qsize()}")
    m._dialog = None  # phone A answered
    check("tick after A returns", tick())
    check("then phone B is shown", shown == ["phone A", "phone B"],
          str(shown))

    # a prompt that fails to open denies that phone and keeps polling
    m._dialog = None
    fut_c = loop.create_future()
    m._requests.put(("phone C", fut_c))

    def broken_show(desc, fut):
        raise RuntimeError("no display")

    m._show = broken_show
    with contextlib.redirect_stdout(io.StringIO()):
        check("broken prompt tick returns", tick())
    loop.run_until_complete(asyncio.sleep(0))
    check("broken prompt denies", fut_c.done() and fut_c.result() is False)
    loop.close()


def test_tokens_and_config():
    import agent
    import time as _t
    print("tokens, expiry, config.json permissions")
    with tempfile.TemporaryDirectory() as d:
        path = Path(d) / "config.json"
        old_path = agent.CONFIG_PATH
        agent.CONFIG_PATH = path
        try:
            old = _t.time() - (agent.TOKEN_MAX_IDLE_DAYS + 1) * 86400
            path.write_text(json.dumps({
                "code": "ABC123", "device_id": "x", "name": "pc",
                "approved_tokens": ["legacy", "stale", "fresh"],
                "token_info": {
                    "stale": {"name": "old", "last_seen": old},
                    "fresh": {"name": "new", "last_seen": _t.time()}}}))
            with contextlib.redirect_stdout(io.StringIO()):
                cfg = agent.load_config()
            check("legacy token kept, given info",
                  "legacy" in cfg["approved_tokens"]
                  and "legacy" in cfg["token_info"])
            check("token unseen 90+ days expired",
                  "stale" not in cfg["approved_tokens"])
            check("valid token accepted", agent.token_valid(cfg, "fresh"))
            check("unknown token refused", not agent.token_valid(cfg, "nope"))
            check("empty token refused", not agent.token_valid(cfg, ""))
            if os.name == "posix":
                mode = path.stat().st_mode & 0o777
                check("config.json is 0600", mode == 0o600, oct(mode))
            a = agent.Agent.__new__(agent.Agent)
            a.cfg, a.embedded = cfg, None
            with contextlib.redirect_stdout(io.StringIO()):
                t = a.token_issue("Pixel", "192.168.1.9")
            ids = {ph["id"]: ph for ph in a.tokens_list()}
            tid = agent._token_id(t)
            check("issued token listed with name and ip",
                  ids.get(tid, {}).get("name") == "Pixel"
                  and ids[tid]["ip"] == "192.168.1.9")
            check("list shows no secrets",
                  t not in json.dumps(a.tokens_list()))
            with contextlib.redirect_stdout(io.StringIO()):
                ok = asyncio.run(a.token_revoke(tid))
            check("revoke removes the token",
                  ok and not agent.token_valid(a.cfg, t))
            saved = json.loads(path.read_text())
            check("revoke is saved", t not in saved["approved_tokens"])
        finally:
            agent.CONFIG_PATH = old_path


def test_prompt_limits():
    import agent
    print("pairing prompt limits")
    r = agent.EmbeddedRelay.__new__(agent.EmbeddedRelay)
    r._prompting, r._denied_until = set(), {}
    check("first request gets a prompt", r._prompt_refusal("10.0.0.5") is None)
    r._prompting.add("10.0.0.5")
    check("second request from the same device refused",
          r._prompt_refusal("10.0.0.5") is not None)
    r._prompting.update({"10.0.0.6", "10.0.0.7"})
    check("a 4th device waits", r._prompt_refusal("10.0.0.8") is not None)
    r._prompting.clear()
    import time as _t
    r._denied_until["10.0.0.9"] = _t.monotonic() + 60
    check("no new prompt right after a Deny",
          r._prompt_refusal("10.0.0.9") is not None)
    from remote_access import is_lan_address
    check("100.64/10 (overlay VPN) isn't the home network",
          not is_lan_address("100.100.1.2"))
    check("192.168.x is the home network", is_lan_address("192.168.1.2"))


def test_upnp_filter():
    import socket
    import threading as th
    import remote_access
    print("UPnP: only the answering device's own description")
    srv = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    fetched = []
    orig = remote_access.urllib.request.urlopen

    def fake_urlopen(url, *a, **k):
        fetched.append(url)
        raise OSError("not fetched in the test")

    remote_access.urllib.request.urlopen = fake_urlopen
    # Answer the M-SEARCH ourselves: a LOCATION on another host.
    def answer(sock):
        try:
            data, addr = sock.recvfrom(4096)
            sock.sendto(b"HTTP/1.1 200 OK\r\nLOCATION: "
                        b"http://203.0.113.9/desc.xml\r\n\r\n", addr)
        except OSError:
            pass
    try:
        srv.bind(("127.0.0.1", 0))
        port = srv.getsockname()[1]
        orig_sendto = socket.socket.sendto
        def redirect(self, data, addr):
            if addr == ("239.255.255.250", 1900):
                addr = ("127.0.0.1", port)
            return orig_sendto(self, data, addr)
        socket.socket.sendto = redirect
        t = th.Thread(target=answer, args=(srv,), daemon=True)
        t.start()
        try:
            remote_access.discover_igd("127.0.0.1", timeout=1.0)
        except Exception:
            pass
        finally:
            socket.socket.sendto = orig_sendto
        check("LOCATION on another host not fetched", fetched == [],
              str(fetched))
    finally:
        remote_access.urllib.request.urlopen = orig
        srv.close()


def test_send_to_phone():
    import agent
    print("send to phone: the right-click request reaches one phone")
    with tempfile.TemporaryDirectory() as d:
        old_path, old_notify = agent.CONFIG_PATH, agent.pc_notify
        agent.CONFIG_PATH = Path(d) / "config.json"
        notes = []
        agent.pc_notify = lambda title, text: notes.append(title)
        try:
            f = Path(d) / "photo.jpg"
            f.write_bytes(b"x" * 10)
            folder = Path(d) / "album"
            folder.mkdir()
            (folder / "a.txt").write_text("a")
            # Agent not running: nothing picks the request up.
            check("no agent: refused", agent.send_cli([str(f)], wait_s=0.5)
                  is None and notes[-1] == "Rem isn't running")
            check("no agent: request withdrawn",
                  not list(agent.outbox_dir().glob("req-*")))
            if os.name == "posix":
                mode = agent.outbox_dir().stat().st_mode & 0o777
                check("outbox is 0700", mode == 0o700, oct(mode))

            a = agent.Agent.__new__(agent.Agent)
            a.cfg = {"token_info": {}}
            a.embedded = None
            a._outbox, a._last_client = [], None
            a.known_clients = set()
            got = []

            async def send_to(cid, obj):
                got.append((cid, obj))
            a.send_to = send_to

            async def run():
                task = asyncio.create_task(a.outbox_watcher())
                st = await asyncio.to_thread(
                    agent.send_cli, [str(f), str(folder)], 3.0)
                check("no phone: waits", st == {"state": "waiting"}, str(st))
                a.known_clients = {"c1", "c2"}
                a._last_client = "c2"
                await asyncio.sleep(1.5)
                check("delivered once the phone connects",
                      len(got) == 1 and got[0][0] == "c2", str(got))
                st = await asyncio.to_thread(agent.send_cli, [str(f)], 3.0)
                check("phone connected: sent at once",
                      st and st.get("state") == "sent", str(st))
                task.cancel()
            asyncio.run(run())
            files = got[0][1]["data"]["files"]
            check("event is files.incoming",
                  got[0][1]["event"] == "files.incoming")
            check("file listed with its size",
                  files[0]["name"] == "photo.jpg" and files[0]["size"] == 10)
            check("folder sent as a zip", files[1]["name"] == "album.zip"
                  and Path(files[1]["path"]).exists())
        finally:
            agent.CONFIG_PATH, agent.pc_notify = old_path, old_notify


if __name__ == "__main__":
    test_outside_relay_refused()
    test_overlapping_approvals()
    test_tokens_and_config()
    test_prompt_limits()
    test_upnp_filter()
    test_send_to_phone()
    print(f"\n{passed} passed, {failed} failed")
    sys.exit(1 if failed else 0)
