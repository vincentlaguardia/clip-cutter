"""Clip Cutter: a small local app that saves part of a YouTube video.

Runs only on this computer (127.0.0.1) and uses yt-dlp + ffmpeg to do the work.
"""
import errno, hmac, json, os, re, secrets, shutil, signal, subprocess, sys, tempfile
import threading, time, urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

HERE = Path(__file__).resolve().parent
DEFAULT_OUT = Path.home() / "Movies" / "Clip Cutter"
WORK = HERE / "working"        # unfinished downloads live here, not in the save folder
SETTINGS = HERE / "settings.json"
PORTS = range(47653, 47663)
APP_ID = "clip-cutter"
IDLE_SECONDS = 90
os.environ["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + os.environ.get("PATH", "/usr/bin:/bin")

cond = threading.Condition()
jobs = []          # newest last; each is a dict, keys starting with _ stay private
state = {"rev": 0, "clients": 0, "last_seen": time.time(), "update": None,
         "out": DEFAULT_OUT, "choosing": False, "folder_error": None}
slots = threading.Semaphore(2)


def changed():
    with cond:
        state["rev"] += 1
        cond.notify_all()


def edit(job, **kw):
    with cond:
        job.update(kw)
    changed()


def snapshot():
    return {"jobs": [{k: v for k, v in j.items() if k[0] != "_"} for j in reversed(jobs)],
            "update": state["update"], "folder": nice_path(state["out"]),
            "choosing": state["choosing"], "folder_error": state["folder_error"]}


def nice_path(p):
    try:
        return " > ".join(Path(p).relative_to(Path.home()).parts) or "Home folder"
    except ValueError:
        parts = Path(p).parts[1:]
        return " > ".join(parts[1:] if parts[:1] == ("Volumes",) else parts) or "/"


BLOCKED = ("macOS isn't letting Clip Cutter save there. Pick another folder, or allow it in "
           "System Settings > Privacy & Security > Files and Folders.")


def check_folder(out):
    """Raise a readable error unless we can really save into this folder."""
    if out == DEFAULT_OUT:
        out.mkdir(parents=True, exist_ok=True)
    if not out.is_dir():
        raise ValueError(f"The folder {nice_path(out)} can't be found. Click Browse to pick another one.")
    try:
        fd, probe = tempfile.mkstemp(prefix=".clip-cutter-", dir=out)
        os.close(fd)
        os.unlink(probe)
    except OSError:
        raise ValueError(BLOCKED)


PICKER = ["-e", "on run argv", "-e", "activate",
          "-e", 'if (count of argv) > 0 then', "-e",
          'set f to choose folder with prompt "Save clips to:" default location (POSIX file (item 1 of argv))',
          "-e", "else", "-e", 'set f to choose folder with prompt "Save clips to:"', "-e", "end if",
          "-e", "return POSIX path of f", "-e", "end run"]


def choose_folder():
    error = None
    try:
        here = [str(state["out"])] if state["out"].is_dir() else []
        r = subprocess.run(["osascript", *PICKER, *here], stdin=subprocess.DEVNULL,
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        picked = r.stdout.decode("utf-8", "replace").rstrip("\n")
        if r.returncode == 0 and picked:
            out = Path(picked)
            check_folder(out)
            state["out"] = out
            SETTINGS.write_text(json.dumps({"folder": str(out)}), "utf-8")
        elif b"-128" not in r.stderr:      # -128 means the person clicked Cancel
            error = "The folder picker couldn't open. Try again."
    except ValueError as e:
        error = str(e)
    except OSError:
        error = "That folder couldn't be saved as your choice. Try again."
    state["choosing"], state["folder_error"] = False, error
    changed()


def load_settings():
    try:
        folder = json.loads(SETTINGS.read_text("utf-8"))["folder"]
        if os.path.isabs(folder):
            state["out"] = Path(folder)
    except (OSError, ValueError, KeyError, TypeError):
        pass


def stamp(sec):
    t = int(round(sec * 10))
    h, rest = divmod(t, 36000)
    m, rest = divmod(rest, 600)
    s, d = divmod(rest, 10)
    sec_text = f"{s:02d}" + (f".{d}" if d else "") + "s"
    return (f"{h}h{m:02d}m" if h else f"{m}m") + sec_text


def clean_name(text):
    text = re.sub(r"[\x00-\x1f\x7f]", " ", text)
    text = re.sub(r'[/\\:*?"<>|]', "-", text)
    text = re.sub(r"\s+", " ", text).strip(" .")
    while len(text.encode()) > 180:
        text = text[:-1]
    return text.strip(" .")


def build_command(job, folder):
    cmd = ["yt-dlp", "--ignore-config", "--no-playlist", "--color", "never", "--newline",
           "--download-sections", f"*{job['start']}-{job['end']}",
           "--print-to-file", "%(title)s", os.path.join(folder, "title.txt"),
           "-o", os.path.join(folder, "clip.%(ext)s")]
    q = job["quality"]
    if q in ("wav", "mp3"):
        cmd += ["-f", "ba/b", "-S", "proto", "-x", "--audio-format", q, "--audio-quality", "0",
                # Decode while cutting, so sound starts exactly on time.
                "--force-keyframes-at-cuts", "--downloader-args", "ffmpeg_o:-c:a pcm_s16le -f wav"]
    else:
        # Same resolution first, then plain https over the slow streaming variants.
        size = {"1080": "res:1080,", "720": "res:720,", "best": "res,"}[q]
        cmd += ["-f", "bv+ba/b", "-S", size + "fps,hdr:sdr,proto,vcodec:h264,acodec:aac",
                "--merge-output-format", "mp4"]
        if job["exact"]:
            cmd += ["--force-keyframes-at-cuts", "--downloader-args",
                    "ffmpeg_o:-c:v libx264 -preset veryfast -crf 18 -pix_fmt yuv420p "
                    "-c:a aac -b:a 256k -movflags +faststart"]
    return cmd + ["--", "https://www.youtube.com/watch?v=" + job["video"]]


FRIENDLY = [
    (r"not a bot", "YouTube asked for proof that you're not a robot. Wait a while and try again."),
    (r"confirm your age|age-restricted", "This video is age-restricted, so it can't be saved without signing in."),
    (r"Private video", "This video is private."),
    (r"members-only|join this channel", "This video is for channel members only."),
    (r"Video unavailable|has been removed|not available", "YouTube says this video isn't available."),
    (r"live event will begin|Premieres in", "This video hasn't started yet."),
    (r"DRM", "This video is copy-protected and can't be saved."),
    (r"resolve|Network is unreachable|timed out|Connection refused|not connected",
     "Couldn't reach YouTube. Check your internet connection and try again."),
    (r"No space left", "Your disk is full. Free up some space and try again."),
    (r"403|Forbidden|Requested format|Unable to extract|nsig|challenge|Sign in",
     "YouTube refused the download. This usually means the downloader is out of date: "
     "click Update downloader below, then try again."),
]


def explain(log):
    errors = "\n".join(l for l in log if "ERROR" in l or "rror" in l) or "\n".join(log[-5:])
    for pattern, message in FRIENDLY:
        if re.search(pattern, errors, re.I):
            return message
    last = re.sub(r"^ERROR:\s*(\[[^\]]*\]\s*)?", "", errors.strip().splitlines()[-1]) if errors.strip() else ""
    return "The download didn't finish. " + (last[:240] or "Try updating the downloader below.")


def read_pieces(stream):
    """ffmpeg redraws its progress with \\r, so split on both \\r and \\n."""
    buf = b""
    while True:
        chunk = os.read(stream.fileno(), 4096)
        if not chunk:
            break
        parts = re.split(rb"[\r\n]", buf + chunk)
        buf = parts.pop()
        for p in parts:
            if p.strip():
                yield p.decode("utf-8", "replace")
    if buf.strip():
        yield buf.decode("utf-8", "replace")


def place(folder, job):
    made = [p for p in Path(folder).iterdir()
            if p.stem == "clip" and p.suffix in (".mp4", ".wav", ".mp3", ".mkv", ".webm", ".m4a")]
    if not made or made[0].stat().st_size == 0:
        return None
    title = job["name"]
    if not title:
        try:
            title = Path(folder, "title.txt").read_text("utf-8").splitlines()[0]
        except (OSError, IndexError):
            title = "Clip"
        title = clean_name(title)[:110].strip() + f" {stamp(job['start'])} to {stamp(job['end'])}"
    base = clean_name(title) or "Clip"
    out = job["_out"]
    n, dest = 1, out / (base + made[0].suffix)
    while True:                          # claim a name nobody else is using
        try:
            os.close(os.open(dest, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o644))
            break
        except FileExistsError:
            n += 1
            dest = out / f"{base} {n}{made[0].suffix}"
    try:
        shutil.move(str(made[0]), str(dest))
    except BaseException:
        dest.unlink()
        raise
    return dest


def run_job(job):
    with slots:
        if job["status"] == "cancelled":
            return
        folder, log = None, []
        try:
            check_folder(job["_out"])
            WORK.mkdir(exist_ok=True)
            folder = tempfile.mkdtemp(dir=WORK)
            proc = subprocess.Popen(build_command(job, folder), stdin=subprocess.DEVNULL,
                                    stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                    start_new_session=True)
            job["_proc"] = proc
            if job["status"] == "cancelled":
                stop(job)
            else:
                edit(job, status="finding")
            length = job["end"] - job["start"]
            for line in read_pieces(proc.stdout):
                hit = re.search(r"time=(\d+):(\d+):([\d.]+)", line)
                if hit and "size=" in line:
                    done = int(hit[1]) * 3600 + int(hit[2]) * 60 + float(hit[3])
                    if job["status"] in ("finding", "saving"):
                        edit(job, status="saving", percent=min(99, round(100 * done / length)))
                    continue
                log.append(line)
                del log[:-200]
                if job["status"] == "finding" and line.startswith("[download] Destination"):
                    edit(job, status="saving")
            code = proc.wait()
            if job["status"] == "cancelled":
                return
            dest = place(folder, job) if code == 0 else None
            if dest:
                edit(job, status="done", percent=100, file=dest.name,
                     megabytes=round(dest.stat().st_size / 1e6, 1), _path=str(dest))
            else:
                edit(job, status="failed", error=explain(log))
        except FileNotFoundError:
            edit(job, status="failed", error="yt-dlp isn't installed. Run the Clip Cutter installer again.")
        except ValueError as e:
            edit(job, status="failed", error=str(e))
        except OSError as e:
            edit(job, status="failed", error="Your disk is full. Free up some space and try again."
                 if e.errno == errno.ENOSPC else BLOCKED if e.errno in (errno.EPERM, errno.EACCES)
                 else f"The clip couldn't be saved: {e.strerror}")
        except Exception as e:
            edit(job, status="failed", error=f"Something went wrong: {e}")
        finally:
            try:
                (HERE / "last-download.log").write_text("\n".join(log), "utf-8")
            except OSError:
                pass
            if folder:
                shutil.rmtree(folder, ignore_errors=True)


def stop(job):
    proc = job.get("_proc")
    if proc and proc.poll() is None:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass


def run_update():
    try:
        r = subprocess.run(["brew", "upgrade", "yt-dlp"], stdin=subprocess.DEVNULL, timeout=1200,
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        v = subprocess.run(["yt-dlp", "--version"], stdout=subprocess.PIPE).stdout.decode().strip()
        text = f"Downloader is up to date (version {v})." if r.returncode == 0 else \
            "The update didn't work. In Terminal, run: brew upgrade yt-dlp"
    except Exception:
        text = "The update didn't work. In Terminal, run: brew upgrade yt-dlp"
    state["update"] = {"busy": False, "text": text}
    changed()


def new_job(d):
    video = str(d.get("video", ""))
    if not re.fullmatch(r"[\w-]{11}", video, re.A):
        raise ValueError("That doesn't look like a YouTube link.")
    start, end = round(float(d["start"]), 1), round(float(d["end"]), 1)
    if not (0 <= start < end < 360000):
        raise ValueError("The end has to come after the start.")
    quality = d.get("quality")
    if quality not in ("1080", "720", "best", "wav", "mp3"):
        raise ValueError("Pick a format.")
    name = clean_name(str(d.get("name") or "")[:200])
    return {"id": secrets.token_hex(6), "video": video, "start": start, "end": end,
            "quality": quality, "exact": bool(d.get("exact", True)), "name": name,
            "title": name or str(d.get("title") or "")[:200] or "YouTube video",
            "status": "waiting", "percent": 0, "error": None, "file": None, "_out": state["out"]}


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def reply(self, code, body, kind="application/json"):
        data = body if isinstance(body, bytes) else json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Frame-Options", "DENY")
        self.end_headers()
        self.wfile.write(data)

    def host_ok(self):
        # Only answer to our own address, so other websites can't reach the app.
        port = self.server.server_address[1]
        return self.headers.get("Host") in (f"localhost:{port}", f"127.0.0.1:{port}")

    def do_GET(self):
        if not self.host_ok():
            return self.reply(403, {"error": "forbidden"})
        path, _, query = self.path.partition("?")
        if path == "/":
            html = (HERE / "index.html").read_text("utf-8").replace("__TOKEN__", TOKEN)
            return self.reply(200, html.encode(), "text/html; charset=utf-8")
        if path == "/ping":
            return self.reply(200, {"app": APP_ID})
        if path == "/events" and hmac.compare_digest(query.encode(), TOKEN.encode()):
            return self.events()
        self.reply(404, {"error": "not found"})

    def events(self):
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Connection", "close")
        self.end_headers()
        self.close_connection = True
        with cond:
            state["clients"] += 1
        seen = -1
        try:
            while True:
                with cond:
                    if state["rev"] == seen:
                        cond.wait(15)
                    fresh, seen = state["rev"] != seen, state["rev"]
                    data = json.dumps(snapshot())
                self.wfile.write(f"data: {data}\n\n".encode() if fresh else b": still here\n\n")
                self.wfile.flush()
        except OSError:
            pass
        finally:
            with cond:
                state["clients"] -= 1
                state["last_seen"] = time.time()

    def do_POST(self):
        size = int(self.headers.get("Content-Length") or 0)
        if size > 20000:
            self.close_connection = True
            return self.reply(413, {"error": "too large"})
        raw = self.rfile.read(size)
        if not self.host_ok() or not hmac.compare_digest(
                (self.headers.get("X-Token") or "").encode(), TOKEN.encode()):
            return self.reply(403, {"error": "forbidden"})
        try:
            d = json.loads(raw or b"{}")
            job = next((j for j in jobs if j["id"] == d.get("job")), None)
            if self.path == "/clip":
                job = new_job(d)
                with cond:
                    jobs.append(job)
                changed()
                threading.Thread(target=run_job, args=(job,), daemon=True).start()
            elif self.path == "/cancel" and job:
                if job["status"] in ("waiting", "finding", "saving"):
                    edit(job, status="cancelled")
                    stop(job)
            elif self.path == "/remove" and job:
                if job["status"] in ("done", "failed", "cancelled"):
                    with cond:
                        jobs.remove(job)
                    changed()
            elif self.path == "/reveal" and job and job.get("_path"):
                if not os.path.exists(job["_path"]):
                    raise ValueError("That file has been moved or deleted.")
                subprocess.run(["open", "-R", job["_path"]])
            elif self.path == "/folder":
                check_folder(state["out"])
                subprocess.run(["open", str(state["out"])])
            elif self.path == "/choose":
                with cond:
                    start, state["choosing"] = not state["choosing"], True
                    state["folder_error"] = None
                if start:
                    changed()
                    threading.Thread(target=choose_folder, daemon=True).start()
            elif self.path == "/update":
                if not (state["update"] or {}).get("busy"):
                    state["update"] = {"busy": True, "text": "Updating the downloader. This can take a few minutes."}
                    changed()
                    threading.Thread(target=run_update, daemon=True).start()
            else:
                return self.reply(404, {"error": "That clip is no longer in the list."})
            self.reply(200, {"ok": True})
        except (ValueError, KeyError, TypeError, AttributeError) as e:
            text = str(e) if type(e) is ValueError else "Check the start and end times."
            self.reply(400, {"error": text})


def idle_watch():
    while True:
        time.sleep(5)
        busy = any(j["status"] in ("waiting", "finding", "saving") for j in jobs)
        busy = busy or (state["update"] or {}).get("busy")
        if busy or state["clients"]:
            state["last_seen"] = time.time()
        elif time.time() - state["last_seen"] > IDLE_SECONDS:
            os._exit(0)


def load_token():
    f = HERE / "token"
    try:
        t = f.read_text().strip()
        if len(t) >= 32:
            return t
    except OSError:
        pass
    t = secrets.token_urlsafe(32)
    fd = os.open(f, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as h:
        h.write(t)
    return t


def running_port():
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    for p in PORTS:
        try:
            with opener.open(f"http://127.0.0.1:{p}/ping", timeout=0.7) as r:
                if json.loads(r.read()).get("app") == APP_ID:
                    return p
        except Exception:
            pass
    return None


def serve():
    load_settings()
    for p in PORTS:
        try:
            server = ThreadingHTTPServer(("127.0.0.1", p), Handler)
            break
        except OSError:
            continue
    else:
        sys.exit("No free port")
    shutil.rmtree(WORK, ignore_errors=True)
    server.daemon_threads = True
    threading.Thread(target=idle_watch, daemon=True).start()
    server.serve_forever()


def launch():
    port = running_port()
    if not port:
        with open(HERE / "server.log", "ab") as log:
            subprocess.Popen([sys.executable, str(HERE / "server.py"), "--serve"], cwd=str(HERE),
                             stdin=subprocess.DEVNULL, stdout=log, stderr=log, start_new_session=True)
        for _ in range(40):
            time.sleep(0.25)
            port = running_port()
            if port:
                break
        else:
            sys.exit("Clip Cutter could not start. Run the installer again.")
    subprocess.run(["open", f"http://localhost:{port}/"])


if __name__ == "__main__":
    if "--serve" in sys.argv:
        TOKEN = load_token()
        serve()
    else:
        launch()
