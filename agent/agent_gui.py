"""Rem Agent: the normal-user way to run the agent.

Double-click the exe (or `python agent_gui.py`): a small window says how
to pair: in the Rem phone app, Find my PC and tap this PC's name (or Enter
IP manually with the address shown), then Allow here. No terminal, no
Python install needed when frozen with PyInstaller.

Build the exe:
    pyinstaller --noconsole --onefile --name Rem-Agent --icon sudo.ico agent_gui.py
"""

import asyncio
import os
import subprocess
import sys
import threading
import tkinter as tk
from pathlib import Path

# PyInstaller --noconsole leaves stdout/stderr as None; agent.py prints.
if sys.stdout is None:
    sys.stdout = sys.stderr = open(os.devnull, "w", encoding="utf-8")

sys.path.insert(0, str(Path(__file__).resolve().parent))

from urllib.parse import urlparse  # noqa: E402

from agent import Agent, ensure_single_instance, lan_ip, load_config  # noqa: E402

BG = "#17141f"
FG = "#f3f4f6"
MUTED = "#9ca3af"
ACCENT = "#4f5bd5"
ACCENT_TEXT = "#5eead4"  # the PC name to look for

STARTUP_DIR = (
    Path(os.environ.get("APPDATA", ""))
    / r"Microsoft\Windows\Start Menu\Programs\Startup"
)
STARTUP_LINK = STARTUP_DIR / "Rem-Agent.lnk"
LEGACY_LINK = STARTUP_DIR / "Sudo-Agent.lnk"   # from before the rename to Rem


def startup_enabled():
    if LEGACY_LINK.exists():
        # Was on before the rename: keep it on, under the new name.
        LEGACY_LINK.unlink(missing_ok=True)
        set_startup(True)
    return STARTUP_LINK.exists()


def set_startup(enabled):
    """Add/remove a Start-with-Windows shortcut to this exe."""
    if enabled:
        STARTUP_DIR.mkdir(parents=True, exist_ok=True)
        ps = (
            "$s=(New-Object -ComObject WScript.Shell)"
            f".CreateShortcut('{STARTUP_LINK}');"
            f"$s.TargetPath='{sys.executable}';"
            "$s.Save()"
        )
        subprocess.run(
            ["powershell", "-NoProfile", "-Command", ps],
            check=False, capture_output=True,
            creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
        )
    else:
        STARTUP_LINK.unlink(missing_ok=True)


class AgentGui:
    def __init__(self, root):
        self.root = root
        self.cfg = load_config()

        root.title("Rem")
        root.configure(bg=BG)
        root.resizable(False, False)

        tk.Label(root, text="Rem", bg=BG, fg=FG,
                 font=("Segoe UI", 20, "bold")).pack(pady=(18, 2))
        tk.Label(root, text="Pair your phone with this PC",
                 bg=BG, fg=MUTED, font=("Segoe UI", 10)).pack()

        steps = tk.Frame(root, bg=BG, padx=24)
        steps.pack(pady=(14, 0), fill="x")

        def step(text, **kw):
            tk.Label(steps, text=text, bg=BG, fg=kw.get("fg", FG),
                     font=kw.get("font", ("Segoe UI", 10)), justify="left",
                     anchor="w", wraplength=280).pack(fill="x", pady=(0, 4))

        step("1. Put the phone on the same Wi-Fi as this PC.")
        step("2. Open the Rem app and tap Find my PC, then tap:")
        step(self.cfg["name"], fg=ACCENT_TEXT,
             font=("Segoe UI", 15, "bold"))
        step("3. Click Allow when this PC asks.")
        step("Not in the list? Tap Enter IP manually and type:",
             fg=MUTED)

        self.address = tk.Entry(steps, justify="center",
                                font=("Consolas", 14), fg=FG, bg=BG, bd=0,
                                readonlybackground=BG, insertbackground=FG,
                                highlightthickness=1,
                                highlightbackground="#3f3f46",
                                highlightcolor="#3f3f46")
        self.address.pack(fill="x", pady=(2, 0), ipady=3)
        self._port = urlparse(self.cfg["relay"]).port or 8080
        self._refresh_address()

        self.status = tk.Label(root, text="Connecting…", bg=BG, fg=MUTED,
                               font=("Segoe UI", 10))
        self.status.pack(pady=(10, 2))

        self.startup_var = tk.BooleanVar(value=startup_enabled())
        tk.Checkbutton(
            root, text="Start with Windows", variable=self.startup_var,
            command=self._toggle_startup, bg=BG, fg=MUTED,
            selectcolor=BG, activebackground=BG, activeforeground=FG,
        ).pack()

        tk.Button(root, text="Quit", command=root.destroy, bg=ACCENT, fg=FG,
                  relief="flat", padx=24, pady=4).pack(pady=14)

        self.agent = Agent(self.cfg)
        self.agent.on_status = self._set_status
        threading.Thread(target=self._run_agent, daemon=True).start()

    def _refresh_address(self):
        """The LAN address for Enter IP manually; it can change (DHCP,
        another Wi-Fi), so it is re-read every 10 s."""
        text = f"{lan_ip()}:{self._port}"
        if self.address.get() != text:
            self.address.configure(state="normal")
            self.address.delete(0, "end")
            self.address.insert(0, text)
            self.address.configure(state="readonly")
        self.root.after(10_000, self._refresh_address)

    def _set_status(self, text):
        # Called from the agent thread — hop to the UI thread.
        self.root.after(0, lambda: self.status.configure(text=text))

    def _toggle_startup(self):
        try:
            set_startup(self.startup_var.get())
        except Exception as e:
            self._set_status(f"Startup toggle failed: {e}")

    def _run_agent(self):
        asyncio.run(self.agent.run())


def main():
    if not ensure_single_instance():
        # Another agent (service or GUI) is already running — nothing to do.
        return
    # The GUI agent means the user is sitting at this PC already — approval
    # prompts are unnecessary here (and a second Tk interpreter would
    # conflict with this window).
    cfg = load_config()
    cfg["require_approval"] = False
    root = tk.Tk()
    # bundled app icon (works both frozen and from source)
    ico = Path(getattr(sys, "_MEIPASS", Path(__file__).resolve().parent)) \
        / "sudo.ico"
    if ico.exists():
        root.iconbitmap(str(ico))
    AgentGui(root)
    root.mainloop()


if __name__ == "__main__":
    main()
