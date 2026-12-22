#!/usr/bin/env python3
"""Services the release tour needs on the test machine, on 127.0.0.1 only.

    server.py start    start in the background, or reuse a running server of the same version
    server.py stop     stop it, with every WebDAV server it started
    server.py status   print its state; exit 1 when it is not running

Each test opens its own session: a WebDAV server (Apache mod_dav) on a free port with a folder of
seeded databases, which the test can take down and bring back without touching other tests. The
server also reads databases back with KeePassXC's command-line tool, so a written file is checked by
an independent reader, and talks to the app's SSH agent, which the sandboxed Mac test runner cannot.

Every credential here is a published test value that protects nothing. Requests need the
X-KeeForge-Tour header, so a web page open on the same machine cannot send them. The server exits by
itself after two idle hours. Standard library only: it runs with the system Python.
"""

import base64
import hashlib
import http.client
import http.server
import json
import os
import re
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
import uuid
from pathlib import Path

PORT = 47824
HEADER = "X-KeeForge-Tour"
USER = "tour"
PASSWORD = "tour-webdav-password"
DATABASE_PASSWORD = "testpassword123"
IDLE_SECONDS = 2 * 60 * 60
ROOT = Path(__file__).resolve().parents[2]
FIXTURES = ROOT / "TestFixtures"
STATE = Path.home() / "Library/Caches/KeeForge-ReleaseTour"
VERSION = hashlib.sha256(Path(__file__).read_bytes()).hexdigest()[:12]
SAFE_NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9._ -]*")
FIXTURE_FILES = ("test.kdbx", "demo-keyfile.kdbx", "demo-keyfile.key", "release-tour.kdbx")
LARGE_GROUPS, LARGE_ENTRIES, LARGE_ATTACHMENTS, LARGE_ATTACHMENT_BYTES = 20, 100, 3, 8 * 1024 * 1024
MODULES = (
    "mpm_prefork", "authn_file", "authn_core", "authz_user", "authz_core", "auth_basic",
    "dav", "dav_fs", "dav_lock", "unixd", "log_config",
)


class TourError(Exception):
    pass


def tool(name, *candidates):
    for candidate in (*candidates, shutil.which(name)):
        if candidate and os.access(candidate, os.X_OK):
            return str(candidate)
    raise TourError(f"{name} is not installed on this machine")


def keepassxc_cli():
    return tool("keepassxc-cli", "/opt/homebrew/bin/keepassxc-cli", "/Applications/KeePassXC.app/Contents/MacOS/keepassxc-cli")


def keepassxc(*arguments, stdin=DATABASE_PASSWORD + "\n"):
    result = subprocess.run([keepassxc_cli(), *map(str, arguments)], input=stdin, capture_output=True, text=True, timeout=120)
    if result.returncode != 0:
        raise TourError(f"keepassxc-cli {arguments[0]} failed: {result.stderr.strip() or result.stdout.strip()}")
    return result.stdout


def entries_in(path):
    if not path.is_file():
        raise TourError(f"{path.name} does not exist")
    return [line for line in keepassxc("ls", "-q", "-R", "-f", path).splitlines() if line and not line.endswith("/")]


def free_port():
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


