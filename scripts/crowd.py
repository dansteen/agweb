#!/usr/bin/python3
"""Several agents at work at once, for a person to try interacting with: a few workspaces, 5 to 10 tabs each, every
one acting in its tabs until the time is up. Run it as often as you like; it closes only the workspaces it opened.

It can't touch an account: every workspace has a fresh profile (no logins, kept in memory only), clicks and typing go
only to a practice page served from this Mac, and public pages are only read and scrolled.

It drives the agweb you use (AGWEB_CLI, else /Applications, else this checkout's); with AGWEB_ROOT set, that instance.
Exits with 1 if an agent's own work went wrong: its text was garbled, or it landed in another tab.
"""
import argparse, json, os, random, re, subprocess, sys, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

NAMES = ["research", "invoices", "travel", "support", "metrics", "recipes", "hiring", "garden"]
PUBLIC = ["https://example.com/", "https://en.wikipedia.org/wiki/Honey_bee", "https://en.wikipedia.org/wiki/Lighthouse",
          "https://developer.mozilla.org/en-US/docs/Web/HTML", "https://www.rfc-editor.org/rfc/rfc2324",
          "https://www.gutenberg.org/"]
WORDS = "amber birch cedar delta ember fjord grove harbor island juniper kettle lantern meadow north olive pebble".split()

PAGE = """<!doctype html><meta charset=utf-8><title>%(id)s</title>
<style>
body{font:16px -apple-system,sans-serif;margin:0;background:hsl(%(hue)d 60%% 95%%)}
header{position:sticky;top:0;padding:14px 24px;background:hsl(%(hue)d 55%% 38%%);color:#fff;font-size:26px}
main{display:grid;grid-template-columns:1fr 1fr;gap:24px;padding:24px}
section{background:#fff;border-radius:10px;padding:18px}
input,textarea{font:inherit;width:100%%;box-sizing:border-box;padding:8px}button{font:inherit;padding:8px 16px}
li{padding:14px 0;border-bottom:1px solid #ddd}
</style>
<header>%(id)s <small id=clock></small></header>
<main>
<section><h2>The agent's side</h2><p><button id=agent>Agent clicks</button> <b id=agentCount>0</b></p>
<p><label><input type=checkbox id=check style="width:auto"> Agent checks</label></p>
<input id=typed placeholder="The agent types here"></section>
<section><h2>Your side</h2><p><button id=you>Click me</button> <b id=youCount>0</b></p>
<textarea id=yours rows=3 placeholder="Type here while the agent works"></textarea></section>
</main>
<ol id=list style="margin:0 48px"></ol>
<script>
for (let i = 1; i <= 60; i++) list.append(Object.assign(document.createElement('li'), {textContent: 'Row ' + i}))
agent.onclick = () => agentCount.textContent++
you.onclick = () => youCount.textContent++
setInterval(() => clock.textContent = new Date().toLocaleTimeString(), 1000)
</script>"""
STATE = ("() => JSON.stringify({id: document.title, typed: typed.value, clicks: +agentCount.textContent, "
         "you: +youCount.textContent, yours: yours.value})")


