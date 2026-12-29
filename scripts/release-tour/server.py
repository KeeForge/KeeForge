#!/usr/bin/env python3
"""Services the release tour needs on the test machine, on 127.0.0.1 only.

    server.py start    start in the background, or reuse a running server of the same version
    server.py stop     stop it, with every server it started
    server.py status   print its state; exit 1 when it is not running

Each test opens its own session: a server on a free port with a folder of seeded databases, which the
test can take down and bring back without touching other tests. The server is one of:

    webdav      Apache mod_dav, part of macOS
    nextcloud   a user of their own on a real Nextcloud, in a throwaway Docker container that is deleted
                when the server stops or nobody has used it for ten minutes
    ftp         pyftpdlib

It never downloads anything. Set a machine up once with

    docker pull nextcloud:35.0-apache
    uv run --no-project --with pyftpdlib==2.2.0 python -c "import pyftpdlib"

This helper also reads databases back with KeePassXC's command-line tool, so a written file is checked by
an independent reader, and talks to the app's SSH agent, which the sandboxed Mac test runner cannot.

Every credential here is a published test value that protects nothing. Requests need the
X-KeeForge-Tour header, so a web page open on the same machine cannot send them. The server exits by
itself after two idle hours. Standard library only: it runs with the system Python (only the FTP server's
own process loads pyftpdlib).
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
NEXTCLOUD_IMAGE = "nextcloud:35.0-apache"
NEXTCLOUD_CONTAINER = "keeforge-release-tour-nextcloud"
NEXTCLOUD_IDLE_SECONDS = 10 * 60
FTP_LIBRARY = "pyftpdlib==2.2.0"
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


def check_name(name):
    if not SAFE_NAME.fullmatch(name):
        raise TourError(f"bad file name {name!r}")
    return name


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


class WebDAVServer:
    """Apache on this session's folder."""

    def __init__(self, session):
        self.directory, self.folder, self.port = session.directory, session.dav, free_port()
        self.url, self.user, self.password = f"http://127.0.0.1:{self.port}/", USER, PASSWORD
        self.process = None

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
DocumentRoot "{self.folder}"
DAVLockDB "{self.directory}/DAVLock"
<Directory "{self.folder}">
  Dav On
  AuthType Basic
  AuthName "KeeForge release tour"
  AuthUserFile "{self.directory}/htpasswd"
  Require valid-user
</Directory>
""")
        return path

    def command(self):
        return [tool("httpd", "/usr/sbin/httpd"), "-f", str(self.configuration()), "-D", "FOREGROUND"]

    def answers(self):
        connection = http.client.HTTPConnection("127.0.0.1", self.port, timeout=1)
        try:
            connection.request("OPTIONS", "/")
            return connection.getresponse().status == 401
        finally:
            connection.close()

    def up(self):
        if self.process and self.process.poll() is None:
            return
        log = self.directory / "logs/error.log"
        with log.open("a") as output:
            self.process = subprocess.Popen(self.command(), stdin=subprocess.DEVNULL, stdout=output, stderr=output,
                                            start_new_session=True)  # stopped as a group: each server has children
        deadline = time.monotonic() + 15
        while time.monotonic() < deadline and self.process.poll() is None:
            try:
                if self.answers():
                    return
            except OSError:
                pass
            time.sleep(0.1)
        raise TourError(f"{type(self).__name__} did not start: {log.read_text()[-500:]}")

    def down(self):
        if self.process and self.process.poll() is None:
            for sent in (signal.SIGTERM, signal.SIGKILL):
                try:
                    os.killpg(self.process.pid, sent)
                    self.process.wait(10)
                    break
                except ProcessLookupError:
                    break
                except subprocess.TimeoutExpired:
                    continue
        self.process = None

    def close(self):
        self.down()

    def names(self):
        return sorted(path.name for path in self.folder.iterdir() if not path.name.startswith("."))

    def read(self, name):
        path = self.folder / name
        if not path.is_file():
            raise TourError(f"{name} does not exist")
        return path.read_bytes()

    def write(self, name, data):
        temporary = self.directory / f"incoming-{uuid.uuid4().hex}"
        temporary.write_bytes(data)
        os.replace(temporary, self.folder / name)


class FTPServer(WebDAVServer):
    """pyftpdlib on this session's folder, in a process of its own."""

    def __init__(self, session):
        super().__init__(session)
        self.url = f"ftp://127.0.0.1:{self.port}/"

    def command(self):
        return [tool("uv", "/opt/homebrew/bin/uv"), "run", "--offline", "--no-project", "--with", FTP_LIBRARY,
                "python", __file__, "ftpd", str(self.port), str(self.folder)]

    def answers(self):
        with socket.create_connection(("127.0.0.1", self.port), timeout=1) as connection:
            return connection.recv(3) == b"220"


