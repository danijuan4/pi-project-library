"""Pi project library: the terminal menu. Started by the pi-library command."""
import curses, json, locale, os, subprocess, sys, textwrap, urllib.request

BASE = os.environ.get("PI_LIBRARY_URL", "https://raw.githubusercontent.com/danijuan4/pi-project-library/main")
HOME = os.path.expanduser("~/.local/share/pi-library")

def fetch(name):
    """Download one library file. A failed download leaves the saved copy alone."""
    target = os.path.join(HOME, name)
    try:
        with urllib.request.urlopen(f"{BASE}/{name}", timeout=20) as r: data = r.read()
        if not data: return False
        with open(target + ".new", "wb") as f: f.write(data)
        os.replace(target + ".new", target)
        return True
    except OSError: return False

def installed(p):
    return any(os.path.exists(os.path.expanduser(path)) for path in p["installed"].split(":") if path)

class Menu:
    def __init__(self, projects, online):
        self.projects, self.online, self.at, self.top, self.search = projects, online, 0, 0, ""

    def rows(self):
        """The list as drawn: group headings (strings) and projects."""
        out, group, words = [], None, self.search.lower().split()
        for p in self.projects:
            if not all(w in (p["name"] + " " + p["what"]).lower() for w in words): continue
            if p["group"] != group: group = p["group"]; out.append(group)
            out.append(p)
        return out

    def setup(self, screen):
        self.s = screen
        curses.curs_set(0)
        curses.set_escdelay(50)
        curses.mousemask(curses.BUTTON1_CLICKED | curses.BUTTON1_PRESSED | curses.BUTTON1_RELEASED)
        curses.mouseinterval(0)
        curses.start_color(); curses.use_default_colors()
        many = curses.COLORS >= 256
        curses.init_pair(1, 231 if many else curses.COLOR_WHITE, 125 if many else curses.COLOR_MAGENTA)  # bars
        curses.init_pair(2, 204 if many else curses.COLOR_MAGENTA, -1)  # headings
        curses.init_pair(3, 78 if many else curses.COLOR_GREEN, -1)  # installed
        curses.init_pair(4, 244 if many else -1, -1)  # quiet text
        self.bar, self.head, self.good, self.soft = curses.color_pair(1) | curses.A_BOLD, curses.color_pair(2) | curses.A_BOLD, curses.color_pair(3), curses.color_pair(4)

    def put(self, y, x, text, style=0, width=None):
        rows, cols = self.s.getmaxyx()
        room = min(width if width is not None else cols, cols - x - (1 if y == rows - 1 else 0))
        if 0 <= y < rows and room > 0:
            try: self.s.addstr(y, x, text[:room], style)
            except curses.error: pass  # the window shrank while drawing

    def frame(self, title, keys):
        self.s.erase()
        rows, cols = self.s.getmaxyx()
        self.put(0, 0, " " * cols, self.bar); self.put(0, 2, title, self.bar)
        self.put(rows - 1, 0, " " * cols, self.bar); self.put(rows - 1, 2, keys, self.bar)
        return rows, cols

    def about(self, p, x, y, width, bottom):
        done = installed(p)
        def lines(text, style=0, indent=""):
            nonlocal y
            for line in textwrap.wrap(text, width, subsequent_indent=indent):
                if y < bottom: self.put(y, x, line, style); y += 1
        lines(p["name"], self.head)
        if p["installed"]: lines("● Installed on this Pi" if done else "○ Not installed", self.good if done else self.soft)
        y += 1; lines(p["what"]); y += 1
        lines("You need: " + p["need"] + ".", self.soft); lines("Takes: " + p["time"] + ".", self.soft)
        if p["wires"]:
            y += 1; lines("Wiring", self.head)
            for pin, to, _ in p["wires"]: lines(f"{pin:<8} {to}", 0, " " * 9)
        if p.get("works"):
            y += 1; lines("Which Pi and system:", curses.A_BOLD)
            for where, how in p["works"]: lines(where + ": " + how, self.soft)
        if p["note"]: y += 1; lines(p["note"], self.soft)
        if p["warn"]: y += 1; lines("Careful: " + p["warn"], curses.A_BOLD)
        return y

    def draw(self, fresh=False):
        if fresh: self.s.clear()
        rows, cols = self.frame("Pi project library" + ("" if self.online else "  (offline, saved copy)"),
                                "↑↓ move   Enter open   / search   q quit" if cols_of(self.s) > 44 else "Enter open  / search  q quit")
        items = self.rows(); wide = cols >= 84
        listw = 32 if wide else cols - 2
        if self.search: self.put(1, 2, "Search: " + self.search + "  (Esc clears)", self.soft)
        room = rows - 4
        picks = [i for i, r in enumerate(items) if not isinstance(r, str)]
        self.at = max(0, min(self.at, len(picks) - 1))
        if not picks:
            self.put(3, 2, "Nothing matches."); self.s.refresh(); return None
        line = picks[self.at]
        self.top = max(0, min(self.top, line - 1 if self.at else 0)); self.top = max(self.top, line - room + 1)
        self.lines = {}
        for n, r in enumerate(items[self.top:self.top + room]):
            y = n + 2
            if isinstance(r, str): self.put(y, 2, r, self.head, listw); continue
            index = picks.index(self.top + n); self.lines[y] = index
            mark = "●" if installed(r) else " "
            text = f" {mark} {r['name']}".ljust(listw - 1)
            self.put(y, 1, text, self.bar if index == self.at else 0, listw)
            if mark != " " and index != self.at: self.put(y, 2, mark, self.good)
        p = items[line]
        if wide: self.about(p, listw + 3, 2, min(cols - listw - 6, 70), rows - 2)
        self.s.refresh()
        return p

    def key(self):
        """A key name, or ("tap", row) for a touch or click."""
        try: k = self.s.get_wch()
        except curses.error: return None
        if k == "\x1b":  # Esc, or an arrow key from an app that sends the plain codes
            self.s.timeout(30)
            try: k = {"A": "up", "B": "down", "C": "enter", "D": "back"}.get(self.s.get_wch(), "") if self.s.get_wch() in ("[", "O") else ""
            except curses.error: k = "back"
            finally: self.s.timeout(-1)
            return k
        if k == curses.KEY_MOUSE:
            try: _, _, y, _, kind = curses.getmouse()
            except curses.error: return None
            return ("tap", y) if kind & (curses.BUTTON1_PRESSED | curses.BUTTON1_CLICKED) else None
        return {curses.KEY_UP: "up", curses.KEY_DOWN: "down", curses.KEY_LEFT: "back", curses.KEY_RIGHT: "enter", curses.KEY_ENTER: "enter",
                "\n": "enter", "\r": "enter", "\x1b": "back", curses.KEY_BACKSPACE: "erase", "\x7f": "erase", "\b": "erase"}.get(k, k)

    def choose(self, title, options, p=None, text=""):
        """A list of choices under a project's details or a question. Returns an index, or None for back."""
        at = 0
        self.s.clear()
        while True:
            rows, cols = self.frame(title, "↑↓ move   Enter choose   ← back")
            width, y = min(cols - 4, 70), 2
            bottom = rows - len(options) - 3
            if p: y = min(self.about(p, 2, 2, width, bottom), bottom)
            for line in textwrap.wrap(text, width): self.put(y, 2, line); y += 1
            y += 1
            for i, option in enumerate(options): self.put(y + i, 2, f"  {option}  ".ljust(min(width, 40)), self.bar if i == at else curses.A_BOLD)
            self.s.refresh()
            k = self.key()
            if k == "up": at = max(0, at - 1)
            elif k == "down": at = min(len(options) - 1, at + 1)
            elif k == "enter": return at
            elif k in ("back", "q"): return None
            elif isinstance(k, tuple) and y <= k[1] < y + len(options): return k[1] - y

    def ask(self, title, label, value):
        curses.curs_set(1); self.s.clear()
        try:
            while True:
                _, cols = self.frame(title, "Type, then Enter   Esc cancel")
                y = 2
                for line in textwrap.wrap(label, min(cols - 4, 70)): self.put(y, 2, line); y += 1
                room = min(cols - 6, 50)
                self.put(y + 1, 2, "> " + value[-room:], self.head); self.s.refresh()
                k = self.key()
                if k == "enter": return value.strip()
                if k == "back": return None
                if k == "erase": value = value[:-1]
                elif isinstance(k, str) and len(k) == 1 and k.isprintable(): value += k
        finally: curses.curs_set(0)

    def shell(self, command, pause=True):
        """Leave the menu, run something on the normal screen, then come back."""
        curses.def_prog_mode(); curses.endwin()
        subprocess.run(["clear"])
        try: code = subprocess.run(command).returncode
        except KeyboardInterrupt: code = 130
        if pause:
            print("\nFinished." if code == 0 else "\nIt did not finish. The reason is in the lines above.")
            try: input("Press Enter to go back to the menu. ")
            except (EOFError, KeyboardInterrupt): pass
        curses.reset_prog_mode(); self.s.clear(); curses.flushinp()

    def open(self, p):
        script = os.path.join(HOME, p["id"] + ".sh")
        self.frame(p["name"], "Downloading..."); self.s.refresh()
        fresh = fetch(p["id"] + ".sh")
        if not os.path.exists(script):
            self.choose(p["name"], ["Back"], text="Could not download this installer. Check the Pi's internet connection."); return
        while True:
            done = installed(p)
            options = ["Install again, or change settings" if done else "Install" if p["installed"] else "Run it"]
            if done: options.append("Uninstall")
            options.append("Read the script")
            pick = self.choose("Pi project library" + ("" if fresh else "  (saved copy)"), options, p)
            if pick is None: return
            if options[pick] == "Read the script":
                self.shell(["less", "-P", "Arrow keys to scroll, q to go back", script], pause=False)
            elif options[pick] == "Uninstall":
                if self.choose("Uninstall " + p["name"], ["Keep it", "Uninstall"], text=f"Remove {p['name']} from this Pi? {p['warn'] if p['id'] == 'pi-hole' else ''}") == 1:
                    self.shell(["bash", script, "--uninstall"])
            else:
                answers = []
                for q in p["ask"]:
                    if "choices" in q:
                        i = self.choose(p["name"], q["choices"], text=q["label"]); a = None if i is None else q["choices"][i]
                    else: a = self.ask(p["name"], q["label"], q["default"])
                    if a is None: break
                    answers.append(a)
                else:
                    while answers and not answers[-1]: answers.pop()  # empty means "use the usual setting"
                    self.shell(["bash", script, *answers])

    def run(self, screen):
        self.setup(screen); fresh = True
        while True:
            p, k = self.draw(fresh), self.key()
            fresh = k not in ("up", "down")
            if k == "up": self.at -= 1
            elif k == "down": self.at += 1
            elif k == "enter" and p: self.open(p)
            elif isinstance(k, tuple) and k[1] in getattr(self, "lines", {}):
                self.at = self.lines[k[1]]; p = self.draw(); self.open(p)
            elif k == "/":
                found = self.ask("Search", "Find a project", ""); self.search = found or ""; self.at = 0
            elif k == "back": self.search = ""
            elif k == "q": return

def cols_of(screen): return screen.getmaxyx()[1]

def main():
    locale.setlocale(locale.LC_ALL, "")
    os.makedirs(HOME, exist_ok=True)
    online = fetch("projects.json")
    try:
        with open(os.path.join(HOME, "projects.json")) as f: projects = json.load(f)
    except (OSError, ValueError): sys.exit("Could not download the project list. Check the Pi's internet connection.")
    curses.wrapper(Menu(projects, online).run)

if __name__ == "__main__": main()