def make_large_database():
    """2,000 entries and three 8 MiB attachments, written by KeePassXC.

    The root's custom data makes KeePassXC write KDBX 4; it picks 3.1, which KeeForge opens read-only, otherwise.
    """
    path = STATE / "tour-large-v4.kdbx"
    if path.exists():
        return path

    def identifier():
        return base64.b64encode(uuid.uuid4().bytes).decode()

    groups = []
    for group in range(LARGE_GROUPS):
        rows = "".join(
            f"<Entry><UUID>{identifier()}</UUID>"
            f"<String><Key>Title</Key><Value>Entry {group:02}-{entry:03}</Value></String>"
            f"<String><Key>UserName</Key><Value>user{group:02}{entry:03}@example.com</Value></String>"
            f"<String><Key>Password</Key><Value>tour-{group:02}-{entry:03}</Value></String>"
            f"<String><Key>URL</Key><Value>https://site{group:02}{entry:03}.example.com</Value></String></Entry>"
            for entry in range(LARGE_ENTRIES)
        )
        groups.append(f"<Group><UUID>{identifier()}</UUID><Name>Group {group:02}</Name>{rows}</Group>")
    xml = (
        "<?xml version='1.0' encoding='UTF-8'?><KeePassFile><Meta><DatabaseName>tour-large</DatabaseName></Meta><Root>"
        f"<Group><UUID>{identifier()}</UUID><Name>Root</Name>"
        f"<CustomData><Item><Key>release-tour</Key><Value>1</Value></Item></CustomData>{''.join(groups)}</Group></Root></KeePassFile>"
    )
    with tempfile.TemporaryDirectory(dir=STATE) as directory:
        source, attachment, built = (Path(directory) / name for name in ("large.xml", "attachment.bin", "large.kdbx"))
        source.write_text(xml)
        keepassxc("import", "-q", "-p", "-t", "100", source, built, stdin=f"{DATABASE_PASSWORD}\n{DATABASE_PASSWORD}\n")
        for index in range(LARGE_ATTACHMENTS):
            attachment.write_bytes(os.urandom(LARGE_ATTACHMENT_BYTES))
            keepassxc("attachment-import", "-q", built, f"/Group 00/Entry 00-{index:03}", f"large-{index}.bin", attachment)
        built.rename(path)
    return path


class Session:
    def __init__(self):
        self.id = uuid.uuid4().hex[:12]
        self.directory = STATE / "sessions" / self.id
        self.dav, self.files, self.exports = (self.directory / name for name in ("dav", "files", "exports"))
        for folder in (self.dav, self.files, self.exports, self.directory / "logs"):
            folder.mkdir(parents=True)
        self.port = free_port()
        self.process = None

    def seed(self, folder, source, name):
        if not SAFE_NAME.fullmatch(name):
            raise TourError(f"bad file name {name!r}")
        if source == "large":
            origin = make_large_database()
        elif source in FIXTURE_FILES:
            origin = FIXTURES / source
        else:
            raise TourError(f"unknown fixture {source!r}")
        shutil.copyfile(origin, folder / name)

    def configuration(self):
        modules = "\n".join(f"LoadModule {name}_module libexec/apache2/mod_{name}.so" for name in MODULES)
        digest = base64.b64encode(hashlib.sha1(PASSWORD.encode()).digest()).decode()
        (self.directory / "htpasswd").write_text(f"{USER}:{{SHA}}{digest}\n")
        path = self.directory / "httpd.conf"
        path.write_text(f"""ServerRoot "/usr"
ServerName 127.0.0.1
Listen 127.0.0.1:{self.port}
{modules}
PidFile "{self.directory}/httpd.pid"
ErrorLog "{self.directory}/logs/error.log"
LogFormat "%t %r %>s" short
CustomLog "{self.directory}/logs/access.log" short
StartServers 2
DocumentRoot "{self.dav}"
DAVLockDB "{self.directory}/DAVLock"
<Directory "{self.dav}">
  Dav On
  AuthType Basic
  AuthName "KeeForge release tour"
  AuthUserFile "{self.directory}/htpasswd"
  Require valid-user
</Directory>
""")
        return path

    def up(self):
        if self.process and self.process.poll() is None:
            return
        self.process = subprocess.Popen(
            [tool("httpd", "/usr/sbin/httpd"), "-f", str(self.configuration()), "-D", "FOREGROUND"],
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            start_new_session=True,  # httpd signals its whole process group when it stops
        )
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            try:
                connection = http.client.HTTPConnection("127.0.0.1", self.port, timeout=1)
                connection.request("OPTIONS", "/")
                status = connection.getresponse().status
                connection.close()
                if status == 401:
                    return
            except OSError:
                pass
            time.sleep(0.1)
        log = self.directory / "logs/error.log"
        raise TourError("WebDAV did not start: " + (log.read_text()[-500:] if log.exists() else "no log"))

    def down(self):
        if self.process and self.process.poll() is None:
            self.process.terminate()
            try:
                self.process.wait(10)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait()
        self.process = None

    def file(self, folder, name):
        if not SAFE_NAME.fullmatch(name):
            raise TourError(f"bad file name {name!r}")
        return folder / name

    def describe(self):
        return {
            "id": self.id, "url": f"http://127.0.0.1:{self.port}/", "user": USER, "password": PASSWORD,
            "files": str(self.files), "exports": str(self.exports),
        }

    def close(self):
        self.down()
        shutil.rmtree(self.directory, ignore_errors=True)