class Relay:
    """Forwards a port to the shared Nextcloud, so one session can lose its server while the others keep theirs."""

    def __init__(self, target):
        self.port, self.target = free_port(), target
        self.lock = threading.Lock()
        self.listener, self.connections = None, set()

    def up(self):
        with self.lock:
            if self.listener:
                return
            self.listener = socket.create_server(("127.0.0.1", self.port))
        threading.Thread(target=self.accept, args=(self.listener,), daemon=True).start()

    def down(self):
        with self.lock:
            sockets = [self.listener, *self.connections] if self.listener else []
            self.listener, self.connections = None, set()
        for each in sockets:
            try:
                each.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            each.close()

    def accept(self, listener):
        while True:
            try:
                near, _ = listener.accept()
                far = socket.create_connection(("127.0.0.1", self.target), timeout=10)
                far.settimeout(None)
            except OSError:
                if self.listener is not listener:
                    return
                continue
            with self.lock:
                if self.listener is not listener:
                    near.close()
                    far.close()
                    return
                self.connections |= {near, far}
            for source, sink in ((near, far), (far, near)):
                threading.Thread(target=self.pump, args=(source, sink), daemon=True).start()

    def pump(self, source, sink):
        try:
            while data := source.recv(65536):
                sink.sendall(data)
            sink.shutdown(socket.SHUT_WR)
        except OSError:
            for each in (source, sink):
                each.close()
        with self.lock:
            self.connections.discard(source)


class Nextcloud:
    """The one container every Nextcloud session shares. Nothing in it outlives it."""

    lock = threading.Lock()
    port = None
    users = 0
    last_used = 0.0

    @staticmethod
    def docker(*arguments, timeout=60, environment=None):
        result = subprocess.run([tool("docker", "/opt/homebrew/bin/docker", "/usr/local/bin/docker"), *arguments],
                                capture_output=True, text=True, timeout=timeout, env={**os.environ, **(environment or {})})
        if result.returncode != 0:
            raise TourError(f"docker {arguments[0]} failed: {(result.stderr or result.stdout).strip()[-500:]}")
        return result.stdout

    @classmethod
    def occ(cls, *arguments, environment=None):
        names = [flag for name in environment or {} for flag in ("-e", name)]
        return cls.docker("exec", "-u", "www-data", *names, NEXTCLOUD_CONTAINER, "php", "occ", *arguments, environment=environment)

    @classmethod
    def start(cls):
        if cls.port:
            return
        cls.remove()
        (STATE / "nextcloud-running").touch()
        cls.docker("run", "-d", "--rm", "--pull", "never", "--name", NEXTCLOUD_CONTAINER, "-p", "127.0.0.1::80",
                   "-e", "SQLITE_DATABASE=nextcloud", "-e", "NEXTCLOUD_ADMIN_USER=tour-admin",
                   "-e", "NEXTCLOUD_ADMIN_PASSWORD", "-e", "NEXTCLOUD_TRUSTED_DOMAINS=127.0.0.1", NEXTCLOUD_IMAGE,
                   environment={"NEXTCLOUD_ADMIN_PASSWORD": uuid.uuid4().hex})
        try:
            port = int(cls.docker("port", NEXTCLOUD_CONTAINER, "80/tcp").splitlines()[0].rsplit(":", 1)[1])

            # The container starts Apache only once its setup has let go of the database.
            def ready():
                connection = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
                try:
                    connection.request("GET", "/status.php")
                    return json.loads(connection.getresponse().read()).get("installed") is True
                except (OSError, http.client.HTTPException, ValueError):
                    return False
                finally:
                    connection.close()
            if not wait_until(ready, 180):
                raise TourError("Nextcloud did not finish installing")
            cls.occ("config:system:set", "skeletondirectory", "--value", "")  # new users start with no sample files
        except Exception:
            cls.remove()
            raise
        cls.port = port

    @classmethod
    def join(cls, user, password):
        with cls.lock:
            cls.start()
            cls.users += 1
        try:
            cls.occ("user:add", "--password-from-env", user, environment={"OC_PASS": password})
        except Exception:
            cls.leave()
            raise

    @classmethod
    def leave(cls):
        with cls.lock:
            cls.users -= 1
            cls.last_used = time.monotonic()

    @classmethod
    def remove(cls):
        cls.port = None
        try:
            cls.docker("rm", "-f", "-v", NEXTCLOUD_CONTAINER)
            (STATE / "nextcloud-running").unlink(missing_ok=True)
        except (TourError, OSError, subprocess.SubprocessError):
            pass

    @classmethod
    def remove_if_idle(cls):
        if cls.port and cls.users == 0 and time.monotonic() - cls.last_used > NEXTCLOUD_IDLE_SECONDS and cls.lock.acquire(blocking=False):
            try:
                if cls.users == 0:
                    cls.remove()
            finally:
                cls.lock.release()


