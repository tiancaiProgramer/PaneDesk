import errno
import json
import os
from pathlib import Path
import shutil
import socketserver
import stat
import sys
import threading
import uuid
from http.server import BaseHTTPRequestHandler
from urllib.parse import parse_qs, quote, urlsplit

BASE = "/app/PaneDeskLocal"
APP = Path(__file__).resolve().parent
sys.path.insert(0, str(APP))
from files import child, component
from grants import GrantError, resolve_location, shared_paths, snapshot, supports_picker


def error_text(error):
    messages = {errno.EACCES: "目录权限不足，请检查应用的读写授权", errno.EROFS: "目标为只读目录",
                errno.ENOENT: "项目已不存在，请刷新目录", errno.EEXIST: "已有同名项目，请更换名称或目标目录",
                errno.EXDEV: "跨磁盘移动请先复制，核对后再移除源项目", errno.ENOSPC: "目标磁盘空间不足"}
    return messages.get(getattr(error, "errno", None), str(error))


def error_details(error):
    data = {"error": error_text(error)}
    if isinstance(error, FileExistsError):
        data.update(code="exists", replaceable=getattr(error, "replaceable", False), revision=getattr(error, "revision", None))
    return data


class Service(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    daemon_threads = True

    def __init__(self, socket, read_grants, picker):
        self.read_grants = read_grants
        self.picker = picker
        self.writing = threading.Lock()
        self.copies = {}
        self.copies_lock = threading.Lock()
        super().__init__(socket, Handler)

    def start_copy(self, owner, args):
        if not self.writing.acquire(blocking=False):
            return None
        key = (owner, uuid.uuid4().hex)
        try:
            with self.copies_lock:
                if len(self.copies) >= 32:
                    del self.copies[next(iter(self.copies))]
                self.copies[key] = {"state": "running", "file": args.get("name"), "done": 0, "total": None}
            threading.Thread(target=self.run_copy, args=(key, args), daemon=True).start()
        except Exception:
            with self.copies_lock:
                self.copies.pop(key, None)
            self.writing.release()
            raise
        return key[1]

    def run_copy(self, key, args):
        def report(name, done, total):
            with self.copies_lock:
                self.copies[key].update(file=name, done=done, total=total)
        try:
            with snapshot(self.read_grants()) as folders:
                for side in ("from", "to"):
                    args[side] = resolve_location(folders, args.get(side))
                name = folders.change("copy", args, report=report)
            outcome = {"state": "done", "name": name or args["name"]}
        except Exception as error:
            outcome = {"state": "failed", **error_details(error)}
        with self.copies_lock:
            self.copies[key].update(outcome)
            self.writing.release()


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def reply(self, code, data, mime="application/json; charset=utf-8"):
        if not isinstance(data, bytes):
            data = json.dumps(data, ensure_ascii=True).encode()
        self.send_response(code)
        self.send_header("Content-Type", mime)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Content-Security-Policy", "default-src 'self'; object-src 'none'; base-uri 'none'; frame-ancestors 'self'")
        self.end_headers()
        self.wfile.write(data)

    def allowed(self):
        if self.headers.get_all("X-Trim-Isadmin") != ["true"] or not self.headers.get("X-Trim-Userid", "").isdigit():
            self.reply(403, {"error": "请使用飞牛管理员账号从桌面打开应用"})
            return False
        return True

    def do_GET(self):
        if not self.allowed():
            return
        url = urlsplit(self.path)
        pages = {BASE: ("index.html", "text/html"), BASE + "/": ("index.html", "text/html"),
                 BASE + "/ui-0.3.5.css": ("ui.css", "text/css"),
                 BASE + "/ui-0.3.5.js": ("ui.js", "text/javascript")}
        pages[BASE + "/trim-app-0.7.0.js"] = ("trim-app-0.7.0.js", "text/javascript")
        if url.path in pages:
            file, mime = pages[url.path]
            self.reply(200, (APP / "web" / file).read_bytes(), mime + "; charset=utf-8")
        elif url.path == BASE + "/copy-status":
            ident = parse_qs(url.query).get("id", [""])[0]
            with self.server.copies_lock:
                status = self.server.copies.get((self.headers["X-Trim-Userid"], ident), {}).copy()
            self.reply(200 if status else 404, status or {"error": "复制任务记录已失效，请刷新目标目录核对结果"})
        elif url.path == BASE + "/roots":
            try:
                with snapshot(self.server.read_grants()) as folders:
                    items = [{"name": Path(p).name, "path": p} for p in folders.paths]
                    self.reply(200, {"items": items, "picker": self.server.picker})
            except GrantError as error:
                self.failure(error)
        elif url.path == BASE + "/download":
            try:
                q = parse_qs(url.query)
                name = component(q["name"][0])
                with snapshot(self.server.read_grants()) as folders, folders.directory(
                    resolve_location(folders, json.loads(q["loc"][0]))
                ) as (parent, _):
                    with child(parent, name, os.O_RDONLY) as fd:
                        info = os.fstat(fd)
                        if not stat.S_ISREG(info.st_mode):
                            raise ValueError("请选择普通文件")
                        self.send_response(200)
                        self.send_header("Content-Type", "application/octet-stream")
                        self.send_header("Content-Disposition", "attachment; filename*=UTF-8''" + quote(name, safe=""))
                        self.send_header("Content-Length", str(info.st_size))
                        self.send_header("X-Content-Type-Options", "nosniff")
                        self.send_header("Cache-Control", "no-store")
                        self.end_headers()
                        with os.fdopen(os.dup(fd), "rb") as source:
                            shutil.copyfileobj(source, self.wfile, 1024 * 1024)
            except (BrokenPipeError, ConnectionResetError):
                return
            except (KeyError, ValueError, OSError, GrantError) as error:
                self.failure(error)
        else:
            self.reply(404, {"error": "页面不存在"})

    def failure(self, error):
        self.reply(503 if isinstance(error, GrantError) else 400, error_details(error))

    def do_POST(self):
        if not self.allowed():
            return
        if self.path != BASE + "/action" or self.headers.get("X-PaneDesk") != "local" or self.headers.get_content_type() != "application/json":
            return self.reply(403, {"error": "请求无效"})
        try:
            n = int(self.headers.get("Content-Length", "0"))
            if not 0 < n <= 32768:
                raise ValueError("请求大小无效")
            args = json.loads(self.rfile.read(n))
            if not isinstance(args, dict):
                raise ValueError("请求格式无效")
            op = args.get("op")
            if op == "copy" and args.get("background") is True:
                ident = self.server.start_copy(self.headers["X-Trim-Userid"], args)
                if not ident:
                    return self.reply(409, {"error": "另一项文件操作正在进行，请稍后重试"})
                return self.reply(202, {"id": ident})
            with snapshot(self.server.read_grants()) as folders:
                args["from"] = resolve_location(folders, args.get("from"))
                if op == "list":
                    return self.reply(200, folders.listing(args["from"]))
                if op not in ("mkdir", "rename", "move", "copy", "remove", "compress"):
                    raise ValueError("未知操作")
                if op in ("copy", "move"):
                    args["to"] = resolve_location(folders, args.get("to"))
                if not self.server.writing.acquire(blocking=False):
                    return self.reply(409, {"error": "另一项文件操作正在进行，请稍后重试"})
                try:
                    result = folders.change(op, args)
                finally:
                    self.server.writing.release()
                self.reply(200, {"ok": True, "name": result})
        except (ValueError, OSError, TypeError, GrantError) as error:
            self.failure(error)


if __name__ == "__main__":
    dirs = os.environ.get("TRIM_DATA_ACCESSIBLE_PATHS", "").split(":")
    path = os.path.join(os.environ["TRIM_APPDEST"], "app.sock")
    os.umask(0o007)
    live = supports_picker()
    with Service(path, shared_paths if live else lambda: dirs, live) as service:
        service.serve_forever()