def ssh_environment(path):
    """Only a KeeForge agent socket in this user's Library, never another agent."""
    resolved = Path(path).resolve()
    library = Path.home() / "Library"
    if resolved.name not in ("ssh-agent.sock", "ssh.sock") or library not in resolved.parents or "keevault" not in str(resolved):
        raise TourError("not a KeeForge agent socket")
    return {"PATH": "/usr/bin:/bin", "SSH_AUTH_SOCK": str(resolved), "HOME": str(Path.home())}


def ssh_list(path):
    result = subprocess.run(["/usr/bin/ssh-add", "-L"], env=ssh_environment(path), capture_output=True, text=True, timeout=30)
    return {"status": result.returncode, "keys": [line for line in result.stdout.splitlines() if line.startswith("ssh-")],
            "output": (result.stdout + result.stderr).strip()}


def ssh_sign(path):
    listed = ssh_list(path)
    if not listed["keys"]:
        raise TourError(f"the agent offers no key: {listed['output']}")
    with tempfile.TemporaryDirectory(dir=STATE) as directory:
        key, data, allowed = (Path(directory) / name for name in ("key.pub", "data", "allowed"))
        key.write_text(listed["keys"][0] + "\n")
        data.write_text("release tour\n")
        allowed.write_text(f"tour@test {listed['keys'][0]}\n")
        signed = subprocess.run(["/usr/bin/ssh-keygen", "-Y", "sign", "-f", str(key), "-n", "file", str(data)],
                                env=ssh_environment(path), capture_output=True, text=True, timeout=60)
        if signed.returncode != 0:
            raise TourError(f"signing failed: {signed.stderr.strip()}")
        verified = subprocess.run(["/usr/bin/ssh-keygen", "-Y", "verify", "-f", str(allowed), "-I", "tour@test", "-n", "file",
                                   "-s", str(data) + ".sig"], stdin=data.open(), capture_output=True, text=True, timeout=30)
        return {"verified": verified.returncode == 0, "output": (verified.stdout + verified.stderr).strip()}


class Tour(http.server.ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self):
        super().__init__(("127.0.0.1", PORT), Handler)
        self.sessions = {}
        self.lock = threading.Lock()
        self.last_request = time.monotonic()

    def session(self, query):
        with self.lock:
            session = self.sessions.get(query["session"])
        if not session:
            raise TourError("unknown session")
        return session

    def handle_action(self, action, query):
        if action == "ping":
            with self.lock:
                return {"version": VERSION, "pid": os.getpid(), "sessions": len(self.sessions)}
        if action == "stop":
            threading.Thread(target=self.shutdown).start()
            return {"stopping": True}
        if action == "open":
            session = Session()
            try:
                # dav and files are comma-separated "fixture:name" pairs.
                for folder, key in ((session.dav, "dav"), (session.files, "files")):
                    for pair in filter(None, query.get(key, "").split(",")):
                        source, _, name = pair.partition(":")
                        session.seed(folder, source, name or source)
                session.up()
            except Exception:
                session.close()
                raise
            with self.lock:
                self.sessions[session.id] = session
            return session.describe()
        if action == "ssh-list":
            return ssh_list(query["socket"])
        if action == "ssh-sign":
            return ssh_sign(query["socket"])

        session = self.session(query)
        if action == "close":
            with self.lock:
                self.sessions.pop(session.id, None)
            session.close()
            return {}
        if action == "webdav-up":
            session.up()
            return {}
        if action == "webdav-down":
            session.down()
            return {}
        if action == "list":
            return {"files": {path.name: hashlib.sha256(path.read_bytes()).hexdigest()
                              for path in sorted(session.dav.iterdir()) if not path.name.startswith(".")}}
        if action == "entries":
            folder = {"dav": session.dav, "files": session.files}[query.get("in", "dav")]
            return {"entries": entries_in(session.file(folder, query["file"]))}
        if action == "exported":
            exports = sorted(session.exports.glob("*.kdbx"), key=lambda path: path.stat().st_mtime)
            if not exports:
                return {"name": None, "entries": []}
            return {"name": exports[-1].name, "entries": entries_in(exports[-1])}
        if action == "add-entry":
            # Another program changing the file on the server, for a merge.
            title = query["title"]
            if not SAFE_NAME.fullmatch(title):
                raise TourError("bad title")
            target = session.file(session.dav, query["file"])
            changed = session.directory / "changed.kdbx"
            shutil.copyfile(target, changed)
            keepassxc("add", "-q", "-u", "elsewhere", changed, f"/{query['group']}/{title}")
            os.replace(changed, target)
            return {}
        raise TourError(f"unknown action {action!r}")

    def service_actions(self):
        super().service_actions()
        if time.monotonic() - self.last_request > IDLE_SECONDS:
            self.last_request = time.monotonic()
            threading.Thread(target=self.shutdown).start()