class Pages(BaseHTTPRequestHandler):
    def do_GET(self):
        name = parse_qs(urlparse(self.path).query).get("tab", [""])[0]
        if not re.fullmatch(r"[\w-]+", name):
            return self.send_error(404)
        body = (PAGE % {"id": name, "hue": sum(map(ord, name)) * 47 % 360}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/html")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


def find_cli():
    here = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    for path in [os.environ.get("AGWEB_CLI"), "/Applications/Agweb.app/Contents/Helpers/agweb", here + "/bin/agweb"]:
        if path and os.access(path, os.X_OK):
            return path
    sys.exit("no agweb found: make install, or set AGWEB_CLI")


# A profile or workspace from the caller's environment must not leak in: it could carry logins.
ENV = {k: v for k, v in os.environ.items() if k not in ("AGWEB_PROFILE", "AGWEB_WORKSPACE")}
stop = threading.Event()
printing = threading.Lock()


class Failed(Exception):
    pass


class Agent(threading.Thread):
    def __init__(self, cli, name, tabs, base, options, seed):
        super().__init__(daemon=True)
        self.cli, self.name_, self.options, self.random = cli, name, options, random.Random(seed)
        # Which tab an agent means is told by its address, so tabs the person closes or adds don't confuse it.
        public = [] if options.offline else self.random.sample(PUBLIC, min(max(1, tabs // 4), len(PUBLIC)))
        self.urls = ["%s/?tab=%s-%d" % (base, name, i + 1) for i in range(tabs - len(public))] + public
        self.base, self.actions, self.problems, self.notes, self.opened = base, 0, [], [], False
        self.expected = {}   # practice tab -> what the agent last typed there
        self.state = {}      # practice tab -> its last state
        self.asked = False

    def say(self, text):
        with printing:
            print("%s  %-18s %s" % (time.strftime("%H:%M:%S"), self.name_, text), flush=True)

    def run_cli(self, *args, timeout=60):
        try:
            done = subprocess.run([self.cli, "-w", self.name_, *args], env=ENV, stdout=subprocess.PIPE,
                                  stderr=subprocess.STDOUT, text=True, timeout=timeout, start_new_session=True)
        except subprocess.TimeoutExpired:
            raise Failed("%s took over %d s" % (args[0], timeout))
        if done.returncode:
            raise Failed("%s: %s" % (args[0], (done.stdout.strip().splitlines() or ["failed"])[0]))
        return done.stdout

    def tabs(self):
        """url -> index of the tabs still open."""
        found = {}
        for index, url in re.findall(r"^\s*- (\d+): .*\]\((\S+)\)", self.run_cli("tab-list"), re.M):
            found.setdefault(url, int(index))
        return found

    def run(self):
        try:
            self.opened = True
            self.say("opens %d tabs" % len(self.urls))
            self.run_cli("open", self.urls[0])
            for url in self.urls[1:]:
                if stop.is_set():
                    return
                try:
                    self.run_cli("tab-new", url)
                except Failed as error:
                    self.notes.append("%s (%s)" % (error, url))
        except Failed as error:
            self.problems.append(str(error))
            return
        # Every tab gets a turn, in a new order each round.
        while not stop.is_set():
            order = self.urls[:]
            self.random.shuffle(order)
            for url in order:
                if stop.is_set():
                    return
                try:
                    if not self.turn(url):
                        self.say("has no tabs left; done")
                        return
                except Failed as error:
                    # The person may have closed or moved the tab under the agent: worth reading, not a failed test.
                    self.notes.append(str(error))
                    self.say("! " + str(error))
                stop.wait(self.random.uniform(0.3, 2))

    def turn(self, url):
        try:
            tabs = self.tabs()
        except Failed:
            return False
        if not tabs:
            return False
        # A public address may have been redirected; then its tab goes unvisited.
        if url not in tabs:
            return True
        self.run_cli("tab-select", str(tabs[url]))
        if url.startswith(self.base):
            self.practice(url)
        else:
            what = self.random.choice([("text",), ("snapshot",), ("mousewheel", "0", "600"), ("mousewheel", "0", "-300")])
            self.say("%s: %s" % (urlparse(url).netloc, " ".join(what)))
            self.run_cli(*what)
        self.actions += 1
        return True

    def practice(self, url):
        tab = parse_qs(urlparse(url).query)["tab"][0]
        if self.options.ask and not self.asked and self.actions > 3:
            self.asked = True
            self.say("%s: asks you to press Done (60 s)" % tab)
            try:
                self.run_cli("ask", "Practice: press Done", "--timeout=60000", timeout=75)
                self.say("got your answer")
            except Failed:
                self.say("got no answer; carries on")
            return
        action = self.random.choice(["fill", "type", "click", "click", "check", "scroll", "hover", "snapshot"])
        self.say("%s: %s" % (tab, action))
        clicks = self.read(tab)["clicks"]
        if action in ("fill", "type"):
            text = " ".join(self.random.sample(WORDS, 3))
            if action == "fill":
                self.run_cli("fill", "#typed", text)
            else:
                self.run_cli("fill", "#typed", "")
                self.run_cli("click", "#typed")
                self.run_cli("type", text)
            self.expected[tab] = text
        elif action == "click":
            self.run_cli("click", "#agent")
        elif action == "check":
            self.run_cli("click", "#check")
        elif action == "scroll":
            self.run_cli("mousewheel", "0", str(self.random.choice([-500, 400, 900])))
        elif action == "hover":
            self.run_cli("hover", "#you")
        else:
            self.run_cli("snapshot")
        state = self.read(tab)
        if tab in self.expected and state["typed"] != self.expected[tab]:
            self.problem("%s: typed %r but the field has %r" % (tab, self.expected.pop(tab), state["typed"]))
        if action == "click" and state["clicks"] <= clicks:
            self.problem("%s: the click did not land" % tab)

    def problem(self, text):
        self.problems.append(text)
        self.say("PROBLEM " + text)

    def read(self, tab):
        out = self.run_cli("--raw", "eval", STATE)
        try:
            state = json.loads(out)
            state = json.loads(state) if isinstance(state, str) else state
        except ValueError:
            raise Failed("%s: unreadable page state %r" % (tab, out[:80]))
        if state["id"] != tab:
            self.problem("acted in %s instead of %s" % (state["id"], tab))
            raise Failed("wrong tab")
        self.state[tab] = state
        return state

    def finish(self):
        """What the person did in every practice tab still open, then the workspace closes."""
        if not self.opened:
            return
        try:
            for url, index in self.tabs().items():
                if url.startswith(self.base):
                    self.run_cli("tab-select", str(index))
                    self.read(parse_qs(urlparse(url).query)["tab"][0])
        except Failed as error:
            self.notes.append("at the end: %s" % error)
        if not self.options.keep:
            try:
                self.run_cli("close")
            except Failed:
                pass   # the person closed it already


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--sessions", type=int, default=3, help="workspaces at once, 1 to %d (default 3)" % len(NAMES))
    parser.add_argument("--tabs", type=int, help="tabs in each (default: a random 5 to 10)")
    parser.add_argument("--minutes", type=float, default=3, help="how long to work once started (default 3)")
    parser.add_argument("--ask", action="store_true", help="one session also asks you to press Done")
    parser.add_argument("--offline", action="store_true", help="practice pages only, no public sites")
    parser.add_argument("--keep", action="store_true", help="leave the tabs open at the end (their practice pages stop answering)")
    options = parser.parse_args()
    if not 1 <= options.sessions <= len(NAMES) or (options.tabs is not None and not 1 <= options.tabs <= 20) or options.minutes <= 0:
        parser.error("--sessions 1 to %d, --tabs 1 to 20, --minutes above 0" % len(NAMES))

    cli = find_cli()
    server = ThreadingHTTPServer(("127.0.0.1", 0), Pages)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    base = "http://127.0.0.1:%d" % server.server_port
    run = "%04x" % random.randrange(65536)   # so a second run never meets the first one's workspaces
    ask, agents = options.ask, []
    for i in range(options.sessions):
        options_i = argparse.Namespace(**{**vars(options), "ask": ask and i == 0})
        agents.append(Agent(cli, "%s-%s" % (NAMES[i], run), options.tabs or random.randint(5, 10), base, options_i, random.random()))
    print("%s\n%d sessions for %g minutes; Ctrl-C ends early and cleans up\n" % (cli, len(agents), options.minutes), flush=True)
    for agent in agents:
        agent.start()
    try:
        end = time.time() + options.minutes * 60
        while time.time() < end and any(agent.is_alive() for agent in agents):
            time.sleep(0.2)
    except KeyboardInterrupt:
        print("\nending early", flush=True)
    stop.set()
    try:
        for agent in agents:
            agent.join(80)
    finally:
        closers = [threading.Thread(target=agent.finish) for agent in agents]
        for closer in closers:
            closer.start()
        for closer in closers:
            closer.join()

    failed = False
    print("\n== Result")
    for agent in agents:
        print("%s: %d tabs, %d actions, %d problems" % (agent.name_, len(agent.urls), agent.actions, len(agent.problems)))
        for problem in agent.problems:
            print("  PROBLEM " + problem)
        for note in agent.notes:
            print("  note: " + note)
        for tab, state in sorted(agent.state.items()):
            if state["you"] or state["yours"]:
                print("  you, in %s: %d clicks, typed %r" % (tab, state["you"], state["yours"]))
        failed = failed or bool(agent.problems)
    print("The agents' own work was " + ("NOT intact" if failed else "intact"))
    sys.exit(1 if failed else 0)


main()
