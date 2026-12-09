"""File operations relative to directory descriptors opened from fnOS grants."""
import contextlib
import ctypes
import errno
import os
import re
import shutil
import stat
import sys
import uuid
import time
import zipfile

DIRECTORY = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
TRASH = ".panedesk-removed"
STAGE = ".panedesk-part-"
LOCAL_FS = {"btrfs", "ext2", "ext3", "ext4", "xfs", "zfs", "f2fs", "ntfs", "ntfs3",
            "exfat", "vfat", "bcachefs", "jfs", "hfsplus", "tmpfs"}


def mount_id(fd):
    if sys.platform != "linux":
        return os.fstat(fd).st_dev
    with open(f"/proc/self/fdinfo/{fd}", encoding="ascii") as info:
        for line in info:
            if line.startswith("mnt_id:"):
                return int(line.split()[1])
    raise ValueError("无法识别挂载目录")


def component(value):
    if not isinstance(value, str) or not value or value in (".", "..") or "/" in value or "\0" in value:
        raise ValueError("文件名无效")
    if value.startswith(STAGE):
        raise ValueError("此名称由文件操作占用")
    return value


@contextlib.contextmanager
def child(parent, name, flags):
    fd = os.open(name, flags | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=parent)
    try:
        if mount_id(fd) != mount_id(parent):
            raise ValueError("请在飞牛中单独授权该挂载目录")
        yield fd
    finally:
        os.close(fd)


def rename_new(src, name, dst, new):
    # Atomic no-replace, including when another NAS application creates the destination.
    libc = ctypes.CDLL(None, use_errno=True)
    rename, flag = (libc.renameat2, 1) if sys.platform == "linux" else (libc.renameatx_np, 4)
    if rename(src, os.fsencode(name), dst, os.fsencode(new), flag):
        n = ctypes.get_errno()
        raise OSError(n, os.strerror(n))


def copy_item(src, name, dst, new, report):
    mode = os.stat(name, dir_fd=src, follow_symlinks=False).st_mode
    if stat.S_ISDIR(mode):
        with child(src, name, DIRECTORY) as source:
            os.mkdir(new, 0o777, dir_fd=dst)
            with child(dst, new, DIRECTORY) as target:
                for item in os.listdir(source):
                    if item.startswith(STAGE):
                        raise ValueError("文件夹中有未结束的复制任务")
                    copy_item(source, item, target, item, report)
    elif stat.S_ISREG(mode):
        with child(src, name, os.O_RDONLY) as source:
            info = os.fstat(source)
            if not stat.S_ISREG(info.st_mode):
                raise ValueError("源文件已变化，请刷新")
            target = os.open(new, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o666, dir_fd=dst)
            with os.fdopen(target, "wb") as output, os.fdopen(os.dup(source), "rb") as original:
                written = 0
                if report:
                    report(name, written, info.st_size)
                while block := original.read(1024 * 1024):
                    written += output.write(block)
                    if report:
                        report(name, written, info.st_size)
                if written != info.st_size:
                    raise ValueError("复制期间源文件大小已变化，请重试")
    else:
        raise ValueError("仅支持普通文件和目录")


def publish_numbered(src, name, dst, stem, extension):
    limit = os.fpathconf(dst, "PC_NAME_MAX")
    number = 1
    while True:
        suffix = ("" if number == 1 else f" {number}") + extension
        prefix = stem.encode("utf-8")[:limit - len(suffix.encode("utf-8"))].decode("utf-8", "ignore")
        candidate = prefix + suffix
        try:
            rename_new(src, name, dst, candidate)
            return candidate
        except FileExistsError:
            number += 1


def zip_item(archive, parent, name, prefix):
    component(name)
    if "\\" in name or re.match(r"^[A-Za-z]:", name):
        raise ValueError("文件名不能安全地存入 ZIP：" + name)
    mode = os.stat(name, dir_fd=parent, follow_symlinks=False).st_mode
    if not (stat.S_ISREG(mode) or stat.S_ISDIR(mode)):
        raise ValueError("无法压缩符号链接或特殊项目：" + name)
    with child(parent, name, DIRECTORY if stat.S_ISDIR(mode) else os.O_RDONLY) as fd:
        current = os.fstat(fd)
        is_dir = stat.S_ISDIR(mode)
        if stat.S_IFMT(current.st_mode) != stat.S_IFMT(mode):
            raise ValueError("源项目已变化，请刷新")
        path = prefix + name
        stamp = time.localtime(current.st_mtime)
        date = stamp[:6] if 1980 <= stamp.tm_year <= 2107 else (1980, 1, 1, 0, 0, 0)
        info = zipfile.ZipInfo(path + ("/" if is_dir else ""), date)
        info.external_attr = (current.st_mode & 0xffff) << 16
        if is_dir:
            archive.writestr(info, b"")
            for entry in os.listdir(fd):
                zip_item(archive, fd, entry, path + "/")
        else:
            info.file_size = current.st_size
            info.compress_type = zipfile.ZIP_DEFLATED
            with os.fdopen(os.dup(fd), "rb") as original, archive.open(info, "w", force_zip64=True) as output:
                shutil.copyfileobj(original, output, 1024 * 1024)