class Handler(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        self.server.last_request = time.monotonic()
        if self.headers.get(HEADER) != "1":
            self.reply(403, {"error": f"missing {HEADER} header"})
            return
        address = urllib.parse.urlparse(self.path)
        query = dict(urllib.parse.parse_qsl(address.query))
        try:
            self.reply(200, self.server.handle_action(address.path.strip("/"), query))
        except KeyError as error:
            self.reply(400, {"error": f"missing or bad parameter {error}"})
        except (TourError, OSError, subprocess.SubprocessError) as error:
            self.reply(500, {"error": str(error)})

    def reply(self, status, body):
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, format, *arguments):
        print(time.strftime("%H:%M:%S"), format % arguments, flush=True)


def request(action, timeout=5):
    connection = http.client.HTTPConnection("127.0.0.1", PORT, timeout=timeout)
    try:
        connection.request("POST", f"/{action}", headers={HEADER: "1", "Content-Length": "0"})
        return json.loads(connection.getresponse().read())
    except OSError:
        return None
    finally:
        connection.close()


def remove_stale_sessions():
    """Sessions of a server that was killed, whose httpd processes outlived it."""
    for pid_file in STATE.glob("sessions/*/httpd.pid"):
        pid = pid_file.read_text().strip()
        command = subprocess.run(["/bin/ps", "-o", "command=", "-p", pid], capture_output=True, text=True).stdout
        if str(pid_file.parent) in command:
            os.kill(int(pid), signal.SIGTERM)
    shutil.rmtree(STATE / "sessions", ignore_errors=True)


def serve():
    os.umask(0o077)
    STATE.mkdir(parents=True, exist_ok=True)
    server = Tour()  # binds first, so a second server never touches a running one's sessions
    remove_stale_sessions()
    signal.signal(signal.SIGTERM, lambda *_: threading.Thread(target=server.shutdown).start())
    try:
        make_large_database()
        server.serve_forever()
    finally:
        for session in list(server.sessions.values()):
            session.close()


def wait_until(condition, seconds):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if condition():
            return True
        time.sleep(0.2)
    return False


def stop():
    if request("ping") is None:
        return
    request("stop")
    if not wait_until(lambda: request("ping") is None, 20):
        sys.exit("release-tour server did not stop")


def start():
    running = request("ping")
    if running and running.get("version") == VERSION:
        print(f"release-tour server already running (pid {running['pid']})")
        return
    if running:
        if running.get("sessions"):
            sys.exit("another version of the release-tour server is in use; wait for that tour to finish")
        stop()
    STATE.mkdir(parents=True, exist_ok=True)
    log = STATE / "server.log"
    with log.open("w") as output:
        process = subprocess.Popen([sys.executable, __file__, "serve"], stdin=subprocess.DEVNULL, stdout=output,
                                   stderr=subprocess.STDOUT, start_new_session=True, cwd="/")
    # The first start also builds the large database.
    if not wait_until(lambda: process.poll() is not None or request("ping"), 120) or process.poll() is not None:
        sys.exit(f"release-tour server did not start:\n{log.read_text()[-2000:]}")
    print(f"release-tour server started (pid {process.pid})")


def status():
    running = request("ping")
    print(json.dumps(running) if running else "release-tour server is not running")
    sys.exit(0 if running else 1)


if __name__ == "__main__":
    commands = {"start": start, "stop": stop, "status": status, "serve": serve}
    if len(sys.argv) != 2 or sys.argv[1] not in commands:
        sys.exit(__doc__)
    commands[sys.argv[1]]()