class NextcloudServer:
    """A Nextcloud user of this session's own."""

    def __init__(self, session):
        self.user, self.password = f"tour-{session.id}", uuid.uuid4().hex
        Nextcloud.join(self.user, self.password)
        self.relay = Relay(Nextcloud.port)
        self.url = f"http://127.0.0.1:{self.relay.port}"
        self.up, self.down = self.relay.up, self.relay.down

    def close(self):
        self.down()
        Nextcloud.leave()

    def request(self, method, name="", body=None, headers=None):
        """Straight to the container, so it also works while this session's server is down for the app."""
        connection = http.client.HTTPConnection("127.0.0.1", Nextcloud.port, timeout=60)
        token = base64.b64encode(f"{self.user}:{self.password}".encode()).decode()
        try:
            connection.request(method, f"/remote.php/dav/files/{self.user}/{urllib.parse.quote(name)}", body=body,
                               headers={"Authorization": f"Basic {token}", **(headers or {})})
            response = connection.getresponse()
            data = response.read()
        finally:
            connection.close()
        if response.status not in (200, 201, 204, 207):
            raise TourError(f"Nextcloud answered {response.status} to {method} {name}")
        return data

    def names(self):
        listing = self.request("PROPFIND", headers={"Depth": "1"}).decode()
        paths = [urllib.parse.unquote(path) for path in re.findall(r"<d:href>([^<]+)</d:href>", listing)]
        return sorted(path.rsplit("/", 1)[1] for path in paths if not path.endswith("/"))

    def read(self, name):
        return self.request("GET", name)

    def write(self, name, data):
        self.request("PUT", name, body=data)


SERVICES = {"webdav": WebDAVServer, "nextcloud": NextcloudServer, "ftp": FTPServer}


class Session:
    def __init__(self, service="webdav"):
        if service not in SERVICES:
            raise TourError(f"unknown service {service!r}")
        self.id, self.service = uuid.uuid4().hex[:12], service
        self.directory = STATE / "sessions" / self.id
        self.dav, self.files, self.exports = (self.directory / name for name in ("dav", "files", "exports"))
        for folder in (self.dav, self.files, self.exports, self.directory / "logs"):
            folder.mkdir(parents=True)
        self.server = None
        try:
            self.server = SERVICES[service](self)
        except Exception:
            self.close()
            raise

    def fixture(self, source, name):
        check_name(name)
        if source == "large":
            return make_large_database().read_bytes()
        if source in FIXTURE_FILES:
            return (FIXTURES / source).read_bytes()
        raise TourError(f"unknown fixture {source!r}")

    def local_copy(self, name):
        """The server's file as a local file KeePassXC can read or change."""
        path = self.directory / f"copy-{uuid.uuid4().hex}.kdbx"
        path.write_bytes(self.server.read(check_name(name)))
        return path

    def describe(self):
        return {
            "id": self.id, "service": self.service, "url": self.server.url, "user": self.server.user, "password": self.server.password,
            "files": str(self.files), "exports": str(self.exports),
        }

    def close(self):
        if self.server:
            self.server.close()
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
            session = Session(query.get("service", "webdav"))
            try:
                # dav and files are comma-separated "fixture:name" pairs.
                for key in ("dav", "files"):
                    for pair in filter(None, query.get(key, "").split(",")):
                        source, _, name = pair.partition(":")
                        name = name or source
                        data = session.fixture(source, name)
                        if key == "dav":
                            session.server.write(name, data)
                        else:
                            (session.files / name).write_bytes(data)
                session.server.up()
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
        if action == "server-up":
            session.server.up()
            return {}
        if action == "server-down":
            session.server.down()
            return {}
        if action == "list":
            return {"files": {name: hashlib.sha256(session.server.read(name)).hexdigest() for name in session.server.names()}}
        if action == "entries":
            if query.get("in", "dav") == "files":
                return {"entries": entries_in(session.files / check_name(query["file"]))}
            copy = session.local_copy(query["file"])
            try:
                return {"entries": entries_in(copy)}
            finally:
                copy.unlink()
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
            changed = session.local_copy(query["file"])
            try:
                keepassxc("add", "-q", "-u", "elsewhere", changed, f"/{query['group']}/{title}")
                session.server.write(query["file"], changed.read_bytes())
            finally:
                changed.unlink()
            return {}
        raise TourError(f"unknown action {action!r}")

    def service_actions(self):
        super().service_actions()
        Nextcloud.remove_if_idle()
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
    """Sessions of a server that was killed, whose server processes or container outlived it."""
    if (STATE / "nextcloud-running").exists():
        Nextcloud.remove()
    for pid_file in STATE.glob("sessions/*/*.pid"):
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
        if Nextcloud.port:
            Nextcloud.remove()


def serve_ftp(port, folder):
    from pyftpdlib.authorizers import DummyAuthorizer
    from pyftpdlib.handlers import FTPHandler
    from pyftpdlib.servers import FTPServer as Server
    (Path(folder).parent / "ftpd.pid").write_text(str(os.getpid()))
    authorizer = DummyAuthorizer()
    authorizer.add_user(USER, PASSWORD, folder, perm="elradfmwMT")

    class TourFTPHandler(FTPHandler):
        pass
    TourFTPHandler.authorizer = authorizer
    Server(("127.0.0.1", int(port)), TourFTPHandler).serve_forever()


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
    if len(sys.argv) == 4 and sys.argv[1] == "ftpd":
        serve_ftp(*sys.argv[2:])
        sys.exit()
    commands = {"start": start, "stop": stop, "status": status, "serve": serve}
    if len(sys.argv) != 2 or sys.argv[1] not in commands:
        sys.exit(__doc__)
    commands[sys.argv[1]]()