def compress(parent, names):
    if not isinstance(names, list) or not names:
        raise ValueError("请选择要压缩的项目")
    names = list(dict.fromkeys(component(n) for n in names))
    if TRASH in names:
        raise ValueError("请选择普通文件或目录")
    stage = STAGE + uuid.uuid4().hex
    fd = os.open(stage, os.O_RDWR | os.O_CREAT | os.O_EXCL, 0o600, dir_fd=parent)
    try:
        with os.fdopen(fd, "w+b") as stream, zipfile.ZipFile(stream, "w") as archive:
            for name in names:
                zip_item(archive, parent, name, "")
        return publish_numbered(parent, stage, parent, names[0] if len(names) == 1 else "归档", ".zip")
    finally:
        with contextlib.suppress(FileNotFoundError):
            os.unlink(stage, dir_fd=parent)


def revision(info):
    return f"{info.st_dev}:{info.st_ino}:{info.st_ctime_ns}"


class NameConflict(FileExistsError):
    def __init__(self, replaceable, existing):
        super().__init__(errno.EEXIST, "目标已有同名项目")
        self.replaceable = replaceable
        self.revision = revision(existing)


def copy_new(src, name, dst, dest_path, source_path, duplicate=False, report=None, replace_revision=None):
    if os.path.commonpath((dest_path, source_path)) == source_path:
        raise ValueError("目标位于所选目录内")
    stage = STAGE + uuid.uuid4().hex
    os.mkdir(stage, 0o700, dir_fd=dst)
    try:
        with child(dst, stage, DIRECTORY) as temp:
            copy_item(src, name, temp, "content", report)
            if duplicate:
                stem, ext = os.path.splitext(name)
                return publish_numbered(temp, "content", dst, stem + " 副本", ext)
            if replace_revision:
                if revision(os.stat(name, dir_fd=dst, follow_symlinks=False)) != replace_revision:
                    raise ValueError("复制期间目标文件已变化，请重新核对")
                os.replace("content", name, src_dir_fd=temp, dst_dir_fd=dst)
            else:
                rename_new(temp, "content", dst, name)
    finally:
        # Production runtime is Python 3.12. rmtree uses its fd-based, symlink-safe implementation.
        shutil.rmtree(stage, dir_fd=dst)


def open_root(path):
    # fnOS gives the app search permission on ancestors and read permission on the grant.
    search = getattr(os, "O_PATH", getattr(os, "O_SEARCH", os.O_RDONLY))
    traversal = search | os.O_DIRECTORY | os.O_NOFOLLOW
    parent = os.open("/", traversal)
    try:
        parts = path.strip("/").split("/")
        for name in parts[:-1]:
            next_fd = os.open(name, traversal, dir_fd=parent)
            os.close(parent)
            parent = next_fd
        return os.open(parts[-1], DIRECTORY, dir_fd=parent)
    finally:
        os.close(parent)


