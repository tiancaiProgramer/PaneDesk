"""Read shared application grants from fnOS on the server side."""
import contextlib
import http.client
import json
import os
import re
import socket

from files import Folders

API_SOCKET = "/var/run/trim_open_gateway_apiscope.socket"
APP_NAME = "PaneDeskLocal"


class GrantError(Exception):
    pass


def supports_picker():
    version = re.match(r"^(?:v)?(\d+)\.(\d+)\.(\d+)", os.getenv("TRIM_SYS_VERSION", ""))
    if version:
        return tuple(map(int, version.groups())) >= (1, 2, 401)
    return bool(os.getenv("TRIM_API_TOKEN") or os.path.exists(API_SOCKET))


def shared_paths():
    token = os.getenv("TRIM_API_TOKEN")
    if not token:
        raise GrantError("缺少飞牛授权凭据，请确认已升级应用并从飞牛桌面打开")
    request = {"req": "trim.file.getSharedAccessibleFolders", "appName": APP_NAME, "data": {}}
    conn = http.client.HTTPConnection("localhost", timeout=5)
    try:
        conn.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        conn.sock.settimeout(5)
        conn.sock.connect(API_SOCKET)
        conn.request("POST", "/api/v1/trimapp", body=json.dumps(request),
                     headers={"Content-Type": "application/json", "Authorization": "Bearer " + token})
        response = conn.getresponse()
        if response.status != 200:
            raise GrantError(f"飞牛授权服务返回 HTTP {response.status}，请稍后重试")
        data = json.load(response)
        if not isinstance(data, dict) or data.get("code") != 0:
            raise GrantError("飞牛未允许查询共享授权，请确认已批准应用的共享目录授权权限")
        paths = data.get("data", {}).get("paths")
        if not isinstance(paths, list) or not all(isinstance(p, str) and p.startswith("/") for p in paths):
            raise GrantError("飞牛返回的授权目录列表无效")
        return paths
    except (OSError, http.client.HTTPException, ValueError, AttributeError) as error:
        raise GrantError("无法读取飞牛授权目录，请稍后重试") from error
    finally:
        conn.close()


@contextlib.contextmanager
def snapshot(paths):
    folders = Folders(paths)
    try:
        yield folders
    finally:
        for fd in folders.roots:
            os.close(fd)


def resolve_location(folders, location):
    if not isinstance(location, dict):
        raise ValueError("请选择授权目录")
    try:
        index = folders.paths.index(location.get("root"))
    except ValueError:
        raise ValueError("该目录的授权已变更，请刷新页面") from None
    return {"root": index, "parts": location.get("parts")}
