import argparse
import ipaddress
import json
import re
import socket
import sqlite3
import threading
import webbrowser
from contextlib import ExitStack, closing
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path


ROOT = Path(__file__).resolve().parent
PRIVATE_NETWORKS = tuple(map(ipaddress.ip_network, ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16")))
MAX_BODY_BYTES = 256 * 1024


def private_addresses():
    try:
        infos = socket.getaddrinfo(socket.gethostname(), None, socket.AF_INET)
    except OSError:
        return []
    addresses = {ipaddress.ip_address(info[4][0]) for info in infos}
    return [str(address) for address in sorted(addresses) if any(address in net for net in PRIVATE_NETWORKS)]


def create_store(path):
    with closing(sqlite3.connect(path)) as db, db:
        db.execute("""CREATE TABLE IF NOT EXISTS submissions (
            number INTEGER PRIMARY KEY,
            request_id TEXT NOT NULL UNIQUE,
            received_at TEXT NOT NULL,
            payload TEXT NOT NULL
        )""")


def valid_payload(payload):
    if not isinstance(payload, dict) or payload.get("schemaVersion") != "1.0":
        return False
    if not isinstance(payload.get("submittedAt"), str):
        return False
    for group, fields in (
        ("student", ("studentId", "studentName")),
        ("responses", ("q1", "q1Label", "q2", "q2Label", "q3_1", "q3_2", "q4_1", "q4_2")),
    ):
        values = payload.get(group)
        if not isinstance(values, dict) or not all(isinstance(values.get(field), str) for field in fields):
            return False
    return True


class AssessmentServer(ThreadingHTTPServer):
    def __init__(self, address, port, database, teacher_access):
        super().__init__((address, port), AssessmentHandler)
        self.database = database
        self.teacher_access = teacher_access
        names = (address, "localhost") if teacher_access else (address,)
        self.hosts = {name if self.server_port == 80 else f"{name}:{self.server_port}" for name in names}
        self.url = f"http://{address}:{self.server_port}"


class AssessmentHandler(BaseHTTPRequestHandler):
    timeout = 10

    def log_message(self, *_args):
        pass

    def reply(self, status, data, content_type):
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Content-Security-Policy", "frame-ancestors 'none'")
        self.end_headers()
        self.wfile.write(data)

    def json_reply(self, status, value):
        self.reply(status, json.dumps(value).encode("utf-8"), "application/json; charset=utf-8")

    def check_host(self):
        if self.headers.get("Host") in self.server.hosts:
            return True
        self.send_error(403)
        return False

    def check_origin(self):
        origin = self.headers.get("Origin")
        if not origin or origin == f"http://{self.headers['Host']}":
            return True
        self.send_error(403)
        return False

    def do_GET(self):
        if not self.check_host():
            return
        path, _, query = self.path.partition("?")
        if path == "/":
            path = "/teacher" if self.server.teacher_access else "/student"
        if path == "/student":
            self.reply(200, (ROOT / "자료형평가_학생용.html").read_bytes(), "text/html; charset=utf-8")
        elif path == "/teacher" and self.server.teacher_access:
            self.reply(200, (ROOT / "자료형평가_교사용.html").read_bytes(), "text/html; charset=utf-8")
        elif path == "/api/submissions" and self.server.teacher_access:
            after = re.fullmatch(r"after=([0-9]{1,16})", query)
            if not after:
                self.send_error(400)
                return
            cursor = int(after[1])
            include_deleted = self.headers.get("X-Inbox-Include-Deleted") == "1"
            try:
                with closing(sqlite3.connect(self.server.database)) as db:
                    db.execute("BEGIN")
                    rows = db.execute(
                        "SELECT number, received_at, payload FROM submissions "
                        "WHERE number > ? AND payload <> '' ORDER BY number LIMIT 50",
                        (cursor,),
                    ).fetchall()
                    if include_deleted:
                        deleted = [number for number, in db.execute(
                            "SELECT number FROM submissions WHERE number <= ? AND payload = ''", (cursor,)
                        )]
            except sqlite3.Error:
                self.send_error(503)
                return
            submissions = [
                {"number": number, "receivedAt": received, "payload": json.loads(payload)}
                for number, received, payload in rows
            ]
            self.json_reply(200, {"submissions": submissions, "deleted": deleted} if include_deleted else submissions)
        else:
            self.send_error(404)

    def do_DELETE(self):
        if not self.check_host():
            return
        match = re.fullmatch(r"/api/submissions/([1-9][0-9]{0,15})", self.path)
        if not self.server.teacher_access or not match:
            self.send_error(404)
            return
        if not self.check_origin():
            return
        try:
            with closing(sqlite3.connect(self.server.database)) as db, db:
                db.execute("PRAGMA secure_delete = ON")
                # Keep the receipt number and request ID so a delayed retry cannot restore the answer.
                db.execute(
                    "UPDATE submissions SET payload = '', received_at = '' WHERE number = ? AND payload <> ''",
                    (int(match[1]),),
                )
        except sqlite3.Error:
            self.send_error(503)
            return
        self.send_response(204)
        self.send_header("Cache-Control", "no-store")
        self.end_headers()

    def do_POST(self):
        if not self.check_host():
            return
        if self.path != "/api/submissions":
            self.send_error(404)
            return
        if not self.check_origin():
            return
        if self.headers.get_content_type() != "application/json" or self.headers.get("Transfer-Encoding"):
            self.send_error(415)
            return
        length = self.headers.get("Content-Length", "")
        if not re.fullmatch(r"[0-9]{1,9}", length) or not int(length):
            self.send_error(400)
            return
        if int(length) > MAX_BODY_BYTES:
            self.send_error(413)
            return
        request_id = self.headers.get("X-Submission-Id", "")
        if not re.fullmatch(r"[0-9a-f]{32}", request_id):
            self.send_error(400)
            return
        try:
            body = self.rfile.read(int(length))
            if len(body) != int(length):
                raise ValueError("Incomplete body")
            body_text = body.decode("utf-8")
            payload = json.loads(body_text, parse_constant=reject_json_constant)
        except (ValueError, RecursionError):
            self.send_error(400)
            return
        if not valid_payload(payload):
            self.send_error(400)
            return

        received = datetime.now(timezone.utc).isoformat(timespec="seconds")
        try:
            with closing(sqlite3.connect(self.server.database)) as db, db:
                db.execute("INSERT OR IGNORE INTO submissions (request_id, received_at, payload) VALUES (?, ?, ?)",
                           (request_id, received, body_text))
                number, stored = db.execute("SELECT number, payload FROM submissions WHERE request_id = ?",
                                            (request_id,)).fetchone()
        except sqlite3.Error:
            self.send_error(503)
            return
        if not stored:
            self.send_error(410)
            return
        if stored != body_text:
            self.send_error(409)
            return
        self.json_reply(200, {"number": number})


def reject_json_constant(value):
    raise ValueError(value)


def main():
    parser = argparse.ArgumentParser(description="자료형 평가 응답 수신 서버")
    parser.add_argument("--port", type=int, default=8765)
    parser.add_argument("--open", action="store_true", help="교사용 화면을 기본 브라우저에서 엽니다.")
    args = parser.parse_args()
    if not 1 <= args.port <= 65535:
        parser.error("--port 값은 1부터 65535 사이로 입력해 주세요.")
    database = ROOT / "assessment_submissions.sqlite3"

    with ExitStack() as stack:
        teacher = stack.enter_context(AssessmentServer("127.0.0.1", args.port, database, teacher_access=True))
        create_store(database)
        print(f"교사용 주소: {teacher.url}/teacher", flush=True)
        print(f"같은 PC의 학생용 테스트 주소: {teacher.url}/student", flush=True)

        student_servers = []
        for address in private_addresses():
            try:
                server = stack.enter_context(AssessmentServer(address, args.port, database, teacher_access=False))
            except OSError as err:
                print(f"학생용 주소를 열 수 없습니다 ({address}): {err}", flush=True)
                continue
            student_servers.append(server)
            print(f"학생에게 공유할 주소: {server.url}/student", flush=True)

        if not student_servers:
            print("학생 기기와 같은 사설 네트워크에 연결한 뒤 서버를 다시 시작하면 공유 주소가 표시됩니다.", flush=True)
        print("수업 중에는 이 창을 열어 두세요. 종료하려면 Ctrl+C를 누르세요.", flush=True)

        for server in student_servers:
            threading.Thread(target=server.serve_forever, daemon=True).start()
            stack.callback(server.shutdown)
        if args.open:
            webbrowser.open(f"{teacher.url}/teacher")
        try:
            teacher.serve_forever()
        except KeyboardInterrupt:
            pass


if __name__ == "__main__":
    main()