class Folders:
    def __init__(self, grants):
        self.roots = []
        self.paths = []
        types = {}
        if sys.platform == "linux":
            with open("/proc/self/mountinfo", encoding="utf-8", errors="replace") as mounts:
                for line in mounts:
                    info, fs = line.split(" - ", 1)
                    types[int(info.split()[0])] = fs.split()[0]
        for path in grants:
            if not path or not os.path.isabs(path):
                continue
            if ".." in path.split("/"):
                continue
            path = os.path.normpath(path)
            if sys.platform == "darwin":
                path = os.path.realpath(path)  # macOS test directories may start at /var -> /private/var.
            if not path.strip("/") or path in self.paths:
                continue
            try:
                fd = open_root(path)
            except OSError:
                continue
            if sys.platform == "linux" and types.get(mount_id(fd)) not in LOCAL_FS:
                os.close(fd)
                continue
            self.paths.append(path)
            self.roots.append(fd)

    @contextlib.contextmanager
    def directory(self, location):
        if not isinstance(location, dict):
            raise ValueError("目录无效")
        index, parts = location.get("root"), location.get("parts")
        if type(index) is not int or not 0 <= index < len(self.roots) or not isinstance(parts, list):
            raise ValueError("请选择授权目录")
        fd = os.dup(self.roots[index])
        try:
            for part in parts:
                with child(fd, component(part), DIRECTORY) as next_fd:
                    os.close(fd)
                    fd = os.dup(next_fd)
            yield fd, os.path.join(self.paths[index], *parts)
        finally:
            os.close(fd)

    def listing(self, location):
        rows = []
        with self.directory(location) as (fd, _):
            with os.scandir(fd) as entries:
                for entry in entries:
                    if entry.name.startswith(STAGE):
                        continue
                    try:
                        info = entry.stat(follow_symlinks=False)
                    except FileNotFoundError:
                        continue
                    kind = "dir" if stat.S_ISDIR(info.st_mode) else "file" if stat.S_ISREG(info.st_mode) else "other"
                    rows.append(dict(name=entry.name, kind=kind, size=info.st_size, modified=info.st_mtime))
        return sorted(rows, key=lambda r: (r["kind"] != "dir", r["name"].casefold()))

    def change(self, operation, args, report=None):
        loc = args.get("from")
        if operation == "compress":
            with self.directory(loc) as (src, _):
                return compress(src, args.get("names"))
        name = component(args.get("name"))
        if name == TRASH:
            raise ValueError("此名称为已移除文件夹保留")
        with self.directory(loc) as (src, path):
            if operation == "mkdir":
                return os.mkdir(name, dir_fd=src)
            mode = os.stat(name, dir_fd=src, follow_symlinks=False).st_mode
            if not (stat.S_ISDIR(mode) or stat.S_ISREG(mode)):
                raise ValueError("仅支持普通文件和目录")
            if operation == "rename":
                new = component(args.get("new"))
                if new == TRASH:
                    raise ValueError("此名称为已移除文件夹保留")
                return rename_new(src, name, src, new)
            if operation == "remove":
                if TRASH in loc["parts"]:
                    raise ValueError("该项目已在已移除文件夹中")
                root = self.roots[loc["root"]]
                try:
                    os.mkdir(TRASH, dir_fd=root)
                except FileExistsError:
                    pass
                with child(root, TRASH, DIRECTORY) as dst:
                    try:
                        rename_new(src, name, dst, name)
                    except FileExistsError:
                        # Keep the original basename intact even for names at NAME_MAX.
                        sub = uuid.uuid4().hex
                        os.mkdir(sub, dir_fd=dst)
                        with child(dst, sub, DIRECTORY) as collision:
                            rename_new(src, name, collision, name)
                return
            with self.directory(args.get("to")) as (dst, target):
                same = os.path.samestat(os.fstat(src), os.fstat(dst))
                if same and operation == "copy" and args.get("duplicate") is True:
                    return copy_new(src, name, dst, target, os.path.join(path, name), duplicate=True, report=report)
                if same:
                    raise ValueError("两个窗格位于同一目录")
                try:
                    existing = os.stat(name, dir_fd=dst, follow_symlinks=False)
                except FileNotFoundError:
                    existing = None
                policy = args.get("conflict")
                replace = duplicate = False
                if existing is not None:
                    source = os.stat(name, dir_fd=src, follow_symlinks=False)
                    allowed = stat.S_ISREG(source.st_mode) and stat.S_ISREG(existing.st_mode) and not os.path.samestat(source, existing)
                    duplicate = policy == "keep"
                    replace = policy == "replace" and allowed
                    if replace and args.get("revision") != revision(existing):
                        raise ValueError("目标文件已变化，请重新核对")
                    if not (duplicate or replace):
                        raise NameConflict(allowed, existing)
                if operation == "move":
                    if duplicate:
                        stem, ext = os.path.splitext(name)
                        return publish_numbered(src, name, dst, stem + " 副本", ext)
                    if replace:
                        return os.replace(name, name, src_dir_fd=src, dst_dir_fd=dst)
                    return rename_new(src, name, dst, name)
                if operation == "copy":
                    return copy_new(src, name, dst, target, os.path.join(path, name), duplicate, report, revision(existing) if replace else None)
                raise ValueError("未知操作")
