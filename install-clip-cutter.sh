#!/bin/bash
# Clip Cutter installer. Paste this into Terminal:
#   bash <(curl -fsSL https://raw.githubusercontent.com/vincentlaguardia/clip-cutter/main/install-clip-cutter.sh)
# It installs everything Clip Cutter needs: Homebrew, yt-dlp and ffmpeg, if they are missing.
# It puts "Clip Cutter" in your personal Applications folder. Run it again to repair or update.
# To remove it: delete ~/Applications/Clip Cutter.app and ~/Library/Application Support/Clip Cutter
set -e
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
[ "$(uname)" = "Darwin" ] || { echo "This installer is for a Mac."; exit 1; }
if ! command -v brew >/dev/null; then
  echo "First, installing Homebrew, which Clip Cutter uses to get its video tools."
  echo "It will ask for your Mac password. Nothing shows while you type it."
  /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)" || true
  command -v brew >/dev/null || { echo "Homebrew didn't install, so Clip Cutter can't continue. Try again, or see https://brew.sh"; exit 1; }
fi
for tool in yt-dlp ffmpeg; do
  command -v "$tool" >/dev/null || { echo "Installing $tool..."; brew install "$tool"; }
done

SUPPORT="$HOME/Library/Application Support/Clip Cutter"
APP="$HOME/Applications/Clip Cutter.app"
mkdir -p "$SUPPORT" "$HOME/Applications"
pkill -f "Clip Cutter/server.py" 2>/dev/null || true

cat > "$SUPPORT/server.py" <<'CLIPCUTTER_EOF'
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
CLIPCUTTER_EOF

cat > "$SUPPORT/index.html" <<'CLIPCUTTER_EOF'
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Clip Cutter</title>
<link rel="icon" href="data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAACAAAAAgCAYAAABzenr0AAABmUlEQVR4XuWXsU6EQBCGV2PEwENIT2VnztKO0mhNZX1WvINU1lpxiZVX0xgTGmkstKGz4CUgsTCa2WRxWdjZAfZOE/+EXLgbZr4ZZmf3GPvv2oECuK77tY1CNE3D48naEzd1XW+UwfO8Qf8tAOj48Iw5jsOcg/3hz4m/ZcW9NrkOgE2dnh9xdy+P76jbXZtBp2hjFXhav7avElMH4Hq1nJKEIlhQH/z6ZIw1Bo+9CoRhaAHiR1mW/Z0egHmjzhxjE14Uz2gGMD/KskRt5FkDtjKEEQCEQcCA8X0fhUiShINWVcWCIOhMRBKACWKOyAAYBFYFaGpd9qBRAJh0EFjw0QAPi5M51R4UuQKU4GoV5Ox1IgFQggvJEKLr4zieDjAmuKw0TUmvi1SBKYqiiPRYby8wzW5M6pITUxKGj04dgDzPSdQ2ZfVQenNZcLaru0XLqH6nHkx7p9Qxgk1FBJADy0GGbIZOx6MFjm+Xb3x7FZe4F84oNlZWASUjnY0VgDmyAkD5Z6Wzsd6EaqlNTTgLACRnpnvPFJtf0zcly8wt7YJDHwAAAABJRU5ErkJggg==">
<style>
/* Windows 95 on a teal desktop. Raised = light top-left; sunken = the reverse. */
:root{--desk:#377e7f;--face:#c0c0c0;--ink:#0a0a0a;--soft:#3c3c3c;--grey:#808080;--lit:#dfdfdf;--focus:#2a5cc8;--bad:#a00000;
 --title:linear-gradient(90deg,#371e51,#cabadb 90%);
 --up:inset -1px -1px #0a0a0a,inset 1px 1px #fff,inset -2px -2px #808080,inset 2px 2px #dfdfdf;
 --down:inset -1px -1px #fff,inset 1px 1px #808080,inset -2px -2px #dfdfdf,inset 2px 2px #0a0a0a;
 --press:inset 1px 1px #0a0a0a,inset -1px -1px #fff,inset 2px 2px #808080,inset -2px -2px #dfdfdf}
*{box-sizing:border-box;border-radius:0}
body{margin:0;min-height:100vh;background:var(--desk);color:var(--ink);font:14px/1.4 Tahoma,"MS Sans Serif",Geneva,Verdana,sans-serif}
main{max-width:820px;margin:0 auto;padding:24px 16px 48px;display:grid;gap:20px;grid-template-columns:minmax(0,1fr)}
.win{background:var(--face);box-shadow:var(--up);padding:3px}
.bar95{background:var(--title);color:#fff;display:flex;align-items:center;gap:6px;height:26px;padding:0 4px 0 6px}
.bar95 h1,.bar95 h2{font-size:14px;font-weight:700;margin:0;flex:1}
.bar95 img{width:16px;height:16px}
.bar95 button{color:var(--ink);min-width:0;width:20px;height:18px;padding:0;font-size:13px;line-height:1;font-weight:700}
.in{padding:14px 13px}
input,select,button{font:inherit;color:inherit;border:0}
input[type=text],input[type=url],select,.path{background:#fff;box-shadow:var(--down);padding:6px 8px;width:100%;height:32px;min-width:0}
select{appearance:none;-webkit-appearance:none;padding-right:30px;background:#fff url("data:image/svg+xml,<svg xmlns='http://www.w3.org/2000/svg' width='22' height='28'><path fill='%23c0c0c0' d='M0 0h22v28H0z'/><path fill='%23fff' d='M0 0h22v1H1v27H0z'/><path fill='%230a0a0a' d='M22 0v28H0v-1h21V0z'/><path fill='%23808080' d='M21 1v26H1v-1h19V1z'/><path d='M7 12h7v1H7zM8 13h5v1H8zM9 14h3v1H9zM10 15h1v1h-1z'/></svg>") right 2px center no-repeat}
button{cursor:pointer;background:var(--face);box-shadow:var(--up);padding:0 14px;height:32px;min-width:76px;flex:none;white-space:nowrap}
button:active:not(:disabled){box-shadow:var(--press);padding-top:2px}
button:disabled{color:var(--grey);text-shadow:1px 1px #fff;cursor:default}
input:focus-visible,select:focus-visible{outline:2px solid var(--focus);outline-offset:1px}
button:focus-visible{outline:1px dotted #0a0a0a;outline-offset:-6px}
.bar95 button:focus-visible{outline-offset:-4px}
.mark:focus-visible{outline:2px solid var(--focus);outline-offset:2px}
.link{display:grid;grid-template-columns:auto minmax(0,1fr);gap:6px 10px;align-items:center;margin-bottom:12px}
.link p{grid-column:2;margin:0;color:var(--bad)}
.screen{background:#000;box-shadow:0 0 0 1px #0a0a0a,0 0 0 2px #808080,1px 1px 0 2px #fff;margin:2px;aspect-ratio:16/9;max-height:52vh;position:relative;display:grid;place-items:center;color:#fff;text-align:center}
.screen iframe,.screen #player{position:absolute;inset:0;width:100%;height:100%;border:0}
.screen p{max-width:36ch;padding:20px;margin:0}
.tape{position:relative;height:58px;background:#371e51;box-shadow:var(--down);touch-action:none;cursor:pointer;margin:22px 0 42px}
.tape.off{opacity:.45;pointer-events:none}
.piece{position:absolute;top:2px;bottom:2px;background:#89759e;pointer-events:none}
.head{position:absolute;top:2px;bottom:2px;width:2px;margin-left:-1px;background:#fff;pointer-events:none}
.mark{position:absolute;top:-9px;bottom:-9px;width:32px;cursor:ew-resize;touch-action:none}
#m0{margin-left:-27px} #m1{margin-left:-5px}
.mark svg{width:100%;height:100%;display:block;overflow:visible}
.mark path{stroke:#ffc917;stroke-width:5;stroke-linecap:round;fill:none}
.ends{position:absolute;top:calc(100% + 9px);left:0;right:0;display:flex;justify-content:space-between;align-items:flex-start;color:var(--soft);pointer-events:none}
.ends button{pointer-events:auto;height:24px;padding:0 10px;margin-top:2px;color:var(--ink)}
.times{display:grid;grid-template-columns:1fr 1fr auto;gap:14px;align-items:end}
.time label,.opts>div>label{display:block;margin-bottom:4px}
.time div,.pick{display:flex;gap:6px}
.time input{font-variant-numeric:tabular-nums}
.time button{padding:0 10px}
.opts{display:grid;grid-template-columns:1fr 1fr;gap:14px;margin-top:14px}
.opts>.wide{grid-column:1/-1}
.path{background:var(--face);overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.check{display:flex;gap:9px;align-items:flex-start}
.check input{appearance:none;-webkit-appearance:none;flex:none;width:17px;height:17px;margin:1px 0 0;background:#fff;box-shadow:var(--down)}
.check input:checked{background:#fff url("data:image/svg+xml,<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 17 17'><path d='M4 7v3l3 3 6-6V4L7 10z'/></svg>")}
.go{display:flex;align-items:center;gap:12px;margin-top:16px;flex-wrap:wrap}
.go .main{font-weight:700;padding:0 22px;height:36px;outline:1px solid #0a0a0a}
.go .main:focus-visible{outline:1px dotted #0a0a0a;outline-offset:-6px}
.go p{margin:0;color:var(--bad);font-weight:700}
ul,.empty{list-style:none;margin:0 0 12px;padding:3px;background:#fff;box-shadow:var(--down)}
.empty{padding:14px 12px;color:var(--soft)}
li{padding:9px 9px;display:grid;grid-template-columns:minmax(0,1fr) auto;gap:2px 14px;align-items:center}
li+li{border-top:1px solid var(--face)}
li strong{overflow-wrap:anywhere} li span{color:var(--soft)} li .err{color:var(--bad)}
li .acts{grid-row:1/3;grid-column:2;display:flex;gap:6px;align-items:center}
li .acts button{height:28px;padding:0 10px;min-width:62px}
.bar{grid-column:1/-1;height:20px;padding:3px;margin-top:5px;background:var(--face);box-shadow:inset 1px 1px #808080,inset -1px -1px #fff}
.bar i{display:block;height:100%;background:repeating-linear-gradient(90deg,#604977 0 9px,transparent 9px 11px)}
footer{display:flex;gap:8px 10px;flex-wrap:wrap;align-items:center}
.gone{position:fixed;inset:0;z-index:9;display:grid;place-items:center;background:rgb(55 126 127/.7)}
.gone .win{width:min(400px,92vw)} .gone p{margin:0;padding:20px 16px}
[hidden]{display:none!important}
@media(max-width:700px){.times>button{justify-self:start}.times,.opts,.link{grid-template-columns:minmax(0,1fr)}.link p{grid-column:1}li{grid-template-columns:1fr}li .acts{grid-row:auto;grid-column:1;margin-top:5px}}
</style>
</head>
<body>
<div class="gone" id="gone" role="alert" hidden><div class="win"><div class="bar95"><h2>Clip Cutter</h2></div><p>Clip Cutter has stopped. Open it again from its icon.</p></div></div>
<main>
<section class="win">
<div class="bar95"><img src="data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAACAAAAAgCAYAAABzenr0AAABmUlEQVR4XuWXsU6EQBCGV2PEwENIT2VnztKO0mhNZX1WvINU1lpxiZVX0xgTGmkstKGz4CUgsTCa2WRxWdjZAfZOE/+EXLgbZr4ZZmf3GPvv2oECuK77tY1CNE3D48naEzd1XW+UwfO8Qf8tAOj48Iw5jsOcg/3hz4m/ZcW9NrkOgE2dnh9xdy+P76jbXZtBp2hjFXhav7avElMH4Hq1nJKEIlhQH/z6ZIw1Bo+9CoRhaAHiR1mW/Z0egHmjzhxjE14Uz2gGMD/KskRt5FkDtjKEEQCEQcCA8X0fhUiShINWVcWCIOhMRBKACWKOyAAYBFYFaGpd9qBRAJh0EFjw0QAPi5M51R4UuQKU4GoV5Ox1IgFQggvJEKLr4zieDjAmuKw0TUmvi1SBKYqiiPRYby8wzW5M6pITUxKGj04dgDzPSdQ2ZfVQenNZcLaru0XLqH6nHkx7p9Qxgk1FBJADy0GGbIZOx6MFjm+Xb3x7FZe4F84oNlZWASUjnY0VgDmyAkD5Z6Wzsd6EaqlNTTgLACRnpnvPFJtf0zcly8wt7YJDHwAAAABJRU5ErkJggg==" alt=""><h1>Clip Cutter</h1><button type="button" id="shut" aria-label="Close video" title="Close video" hidden>&#215;</button></div>
<div class="in">
<div class="link">
  <label for="url">YouTube link:</label>
  <input type="url" id="url" placeholder="Paste a link here" autocomplete="off" spellcheck="false" autofocus>
  <p id="urlerr" role="alert" hidden></p>
</div>
<div class="screen" id="screen"><p id="note">Paste a YouTube link above and the video plays here.</p></div>
<div class="tape off" id="tape">
  <div class="piece" id="piece"></div><div class="head" id="head" hidden></div>
  <div class="mark" id="m0" role="slider" tabindex="0" aria-label="Start"><svg viewBox="0 0 32 76" preserveAspectRatio="none"><path d="M29 3C28 24 26 48 25 73"/></svg></div>
  <div class="mark" id="m1" role="slider" tabindex="0" aria-label="End"><svg viewBox="0 0 32 76" preserveAspectRatio="none"><path d="M6 3C6 28 4 50 3 73"/></svg></div>
  <div class="ends"><span id="from"></span><button type="button" id="zoom" hidden></button><span id="total"></span></div>
</div>
<form id="form">
<div class="times">
  <div class="time"><label for="t0">Start</label><div><input type="text" id="t0" value="0:00" autocomplete="off"><button type="button" id="b0" disabled>Mark start here</button></div></div>
  <div class="time"><label for="t1">End</label><div><input type="text" id="t1" placeholder="1:09:15" autocomplete="off"><button type="button" id="b1" disabled>Mark end here</button></div></div>
  <button type="button" id="test" disabled>Play the clip</button>
</div>
<div class="opts">
  <div><label for="quality">Save as</label><select id="quality">
    <option value="1080">Video, up to 1080p (MP4)</option><option value="best">Video, highest resolution available (MP4)</option>
    <option value="720">Video, 720p, smaller file (MP4)</option><option value="wav">Sound only (WAV)</option><option value="mp3">Sound only (MP3)</option></select></div>
  <div><label for="name">File name</label><input type="text" id="name" placeholder="Uses the video title" autocomplete="off" maxlength="150"></div>
  <div class="wide"><label for="browse">Save to</label><div class="pick"><div class="path" id="path"></div><button type="button" id="browse" aria-describedby="path">Browse...</button></div></div>
  <label class="check wide" id="exactrow"><input type="checkbox" id="exact" checked><span>Cut on the exact moment. Turn off to keep the original quality untouched, but the clip may start a few seconds early.</span></label>
</div>
<div class="go"><button class="main" id="go">Download clip</button><span id="len"></span><p id="err" role="alert"></p></div>
</form>
</div></section>
<section class="win">
<div class="bar95"><h2>Your clips</h2><button type="button" id="mini" aria-label="Minimize" title="Minimize" aria-expanded="true" aria-controls="clips">_</button></div>
<div class="in" id="clips">
<p class="empty" id="empty">Clips you download show up here.</p>
<ul id="list" hidden></ul>
<footer><button type="button" id="folder">Open folder</button><button type="button" id="update">Update downloader</button><span id="upd" role="status"></span></footer>
</div></section>
</main>
<script>
const TOKEN="__TOKEN__",$=id=>document.getElementById(id);
let video=null,player=null,ready=false,dur=0,S=0,E=null,stopAt=null,title="",loadNo=0,A=0,B=0,zoomed=false,folderErr=null;
const r1=x=>Math.round(x*10)/10;
function fmt(x){let t=Math.round(x*10),d=t%10,s=Math.floor(t/10),h=Math.floor(s/3600),m=Math.floor(s/60)%60;s%=60;
  return (h?h+":"+String(m).padStart(2,"0"):m)+":"+String(s).padStart(2,"0")+(d?"."+d:"")}
function parse(v){v=v.trim().toLowerCase();let m;
  if(/^\d+(\.\d+)?$/.test(v))return r1(+v);
  if(/^\d+(:\d{1,2}){1,2}(\.\d+)?$/.test(v))return r1(v.split(":").reduce((a,b)=>a*60+ +b,0));
  if(v&&(m=v.match(/^(?:(\d+)h)?\s*(?:(\d+)m)?\s*(?:(\d+(?:\.\d+)?)s?)?$/)))return r1((+m[1]||0)*3600+(+m[2]||0)*60+(+m[3]||0));
  return null}
function readLink(v){try{const u=new URL(/^https?:/i.test(v)?v:"https://"+v),h=u.hostname.replace(/^(www|m|music)\./,"");let id=null;
  if(h==="youtu.be")id=u.pathname.slice(1).split("/")[0];
  else if(h==="youtube.com"||h==="youtube-nocookie.com")id=u.searchParams.get("v")||(u.pathname.match(/^\/(?:shorts|embed|live|v)\/([^/]+)/)||[])[1];
  if(!/^[\w-]{11}$/.test(id||""))return null;
  return{id,t:parse(u.searchParams.get("t")||u.searchParams.get("start")||"")||0}}catch{return null}}
async function post(path,body={}){let r;
  try{r=await fetch(path,{method:"POST",headers:{"X-Token":TOKEN,"Content-Type":"application/json"},body:JSON.stringify(body)})}
  catch{throw Error("Clip Cutter has stopped. Open it again from its icon.")}
  const d=await r.json();if(!r.ok)throw Error(d.error);return d}

/* preview player */
let api;
function loadApi(){return api||(api=new Promise((ok,no)=>{window.onYouTubeIframeAPIReady=ok;const s=document.createElement("script");
  s.src="https://www.youtube.com/iframe_api";s.onerror=()=>{api=null;no()};document.head.append(s)}))}
function note(t){$("screen").innerHTML="";const p=document.createElement("p");p.textContent=t;$("screen").append(p)}
const blocked="This video can't be previewed here. You can still download from it: type the start and end times below.";
async function open(id,t){const n=++loadNo;video=id;title="";ready=false;dur=0;stopAt=null;S=t;E=null;$("t1").value="";
  try{player&&player.destroy()}catch{}player=null;note("Loading the video.");draw();
  try{await loadApi()}catch{if(n===loadNo)note(blocked);return}
  if(n!==loadNo)return;
  $("screen").innerHTML='<div id="player"></div>';
  player=new YT.Player("player",{videoId:id,playerVars:{start:Math.floor(t),rel:0,playsinline:1},events:{
    onReady(){if(n===loadNo){ready=true;draw()}},
    onError(){if(n===loadNo){ready=false;try{player.destroy()}catch{}player=null;note(blocked);draw()}}}})}
setInterval(()=>{if(!ready||!player)return;let now=0;
  try{now=player.getCurrentTime()||0;const d=player.getDuration()||0;title=(player.getVideoData()||{}).title||title;
    if(d&&Math.abs(d-dur)>.5){dur=d;view(small());draw()}}catch{return}
  if(dur){$("head").hidden=now<A||now>B;$("head").style.left=100*(now-A)/(B-A)+"%"}
  if(stopAt!==null&&now>=stopAt){player.pauseVideo();stopAt=null}},100);

/* The tape shows A to B: the whole video, or just around the clip when it is short. */
function view(z){zoomed=!!z&&dur>0&&E!==null&&E>S;
  if(zoomed){const pad=Math.max(5,E-S);A=Math.max(0,S-pad);B=Math.min(dur,E+pad)}else{A=0;B=dur}}
const small=()=>dur>0&&E!==null&&E>S&&(E-S)/dur<.15;
$("zoom").onclick=()=>{view(!zoomed);draw()};

/* start and end */
function draw(skip){const ok=dur>0;$("shut").hidden=!video;$("tape").classList.toggle("off",!ok);
  if(!ok)$("head").hidden=true;
  if(skip!==0)$("t0").value=fmt(S);if(skip!==1&&E!==null)$("t1").value=fmt(E);
  const w=B-A||1,pos=x=>Math.max(0,Math.min(1,(x-A)/w)),a=ok?pos(S):0,b=ok&&E!==null?pos(E):1;
  $("m0").style.left=100*a+"%";$("m1").style.left=100*b+"%";
  $("piece").style.left=100*a+"%";$("piece").style.width=100*Math.max(0,b-a)+"%";
  [["m0",S],["m1",E===null?dur:E]].forEach(([m,v])=>{$(m).setAttribute("aria-valuemin",0);$(m).setAttribute("aria-valuemax",Math.round(dur));
    $(m).setAttribute("aria-valuenow",Math.round(v));$(m).setAttribute("aria-valuetext",fmt(v))});
  $("from").textContent=ok?fmt(A):"";$("total").textContent=ok?fmt(B):"";
  $("zoom").hidden=!zoomed&&!small();$("zoom").textContent=zoomed?"Show whole video":"Zoom in on clip";$("b0").disabled=$("b1").disabled=!ready;$("test").disabled=!ready||E===null||E<=S;
  $("len").textContent=E!==null&&E>S?"Clip length "+fmt(E-S):"";$("err").textContent=""}
const clamp=x=>r1(Math.max(0,dur?Math.min(dur,x):x));
function set(i,x,skip,keep){x=clamp(x);if(i)E=x;else S=x;if(!keep)view(small());draw(skip)}
$("b0").onclick=()=>{set(0,player.getCurrentTime());if(E!==null&&E<=S){E=null;$("t1").value="";view();draw()}};
$("b1").onclick=()=>set(1,player.getCurrentTime());
[0,1].forEach(i=>{const f=$("t"+i),m=$("m"+i);
  f.oninput=()=>{const v=parse(f.value);if(i&&!f.value.trim()){E=null;view();draw(1)}else if(v!==null)set(i,v,i)};
  f.onblur=()=>{if(parse(f.value)!==null)draw()};
  m.onpointerdown=e=>{e.preventDefault();e.stopPropagation();m.focus();m.setPointerCapture(e.pointerId);
    m.onpointermove=e=>{let x=at(e);x=i?Math.max(S+.1,x):Math.min((E===null?dur:E)-.1,x);set(i,x,undefined,true);stopAt=null;player&&player.seekTo(i?E:S,false)};
    m.onpointerup=m.onpointercancel=()=>{m.onpointermove=null;player&&ready&&player.seekTo(i?E??dur:S,true)}};
  m.onkeydown=e=>{const step={ArrowLeft:-1,ArrowDown:-1,ArrowRight:1,ArrowUp:1}[e.key];if(!step)return;e.preventDefault();
    let x=(i?(E===null?dur:E):S)+step*(e.shiftKey?10:1);x=i?Math.max(S+.1,x):Math.min((E===null?dur:E)-.1,x);set(i,x,undefined,true);stopAt=null;player&&player.seekTo(i?E:S,true)}});
function at(e){const b=$("tape").getBoundingClientRect();return A+(B-A)*Math.max(0,Math.min(1,(e.clientX-b.left)/b.width))}
$("tape").onpointerdown=e=>{if(ready&&dur){stopAt=null;player.seekTo(at(e),true)}};
$("test").onclick=()=>{stopAt=null;player.seekTo(S,true);player.playVideo();setTimeout(()=>stopAt=E,400)};
let last="";
$("url").oninput=()=>{const v=$("url").value.trim();if(v===last)return;last=v;const k=v&&readLink(v);
  $("urlerr").hidden=!v||!!k;$("urlerr").textContent="That isn't a link to a YouTube video. Copy it from the video's page or its Share button.";
  if(k)open(k.id,k.t);else{++loadNo;video=null;ready=false;dur=0;try{player&&player.destroy()}catch{}player=null;note("Paste a YouTube link above and the video plays here.");draw()}};
$("quality").onchange=()=>$("exactrow").hidden=["wav","mp3"].includes($("quality").value);
$("form").onsubmit=async e=>{e.preventDefault();const say=t=>$("err").textContent=t,a=parse($("t0").value),b=parse($("t1").value);say("");
  if(!video)return say("Paste a YouTube link first.");
  if(a===null)return say("Write the start time like 1:08:00.");
  if(b===null)return say("Set where the clip ends, like 1:09:15.");
  if(b<=a)return say("The end has to come after the start.");
  if(dur&&a>=dur)return say("The start is past the end of the video.");
  $("go").disabled=true;
  try{await post("/clip",{video,start:a,end:b,quality:$("quality").value,exact:$("exact").checked,name:$("name").value,title});$("name").value=""}
  catch(x){say(x.message)}$("go").disabled=false};
$("folder").onclick=()=>post("/folder").catch(x=>$("upd").textContent=x.message);
$("update").onclick=()=>post("/update").catch(x=>$("upd").textContent=x.message);

$("browse").onclick=async()=>{$("err").textContent="";try{await post("/choose")}catch(x){$("err").textContent=x.message}};
$("shut").onclick=()=>{$("url").value="";$("url").oninput();$("url").focus()};
$("mini").onclick=()=>{const h=$("clips").hidden=!$("clips").hidden,b=$("mini"),t=h?"Restore":"Minimize";b.textContent=h?"\u25a1":"_";b.title=t;b.setAttribute("aria-label",t);b.setAttribute("aria-expanded",!h)};

/* list of clips */
const words={waiting:"Waiting for the other clips",finding:"Finding the video",saving:"Downloading",done:"Saved",cancelled:"Cancelled"};
function show(d){$("path").textContent=$("path").title=d.folder;$("browse").disabled=d.choosing;if(d.folder_error&&d.folder_error!==folderErr)$("err").textContent=d.folder_error;folderErr=d.folder_error;
  $("empty").hidden=d.jobs.length>0;$("list").hidden=!d.jobs.length;
  const had=document.activeElement&&document.activeElement.dataset.k;
  $("list").replaceChildren(...d.jobs.map(j=>{const li=document.createElement("li"),n=document.createElement("strong"),s=document.createElement("span"),a=document.createElement("div");
    n.textContent=j.file||j.title;a.className="acts";
    const range=fmt(j.start)+" to "+fmt(j.end);
    if(j.status==="failed"){s.textContent=j.error;s.className="err"}
    else s.textContent=words[j.status]+(j.status==="saving"&&j.percent?" "+j.percent+"%":"")+", "+range+(j.megabytes?", "+j.megabytes+" MB":"");
    const btn=(t,f)=>{const b=document.createElement("button");b.textContent=t;b.dataset.k=j.id+t;b.onclick=()=>f().catch(x=>{s.textContent=x.message;s.className="err"});a.append(b)};
    if(j.status==="done")btn("Show in Finder",()=>post("/reveal",{job:j.id}));
    if(j.status==="failed"||j.status==="cancelled")btn("Try again",async()=>{await post("/clip",j);await post("/remove",{job:j.id})});
    if(["waiting","finding","saving"].includes(j.status))btn("Cancel",()=>post("/cancel",{job:j.id}));
    else btn("Clear",()=>post("/remove",{job:j.id}));
    li.append(n,s,a);
    if(["finding","saving"].includes(j.status)){const b=document.createElement("div"),i=document.createElement("i");b.className="bar";i.style.width=j.percent+"%";b.append(i);li.append(b)}
    return li}));
  if(had){const b=[...document.querySelectorAll("[data-k]")].find(x=>x.dataset.k===had);b&&b.focus()}
  if(d.update){$("upd").textContent=d.update.text;$("update").disabled=d.update.busy}}
(function listen(){const es=new EventSource("/events?"+TOKEN);let fails=0;
  es.onmessage=e=>{fails=0;$("gone").hidden=true;show(JSON.parse(e.data))};
  es.onerror=()=>{if(++fails>2)$("gone").hidden=false;if(es.readyState===2)setTimeout(listen,4000)}})();
draw();
</script>
</body>
</html>
CLIPCUTTER_EOF

cat > "$SUPPORT/launch.sh" <<'CLIPCUTTER_EOF'
#!/bin/bash
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
exec python3 "$HOME/Library/Application Support/Clip Cutter/server.py"
CLIPCUTTER_EOF

rm -rf "$APP"
osacompile -o "$APP" \
  -e 'try' \
  -e 'do shell script "/bin/bash \"$HOME/Library/Application Support/Clip Cutter/launch.sh\" 2>&1"' \
  -e 'on error msg' \
  -e 'display dialog "Clip Cutter could not open." & return & return & msg buttons {"OK"} default button 1 with icon caution' \
  -e 'end try'

# Give it its own icon. If any of this fails, the app still works with the standard one.
base64 -D > "$SUPPORT/icon.icns" <<'CLIPCUTTER_EOF' || true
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
evvlHv58J6A8j/IIAKg9yfNLqs829l9eJyNQDgEAXshqACYU/vIIAPAC7f1qkAUAAkYAAALmXRNAOoJcE0Fi+1wr6qxzHb/ZGYFs
fQNyruQ/MzuHTCMMTc81mVcBQH6cw8PD9PcIYdkmH0lb/fb21tgxt+51/IS859HRUeGWYDk/dnZ20klD8+dLNiegjC0QpjkBQ+lY
9CYAZPO4vXv3LpgfxzdS6K6urtTp6Wn6OBukq1jHb957vnjxQp2fnxdqANmEoV988UU6oWj+YpLNChzCOANvAkAW7bMaAOonK0i2
grPudfxk0k+ZY9C2lp88n00bnl8XQEgNQIYYm2qTIRR+4VUAELT/623e77POdfyyBT5spNDb+oyyuwpDa/PnkQUAAkYAAAJWyyaA
bfIH1Fvo1Wkf1TIAjEaj9C+UjpimkM40+d3gj9oFAOnZ/eGHHwoTQKL+JGBLr7r8hgRvP9QuAAhqAH6SQk8NwC+1DAD0AfiJPgD/
kAUAAkYAAAK2tSaAa5lomgB+yn43radqqqcqUtHjgci/5fnIcsmJWlGaRchG+GXm3e0nbOfS/fvJgKGn32f2nOyT/Cld/L5bth29
/7yJn79Q0VYCgNyieXFxYbwttN/vpz3J+WWgUH9SePv9gXrWPVIt3XmSCZBbgPe7R2pwO1WDnVz5iZSaTibq8jJR0+nT17KBO7bR
ea5zSU+1Gt5J4NFPyngr0mrUV+qge6TGe9o4GKg/vFFPt3oUTSaTT+M4bht+EZ0kSSIDDOv/a93Lxcb1ieP4+XA4/EsURc/z72ob
wpmRIAD/yNX0oHuofv2LP6SFPb26zmjJ0N3YMHRXtdT1oKf+7T9+qa77vcLVVwrw9fW1dYixaThwui97R+qf//GPaUGX2sffivD9
EOCrq+J7ypX/ZtBT/37+pbox7Mv96GFtK+SXnU7nZZIkl778elutAdiYRmeh/qTQtXUnrQF8shcXAoCQGkB+VWUpdP3+KK0BXN1d
qnbrbxdXKai20X4PpTGtTebJvgz2xmkNoCODgnTxoiyBIS+r+s82X3KiKIqOTb+G1lp2vLKLahW2EgCErd0Gf0mhuW/D37et8zUA
kbbHc43ytO/goQ8gbfM72t8mpnMp0tHDUOH7jzOVStP+CdvzC/Cub4AsABAwAgAQsKqbAKaeUtTICtXdgsdUX9RaqhovVf5lq/2L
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
Jz0pC/h/o9Pkjs10t8Oy73zkBAAAggQAAAQJAAAIEgAAECQAACBIAABAkAAAgCABAABBAgAAggQAAAQJAAAIEgAAECQAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAADuJvd4fomu13wNsAAAAASUVORK5CYIJpYzEwAABNSolQTkcNChoKAAAADUlIRFIAAAQAAAAEAAgGAAAAfx0r
gwAATQlJREFUeF7t/c+PXOeZJ/g+50dkkkwWJZfKbc90ma6uUqnEdpdKwO2xgcYMcC8u7iwuMMDsajFo73qhnQH3xn+BV9qOFm5g
MK6VF7MfdK9mMygLPRqpryRS9viWzJJlqSyKIpVJMjMj4gyek3notOwuW3S+JzPj/XyEqKBYVrzxnjgnznm+73veiAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAADgAmou4Hu+yHauXr16fbVa7VzkTgAAwHnQdd3e7u7u7YjYOw/vB847AcCMrl69emO1Wn2nbdsbwzDM2DIA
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
AQAAAABUQAAAAAAAFRAAAAAAQAUEAAAAAFABAQAAAABUQAAAAAAAFRAAAAAAQAUEAAAAAFABAQAAAABUQAAAAAAAFRAAAAAAQAUE
AAAAAFABAQAAAABUQAAAAAAAFRAAAAAAQAUEAAAAAFABAQAAAABUQAAAAAAAFegr6CMAcMaappn1HQzDMGt7wC853uH8EgAAAKXt
rdfr203T7JVuKA3DsNM0zfWI2JmjPeBXON7hHBMAAADF5EjgcfH/3WEYbhZr6ISmaW4Mw/Cdtm3zeY4mgQjHO1wAAgAAoKimae4t
l8sfHhwc/KhoQ8e2trbu931/b462gF/leIfzzSKAAEBpXd/3l0s3Mjluq5urPeBXON7hHBMAAAClNcMwLEo3Mjlua95VB4GJ4x3O
MQEAAAAAVEAAAAAAABUQAAAAAEAFBAAAAABQAQEAAAAAVEAAAAAAABUQAAAAAEAFBAAAAABQAQEAAAAAVEAAAAAAABUQAAAAAEAF
BAAAAABQAQEAAAAAVEAAAAAAABUQAAAAAEAFBAAAAABQAQEAAAAAVEAAAAAAABUQAAAAAEAFBAAAAABQAQEAAAAAVEAAAAAAABUQ
AAAAAEAFBAAAAABQAQEAAAAAVEAAAAAAABUQAAAAAEAFBAAAAABQAQEAAAAAVEAAAAAAABUQAAAAAEAFBAAAAABQAQEAAAAAVEAA
AAAAABUQAAAAAEAFBAAAAABQAQEAAAAAVEAAAAAAABUQAAAAAEAFBAAAAABQAQEAAAAAVEAAAAAAABUQAAAAAEAFBAAAAABQAQEA
AAAAVEAAAAAAABUQAAAAAEAFBAAAAABQAQEAAAAAVEAAAACUNjRNc1i6kclxW8Nc7QG/wvEO55gAAAAobbVcLh+WbmRy3NZqrvaA
X+F4h3OsP8fvDQDYAMMwPNX3/Te6rrs2R3eaprmRbTZNM0dzwAmOdzjfBAAAQDHDMGRBfn0Yhu80TbNXrKFfLUB2jtucozngmOMd
zj8BAABQ2k7btjdKNzLJkf8sRIAz4XiHc0wAAAAUpyCHejje4fyyCCAAAABUQAAAAAAAFRAAAAAAQAUEAAAAAFABAQAAAABUQAAA
AAAAFRAAAAAAQAUEAAAAAFABAQAAAABUQAAAAAAAFRAAAAAAQAUEAAAAAFABAQAAAABUQAAAAAAAFRAAAAAAQAUEAAAAAFABAQAA
AABUQAAAAAAAFRAAAAAAQAUEAAAAAFABAQAAAABUQAAAAAAAFegr6CMAfF7NMAyLpmk+73/3RLKdru2j7xaxXC2f6DV+F327GNto
my7WwypiFbHsDn+X/5TfYLk+HLdhbsvcprltVwU/v+7488t9Za59M+WxEBHzHAxnw/HOb+V4Z1MIAADg13VN01wuXmQdl1Rt08ai
347txZUYhojVuszpuW+34tLiynHQcFT459OqFQI8kfXRf7VcHY7b9NJiJ2JoolsfPNHL/TYZAOQ+kvtK7jOjJoqGAXkM5LEwDEP3
297fBeZ457dzvLMhylxhAMAF1nXdvdVq9cNhGO4PWZGXkheUQ8TB8mDnvY9+fD0idg6W+7Fel5kF0LY5Sr0VH37ybnzp6T+JGPLf
2/Hv+fzW61UsV+v40tNfGbdp/LSJ5epg/PsS2raPrX473vvox3sHy4PbMcRe7kNDU3AfPZoBcDOPiRJ9Og8c7/wuHO9sik2ezgUA
T2rn6tWr11er1c6TvsDv4jAOY3m4jH/6hT+5sXPp6e/0/daNvMgcMhUo4PEF7Be+Ev/yz/7b+NIX/lnRgnXTPQ5U7v5d/Mef/Pv4
8O7fFw1UmmjGNpfLg5t7jz757s/uvnuzX/SxiJyhX07XdXu7u7u3I2KvXCtnyvHOb+V4Z1OYAQAAvy4LnptzbZif/eLd+9HGveKx
/PGMg2hW4wyAv/zqfxOPDh7EstCU9U033lKxdSWHyMcZAH/3/ttHd8qXXmJ5iHuxjh9GxI+Wy2XkP/xeHO/8Vo53NoUAAADO2GKx
uNy0433IR/cEFJKLWK0O4vEaAI8O92L/8OHR4lZ8bqt2GdEMj9cASN0ixsUWy2lySn43rOPy4aHP7SJyvF9Mjnc2hQAAAM5Y3/f5
iwMpi7ui72bVHT7+FYBcvG4MBQQAT6xb9Y9/BSC6o+I/F+sr5XgfaYZ2WAgALibH+8XleGcTlJ6kBgAAAJwDAgAAAACogAAAAAAA
KiAAAAAAgAoIAAAAAKACAgAAAACogAAAAAAAKiAAAAAAgAoIAAAAAKACAgAAAACogAAAAAAAKiAAAAAAgAoIAAAAAKACAgAAAACo
gAAAAAAAKiAAAAAAgAoIAAAAAKACAgAAAACogAAAAAAAKiAAAAAAgAoIAAAAAKACfQV9BIDzrhmGYdE0zSzvM9vp2j76bhHL1XKW
NjdR1y7GbZjbcq7PLuW+EhHz7CyU4Hi/gBzvbAoBAACcva5pmsvFi8jjkrFt2lj027G9uBLDELFauxx4ElkQ5DbMbZnbdNRE0TAg
95HcV4Zh6J7kPXMuON4vIMc7m8IZHwDOWNd191ar1Q+HYbg/ZEVeyjqHjyMOlgc773304+sRsXOw3I/12iyAJ9G2fWz12/HeRz/e
O1ge3I4h9nIbD03Bz/BoBsDN3Gee5D1z9hzvF5PjnU1h+hgAnL2dq1evXl+tVjsl38phHMbycBn/9At/cmPn0tPf6futG+v1KoZM
BfjcmmiibbtYLg9u7j365Ls/u/vuzX7RxyJyhn45Xdft7e7u3o6IvXKtUJDj/QJyvLMpzAAAgLOXBd3Nud7Gz37x7v1o455hgFMy
xL1Yxw8j4kfL5TLyH/hHON4vMsc7F5wAAAAqs1gsLjfteB/y0T0B/B6anJLfDeu4fHh4+Hu8DpTheD9NjncuPgEAAFSm7/v8xYGU
xWtlvT9dx9uwGdphIQDgPHK8nx7HO5vgeMlaAAAAYJMJAAAAAKACAgAAAACogAAAAAAAKiAAAAAAgAoIAAAAAKACAgAAAACogAAA
AAAAKiAAAAAAgAoIAAAAAKACAgAAAACogAAAAAAAKiAAAAAAgAoIAAAAAKACAgAAAACogAAAAAAAKiAAAAAAgAoIAAAAAKACAgAA
AACogAAAAAAAKiAAAAAAgAoIAACgPs0wDIv6ul3G8bZsyrw6/N4c76fI8c5F11/0DgAAn1vXNM3lplGz/r5yG+a2HIah+31fCwpx
vJ8SxzubQAAAAJXpuu7earX64TAM94dhqKz3p28Yhpu5TU//leH353g/XY53LjrRPwDUZ+fq1avXV6vVTn1dP31d1+3t7u7ejoi9
0391+L053k+R4x0AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAANs7/
DeFzH53tw0zrAAAAAElFTkSuQmCCaWMxMQAABjKJUE5HDQoaCgAAAA1JSERSAAAAIAAAACAIBgAAAHN6evQAAAXxSURBVHhe7Vd9
TFVlGP+d73MuFy8X9OLwqokIhpkIwsQZrYwQNp1ulZnNyVb8Za1Cm1qD9U9bf8TAOVGmqWss3aQERptbFqWorPxaJOpyKcQUDTC4
yL3n3nNOe97LvV3g8qFr64/6be993/N+PM/vPB/vcy7wP/5lcCH9iYmJMd3d3TkA+H+ak91uv+PxeK5GkxsmIMtyutvtbitYXcDJ
sgTLssL7o44twKIfwpjx8CSA7rv30NTU9LnP59scjYAYmtR13VqyZInx4fsfiaeazkLVFIiiAFEUIUpisGdNiHgeXh+xRwDP8xAl
CRxv4quvj6KhocGIppwQJkDgec66/ONVfLKrGo74adBsKlRVhaYp0DSNjYmYalOgqhob2zTaExyrmgpFU/Dk0rmIc8bixs8dOHfu
PCM0Hsas8DwHWZUhKzIkWQK5g5okiZDkYGMWkYKWEEJWEQUIAs9a4iwnZs51sj2CIEwYUiMsQCAFDqcdcfGxUFQ5+NaqDEWhXmFz
CuuDTVPoWYIcaoqI61c6YbPZ4A8EwHHhMIuKEQR03Y/F2Qvwxq41GBgYYKYjAUEZ1HPU0Sg4x+ng4IfJeTDEcfDSlI/DvS4Loigh
PiE+GKHA1GKAEGPXcLqlGUeOHIGiqoBlwfT7wUsSIxEOexJtWfB6veB5gbkslBSmacIZ70TFpxXsJfx+vxvAKgCXAfREmmJMDFD2
+f0B+Hw6fF4fDF5AQk4OvENe+HSdsoVZitYFQcSWLcVYsWIFPAMeUhRuAX/Q/IZhICUlpWDr1q3f5OXlVQEgMmFEDc+g2TlwlgXZ
bkf2zp1IWbcOlq6H15hTOA6ZmZmorq5GYWEhUxY6S8H34MED5sqqqips2LABkiSRT9RJCUTCMgxIMTFYuq0U89evh6HrwynLo7+/
H3v27EFqaiqKioqYdUIgIn19ffD5fIxcXV0dTp06VQvg10ciQDADAcixscjcVorktWvDJCRJQmdnJ3bs2MEIbNy4kbkgpPz06dMo
KyvD8ePHzebm5sMAvh2dCmPScDxYpgnZ4YDN5WLjkAsoCCsrK+FwOLB371709vbi5MmTmDFjBsrLy+HxeFBaWlrf0dHxHoC+0fKn
VHg4usksC+2Hj+BabS1ERQnLIV+T6S9evMiu6oyMDKorSEtLQ3JyMi5cuICOjg5SPEY5YVILMOUAbnxxFFd272apF5oLga7p+vp6
elPmDkpDcseJEyewb98+usx4slQ0TGwBjoOp67heW4vLlVUszUcrD4HevqamBi0tLSgpKcHg4CCL/pwcqvDjI6oFKJ3oLfRAAHpP
Dy7trwE/yZ0euvPpLAUi9dQeuRbQoby8PCQlJU16OATKhtbWVlaclucuR2NDIwoKClBcXIyDBw/Qtr8/LkYh0gJ0zwpdXV3sAnG7
3SM+RMbNDstkBOx2OzIzlmHunCfQ2NiI/Px8PLPyWZSXlSNg+qkkkvwxRMKlKjY2NlXTtGaXyyUSgSnAME1j+jTbdNGCidnOp7Am
90381Nkw0PDdQW/a/CXmpryyGTdutvN1Zyv+NKzAx/d77lQACETKjqyVxNIZUXEmgZi8wL3oWNGykrmaMg2//3ENZ65+ie7erreG
fP3HBNgyc9JXHV2dtSVON3xou/WDr7X95K67fb/tBzA4mfRJEedIaNr+ymfmnMSUfk1VLxVkb7ZeynuHTPw6HZ7lSr607eUDZkKc
676mam2vPrfdys/aRGX5+UjhU7qIosKyVJETOcM0rg95vW/T/SAJMm0NyVQlXuYMI3BmyDtURgscJ9DaiC+UxyZggZN5QYQ/4J0F
oIQI0HcBBTIjzEGmZz3gTQewiS0EL7UROif+XpoAzlhn0dPznz+UmpTlEngZ/Q978Mvts41Xbn7/LoCbM+Nnb140b2X1/JkZNp4T
0DPQhbbb5w613zr/AYA7E8meMhRFyV+28IX7uelF+uJ5uU0AZkcedjpdr2UvfPHh8vRCfeGcrEMAEkYLf2wLRGDBcE3ppf8hoxSQ
/LRhv98dryD9t/EXog0sNCJNg5sAAAAASUVORK5CYIJpYzEyAAAMdYlQTkcNChoKAAAADUlIRFIAAABAAAAAQAgGAAAAqmlx3gAA
DDRJREFUeF7tWnmMVdUd/s5d3j47OAVEFgEjix2KDrIJChrbhooxlASIJjT2n1KTNiFTtEHQP0StUk1tTAgoE9BIYoGYdJFFlHWQ
0JYODDDAyDDMMDDbm3nzlrud5nfeu8Ob4e0zAzWdL+/k3nfP/p3fdu65wBCGMIQhDGEI/7dgiWZeUFAwXtO0579vrDgcjkq/3385
m3EriQrruj5BkqRXTdOEZVnZtHdXIEkSZFmmcR8F0H8CGGNmOBzGqlWrsHz5ctEBi5MVnmyaSTNs3F4gYZW07dwCYww7duzAli1b
4HK5zGxXIKEEEGj1J0yYgAULFsDQTOi6IToj2Nfb78UT8Yve2eVjz+Oz7bbsEd+q1lM/sYL2BknooUOHxHhzQVICCIZhiOvvf/0H
nDh8Gl6vR4ia6lCgyAokWRL3siRDUZVoHl0VOXqvqJBEeTlWRoWiRMVVUdVY+WhZ+q9IsqiriDYlqGqsvmibpDDWnyzD7XKjtfM6
/n3xCI4ePSrK5oKUBNjo9AfQerMDkZAOxSZAiU2YBiuexSZE5AgCFDEomzD7v8hTiCijp60ocaYgVVZlqIYpnpkGj10t5Bd64ct3
i7oSk6CHLETCGgKBADRNy2XuAhkREDUy0USrnjBJkiiXPDFIfRKT2O2JMaFi8YlbHCPHFWPC1Huj6qlbOHOsQehK1D4ldGYZQcqo
1P8AeJxh5PF/+onvDQHxi9yfFe+LjFSARNCKJcZ631MeZ7z3lXOxSqkTxKrGJ+H+4lMMpHJN37Whsy0sbAgRYOi8Fym5IiMC3D4X
8go88HrdA+gFyFCSpY/aFoWuEoOsMEgq6TYgyQCTo9dQMIxwSIt6nZgX4Oh/kJYRAUt/sQgLflZGgUbUu8fZnB5xFH68JwCwIwCx
MNHyUUd/y+/H8m4ViOYlfM4BRn7eAoMhhCRsdUFTOuKChtyQEQEenxvuoBMXLpyHYegpOk0cwvUv2utdm1SGYo7JD04GWOL+skFG
BNAqk79dv3492tvbheu5W6DIr6ioSIS+fcfBGAtnO66MCLBBukcpEQFk8OJFOFP0dWnpLDzl0xgSwTTNX7rd7icpj3N+ORwOV6Yb
R1YEpIRlCWFlSQaXDPExfH+DGsuynrcJ5ZwfBjD4BHDLgiM/HzNfXYeu+qs49c47kFQ17Uraorx582Z4PB6hWjt37sRnn30Gt9ud
tn6Pi5Qk0Zau69i0aROmT58Ov9+PmpqaKevWrTuoKMrHwWDw42QL0H8J4BySoqC0vByukhKRLF2HGQr1WPREoJWi/cTUqVNRUlIi
JKG6ulrc02QopVMHmnhXVxe9CMHw4cMxa9YszJw5E3V1dURoPmNsBoAvU0nugFkzvbsbhQ88gMW7d+P+JUughUJCOpKB9JhW/ZFH
HsGLL76IvLw8cd23bx/KysoEAalA5F27dg3vv/8+ysvLcfbsWYwZMwanT5/G4sWLUVFRcURV1XHBYPCPd4QAAom+s7gIRZMmYeSs
R+EsLEhJAq3gzZs30dHRIfTf5/OJlaRdZCbxPtXv7u4WEjBs2DBBChHX2tpKSQsEAi0AgneMAFIHIxTCmJ/8GE9+9BHyx42DHg5H
490koInbe3m6p3cQ9DaKVCIZCaQaFJTZ3sDeDhMRZD+ICEmS3Ok8AKH/NiABSPRNTcP4JUtQ9OCDqNu9RxCTKHinwV66dEnEGHPn
zhXivGLFCkybNk0YxWAw2Mvt0uRDoZCIA4qLi0W92bNnC8P3ySefkCoETdP8QJKk6rtGgPDDliVsQbi9HfX/+FLYiEQu0iZgw4YN
eP3117Fo0SKsXLkSV69exe7du9HZ2SlW1gYRQBKyfft2UXbv3r3iP4k9EXD48OEIgPXpRL/Hi2TCUq6wDAMWva1Js38nUXY6nfj0
00/x9NNP49y5cxg9erRwkWvXru0VK5DeFxYWYteuXdi4cSPa2tqENCxbtoxIWKMoyjMAUlvQOAyKCtjQOjsRaW/PyKARCRcvXhTW
vKKiQniFOXPmIBKJ9KpPdoEkglafjGZTU5Ood+TIEZKmKsMwDmWzYINCAIm64nTi2CuvoOl4FaxwOKMIkdSBQNJAIONG4k1XOwS2
nxExFECRMaTylO90Oh32i9xMMeAEMElC4OpVdDddR1dDA7SODsixCWUCmsiJEyfESk+cOBEjRozA448/Lnz+lStXhJEcP368yKfV
P378uHie6wZtQAmgyTt8PpzdshWn3nsPDrc7q8kTSBXWrFmD0tJS1NbW4oknnhAe4Y033hCh7ltvvYXHHntMGMeDBw9i6dKlQiVs
qckWA0YAvf8PNDTgyl//huaTJ6GQ5c7xbS2pAok4eYYpU6bg2WefFVJgG8Dr16/jww8/FBLw1FNPCQmglGyXmAoD5gVIzLsbG8XK
N3/7rdgf5AoSZ4rw3nzzTWzbtk0Yu4ULF+Lll18WewVSB5IGcoFEwNixYwfnZCgTkNjrgQC++c1vYQSDULPYyaUC2QIiwhbtmpoa
cQI0b948ISEU8VEESaFvfw5wc1+mW5GJ8PfNVVVC5Gk/MBigiLClpUVMOFd9T4SsCKDOyQ0ltbgU8PTjmMoGrSxJgL3PJ5AhHDVq
lFh9IoLGQS4vFvfnzHlGBNh7d3rZQPvvdPv0/oDaJutPRnD+/PmYMWOGmCwZuTNnzuDhhx9Gfn6+UAV6fuHCBbGtznVMGRFAoMiM
rPJggyz5Sy+9JCa8Z88e0e+NGzdQWVmJd999FwcOHBAeYevWrdi/f7/YOJHE2EFUtsiIAHI3DQ0NOXeSDUi9aLdHKxr/hYqtdvZK
23nigDVHd0tISYDdaXNzMy5fvnzHCAgGu6OnPoyLCcbrue3rxZzFMR29N6DjMmEHsv5KIuG5stfrXWSa5l4KOcnHUuBBVrg/TCeD
xc3oeWAMFrcw9/7lGF0yGeUzy9HQdg47v34bDQ3XUF9fj7LpP8TI0jH4+ewKhLsNsXM8em4Pjtbsgiw5/glu1UXy9RdwE4FMJC+h
BDDGNEmSWsgYUQfE+iBMvoAxSfU486Jtx0gwuYnCaSPxg8L7cfE/TTh/7bx+4MBXfgp3SRJon+Bx1LIy74qiorxSadqYeahvqYHP
VQSH4ppucT7JF9ZGtaL1OgB/OhKSfVmg+ny+gnSVc4Esy4bD4TDaO1q+yPMUL6h4bjvy3MVRSaC9gKRgy5drUdt4Ek6Hl94lfBPS
m54DfCI/oAb0AqugyDTMk5Pvm1Oy+qd/QkjrQsQIQ2YyAqF2a+PnK9v93S1fWQaWphtjMhugx14oDjhcLtd9kUhk3AP3luf7XIVo
7vgO7YFm8JgI0Ocv+Z4SjCqZiPqWc9BNTdPCaEFMolVVfUjxOseOGj5W8TrzUV1/SIQf4osSMGhGSJo0ckZJV7hj4qXGfy2kz+Yi
kUjdgE8kV7jd7tdcbif/3bJK/sHqKl5SWMpVp8zpmcvl5IpD4hXLtvE/r67i9xSP5C6XY198Xy6X4yt6TvlUjspTPapP7VB71C61
T8+ov1RjzT2Eyh3isIBEniy4RF+GMbmOQdrAmHSQVIBzC6aV1KCLDMqnclSe6lF9aofao3ZtlRJn6ilwNwjohZgRqg2FQusZY3uz
Nbaxj6n2Un0Atdl+LnXXCYjBHkfiY9/0sOtlPZ+sKwwG6D2nz+cbxjmPmvosQfWi9XHr/XmGyCgUHmCIPmVJhSKr0E0dBtdnWZpZ
A8BDcQDpsSI7hHj3nRT9p+eUT+U0I0I2ZLVhYpUFq4Dao3ap/RhSzvGOE8AYq+Wc729srf1RRO8umjCijFwXfRY1LGocLbT4GxCO
dOmcm8cBVtXHalRxbuJ8Q9WjgbBfnXrfXHKdHiKPwmeH4kZt4ym0dja2A/wU9ZdqAbO1GQMG1SEdKvTeM/e1FV8g3zOsVyD09ucv
4PR3Xwd93oJ7/X5/e99OCwoKigLd/oaHxs73rHluG0wr+k2zxGR0BluwbsdidHTfOKxr1rx0A77jEmBDluTNnOPY309t/ZUiO8Tq
RSchIah1VTJJqvb7/XTMdRvoueKQ1ge1rql/ObbpeZIaAoMEw9SCnOMDWZKr9QH4jG6w4VFU1kbBTK/kUuZm0jGVu62uytpIHTKp
T7hrEhCDrsjOZ2RZ7mW9FUU54w+n3cfA6/SeMQxjUfxkTdPUDD2c8dngEIYwhCH8X+O/81diUiThqTYAAAAASUVORK5CYIJpYzEz
AAAThYlQTkcNChoKAAAADUlIRFIAAAEAAAABAAgGAAAAXHKoZgAAE0RJREFUeF7t3T1vI0l6wPFqUiI10kqt0QbzEZxPYGDyu+SM
hTGYTbzAYSc+6HCAfd/AoX3Z4IJLTvsBDAULO/EusIEXAxwWAzgyLrjogM1Wo6be+F7G01LrqO6qItlkk11d/x+gJYbcJrvJrqer
6umqUgoAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABAKVGprRYTxXEcK1XpZwCbppMkSZRSetMfXIXK
AkAcx8fD4fCDUuq4ih0HtuSy0+m8TJLkckufv1Y7a323pyS4fBpF0VGFnwFslNa63aRabavib29S8fsDm9aoc7rqAACgxggAQMCq
7ANwmkwaVZNCw7Tb0tRvvq0EgCiK1MnJSfoI1I3WWvV6vfSx6TYeAOTKL4X//fv3kips+vcLD0ma/9WrV+ri4qLxNYGNBwCR1QAO
Dw89PD3QdFL9D6V2urVOQPoAUFchnZtbCwAAto8AAASMAADkhNL+F1vpBHSR1MvN1a09BeNIHTqTijXaziU9BuuB2I9wK9vZOH6I
yP2i4y2db+pQ3E6e0Uqr8WRk3O7u7i6IFGAtA4AU/l/+4req9/FKtdrFCkq30zH/2JFSHXnNcp5sfruu9aTsduccg0Vl2y37nSml
Ol3L8UVKdXftv0PHcexVbGf8zqJIjUZD9T//+19qNB4++bbl6i8BYDgcqlar+RXkWtYAepdXKrnomQOA68STk8t2Mru2cwSOoXO7
kfXzRl37nY6joeU1KTydifU9x6OpNfhNOlPrdtOx5YaWSKnpSCtbQ1A7btbUU8sXLU/LdrYLtrZvF8l7Wl+2FMZIqZZuWbdrRcVT
XAr5aDS5L+ijwZMqfxYAQrgJqJY1ACGRV67+phqA6bmUnAgSsS0nkDWaV7advcrasr2W7ou9ELi2ixzbpa+ZyEe5tnM1m2yvyXvK
a7aP3Ph2xQNPd+9hP2V/Zvcp/++ma34dB4AVAQAIWO36AAATV5vc/hqDzeYhAMALu50dc79CpNTuruU1zEUAQK3J1b3T3VV//7O/
uy/oJpYLvWRN/u9Pf1Wj4dR1G0jQCADwgtQAdnaXm6QjpDv6yqITEF4ok5cPYD6PlREAgIARAICAEQCAgBEAgIARAICAEQCAgBEA
gIARAICAEQCAgBEA4IUyt/Wy8tx8jAWAF0bDsczkaeYYDAQ3AgBqLZ2/bzhWf/rmz9bhwK7JRNutHWoCDgQAeCGtAZg4JwWNVHuP
U5wAAO+VnUwUbnQCAgEjAAABq2UDSU+1mk61UlGx2zd93tIWlO1sPcLpa2W2c8wqUa/X7Gexa2IM56QZjvcs/RpqpXYBQNp6+5/s
pUs3mZcGsy9JVa+lwXatP7TMcWcLRh3HBJe7XfuceLsyXZYlHbbbsa+qs7NrX0ylvetY3GTHvthIS3bT9rKtzpkuUuJYUchwMUjJ
58hrls/TyrSaUmR5Pjy1CwDdZx31m3/9JzUcjswdP6XXiJyzsKaNN9u5Tl7HsW98O1e1YuD4GZ6u4TfLsYKZ6hsOME0tRiOCQB1X
B85qALuj9tJ3f7lOrdIqedMqrH9H1/+O6bK8JZXbUFYBLqIGkKldDUBIO1/+uJUTqBZZACBgBAAgYLVsArhYl/kGDKZTUxYAte4D
sJG8+9XVValFIhCetEN5f3/pzuSQeFMDkCu/FP7T09P0kZoAXOTKf3h4qN69e5c+UhMw8yYAiKwG0Ov1CACYGwCycwZ2XgUAIVf+
7A9woZY4H1kAIGAEACBgBABgSe122zX8wCve9QEAWxZNJpNP4zhuL7kfOkmSZJXREFUgAABLiKIoHg6HH0oU5Ms4jl8mSXK5xMdV
jgAALCeKouh4uU3SFLbUGJyDr7eBPgBgM2rZb0AAAAJGAAACRh/AHNoxmixq+R8/JxN3zTQ/H7/cji3PhXyXXZnvTNQxfUgAcIki
1Tk6Mo4mk4IwurmR3p15MaS2pCCfnJxYR8vZBtDIsV9fXwc5KnOF70w6AG3pw62lCAkAFnLl7x4dqZ99dZYGgdmagFz5h72e+ubL
t2rQ63lZE5CrmBT+9+/fqziOC9+CFP4ff/yxEATkyi/p7Ddv3qSPIdUEVvzO4jdv3nzo9/va8J1tLUVIAFigBtCN40IASHk+aWF2
NZPhsiZ3d3eF6m67fX//S5nluptghe8sTR/K9oZm1dZShASABfoA5Oqf7wtw9Q34xNaelRqAvGZqBoQ+tr6C72xrKUL/e7EAlEYA
AAJGE2AFpqZBxpcUYdamz3N17kkWIGsizPItRZi1x2fb5NlzUs2Xv9nXsudssvSoPM6uGynf8ZzO0mUHFq0NAaCshxShyBd2X1KE
sp8XFxfGNq2tMMuJvLOz85g5yJ/YvqQIZT/7/b4aDoeFADAYDNIMibyeDwDyfBYA8yRASGYk30fwkDnRWuv0P4ZFZWWA0FbyyQSA
EuTK3zk4UD//6qyQC/clRShXJZlb8dWrV4Ve6Szd9f333xtThC9evFDn5+e2E732KUIp1FLwz87OChPMyrE/f/5cfffdd8ZjzwKc
TEw7K0uPvn792pgelcKvlHq5t7dnGg2Y3QewcQSAsmZqALMeawMepAizGoDpSpbWbCx3/Mnzcu+AbJ+v6mbb1V1WA5BU52wtRgKA
TCUuV3pbelQKvykTMh6P08L/8ePHJ02rh+9IHxwc/JQkSa9O3w0BYAW2VKBPKUJbH4DteZFVgX1PEc7rAzBxpUCzgGlq88t3NplM
ttbWtyELAASMAAAEjCZARZqQIkTzEQCq0IAUIcJAAFizJqQIEQ4CQBUakCJEGAgAFWlCihDNRxYACBgBAAgYTYAt8CVF2ISRgqal
5LPnstF9s7czN3HEnwsBYNM8SRE2YaSgHEM2aGf2Fl4JADKpqQz62d3dLYwFaNqIPwJATfiSImzCSEEp5Le3t+r09NQ42lEK/7ff
fquOjo4KZ0fTRvwRAOrEkxRhE0YKztYAZkk1X678EgRCGPFHAKgZX1KETRgpaJqJRwKDPO+a3NPGxxF/LmQBgIARAICAkQVAKb6k
CE3V/NBSffQBYK18SRHa1vHL5jxs0uSeZVEDwFJ8SRHOW8cvpFQfNQCslS8pwnnr+DVpcs+yqAGgFF9ShKT63MgCAAEjAAABowmw
BaZ1A+U50/NAlQgAm6a1GvZ61iXF5HVgUwgAGyRX+EGvp7758m0aBGyLilITwKYQADbtoQYwSBJrUwDYFALAFmTtfa702DayAEDA
CABAwGgCVCTkVN+mRwpueMRfoxAAqhBwqm/TIwUrGvFXSNM2FQFgzUJO9W16pGCFI/7SWYNN04k1DQGgCgGn+jY9UrCKEX/ZvH8h
IABUJORU36ZHCq57xF9IyAIAASMAAAGjCbCCkFN9Za0zRShV/9klv/Kytrw8zq7/J/sgHXzyXPZn2jYEBICyAk71lbXuFKEEgDiO
y07uqbrdrnr27Fmht1/2czgcBpEKJACUEHKqr6wqUoRCru69Xu9xEdCMXOGTJFGvX79OH2dTelLA9/b21Oeff54Ggdnagbxfv99X
Z2dn6aP8u8kIAGUFnOora90pwqxqL82A2UKcGY/HaeH/+PHjk6aH/P/7+/uPNYB8AMgCSwgIACsIOdVX1rpThC62dfyy5219AKZg
0lRkAYCAEQCAgNEEmMM0WafpOVRLqu22DrmQquzrRgBweejoE3o6ffw/JQDInH5M4Lk5g8HAmvPvdDqb25GGIQBYpIX85kb995dv
jVceueqMbm6Y1msDJCf/9ddfq7u7uye/hfwGksb77LPPCuk8LIYAsGANwIQ5/TZHagDyN9sMoOq/OgLAHBTyesj6APL9AE2/Uadq
ZAGAgBEAgIDRBIAXTKP2TM9hOQQAeEF6++Ue/nwnoDyP8ggAqD3J80uqzzb2X14nI1AOAQBeyGoAJhT+8ggA8ALt/WqQBQACRgAA
AuZdE0A6glwTQWL7XCvqrHMdv9kZgWx9A3Ku5D8zO4dMIwxNzzWZVwFAfpzDw8P09whh2SYfSVv99vbW2DG37nX8hLzn0dFR4ZZg
OT92dnbSSUPz50s2J6CMLRCmOQFD6Vj0JgBk87i9e/cumB/HN1Lorq6u1Onpafo4G6SrWMdv3nu+ePFCnZ+fF2oA2YShX3zxRTqh
aP5iks0KHMI4A28CQBbtsxoA6icrSLaCs+51/GTST5lj0LaWnzyfTRueXxdASA1AhhibapMhFH7hVQAQtP/rbd7vs851/LIFPmyk
0Nv6jLK7CkNr8+eRBQACRgAAAlbLJoBt8gfUW+jVaR/VMgCMRqP0L5SOmKaQzjT53eCP2gUA6dn94YcfChNAov4kYEuvuvyGBG8/
1C4ACGoAfpJCTw3AL7UMAPQB+Ik+AP+QBQACRgAAAra1JoBrmWiaAH7Kfjetp2qqpypS0eOByL/l+chyyYlaUZpFyEb4Zebd7Sds
59L9+8mAoaffZ/ac7JP8KV38vlu2Hb3/vImfv1DRVgKA3KJ5cXFhvC203++nPcn5ZaBQf1J4+/2BetY9Ui3deZIJkFuA97tHanA7
VYOdXPmJlJpOJuryMlHT6dPXsoE7ttF5rnNJT7Ua3kng0U/KeCvSatRX6qB7pMZ72jgYqD+8UU+3ehRNJpNP4zhuG34RnSRJIgMM
6/9r3cvFxvWJ4/j5cDj8SxRFz/PvahvCmZEgAP/I1fSge6h+/Ys/pIU9vbrOaMnQ3dgwdFe11PWgp/7tP36prvu9wtVXCvD19bV1
iLFpOHC6L3tH6p//8Y9pQZfax9+K8P0Q4Kur4nvKlf9m0FP/fv6lujHsy/3oYW0r5JedTudlkiSXvvx6W60B2JhGZ6H+pNC1dSet
AXyyFxcCgJAaQH5VZSl0/f4orQFc3V2qdutvF1cpqLbRfg+lMa1N5sm+DPbGaQ2gI4OCdPGiLIEhL6v6zzZfcqIoio5Nv4bWWna8
sotqFbYSAISt3QZ/SaG5b8Pft63zNQCRtsdzjfK07+ChDyBt8zva3yamcynS0cNQ4fuPM5VK0/4J2/ML8K5vgCwAEDACABCwqpsA
pp5S1MgK1d2Cx1Rf1FqqGi9V/mWr/Ytyvbfr2G1NGBfpr/AtRVhlAJBel5+01t61ixpGOq1kZsxCM1ja7NIRtq6BO1JonnUP1d3g
Kv2wRYPLQ8+7nC+JdLFb0m9LeUgbRjeDXnrs+X2RY97rHBg7+7LvRSwTmLTW0Xgy8CpFWGWPZRTfT8la5WdgvuPhcPgh33Odpcl+
+/qrNAgsWlhdpLDcDq7Uu//8Vfq4ZOG5HOvBS6XUOlNoxztR13zs3aP7Y98rHrsEoPQ+AEPmwCYLYr87f5tc3V1qw7HXMkVYaQ3A
p3xoU52cnEgNzHhjSnals6XsliUnvXyQ1ACu+8myAUAf7B/8dHFx0Vv2c23k2K9vE52v4WTBzlbTmK0BLOqhwMvF7tg0KKquKcIq
AwBqYDKZOPthsrbuOmoAIr3d96FNv1QNQOm5+7osOXbZB1MTZ96+lfk+5mxTy6YwWQAgYAQAIGA0ARpO0lL5kXmibMrO5b663Xq8
E9BkXtV7nep07HVNERIAmsGacZlMJsef7MWSCnxypGVTdvMCgHQASipQOgPzhV0KgWOUXVm+HHstU4QEgAaQdKuk+qQHevZwpJAf
PjuO/uX1WZxP9a2SsrORz9vvHqrTf/h9+jjbKbbAKLtSPDr2+Hfnbz/YUoRxHG9lFCEBoBnk8v5pFEVPhrdlI9qk8OdTfauk7FwB
QHZEagCmzxOOUXZl+XLstUwREgCaw5pmsqX6yqbsXGb7APJpsTKptQX5fuxbSxGSBQACRgAAAkYAAAJGHwBsXHPfWUcYNkQwx04A
gJFMfCkTXFpG5xlHGDZFSMdOAIC1BtBut42j81wjDBsimGOnDwBWtpGE80YYNkEox04AAAJGAAACRgAAAkYAAAJGAAACRgAAAkYA
AAJGAAACRgAAAkYAgJVtnTvf1r8rI5RjZywAbKLJZGJc504mGm34km/BHDsBAEayoOjDRKOmZcWy4cCNFNKxEwBgrQHkFxQNSDDH
Th8AEDACABAwAgAQMPoAmsO6DLgsApJfpmuRdfyW5Vpv0LQPOc5lzOcI+dhXQgBoBump/0lr/WSBCVmLT9J1N4NeLI/5pbpc6/iV
4Vpv8GFpMNmhRGbc1MXkwqVSxozDPCEf+8qerhgJX1kXyJT1Anei7od8j75rHb+y5q03qLW+HOuBbaJRnSRJUiIIhHzsK6MG0AxS
eOQKWiATeF7fJtq0OrBtHb+y5q03KBf+g/0D40SjKwj52FdGAGg4mdzyvr1frOy51vEry7XeoFT7NzmhaMjHviiyAEDACABAwGgC
hGGpNFlZFaf6ygr52OciADTf0mmysipM9ZUV8rEvhDRg8y2dJltFRam+skI+9oVQA2i+pdNkq6go1VdWyMe+EAJAwFxpsrI2neor
K+Rjn0UWAAgYAQAIGAEAq4zCM1n3+1Vp3fu67verHH0AYTOmyVZUdlTfpoV87I9IA4bNlSYrq+yovk0L+dgBAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAMDG/T/Kxa1sbkrNNgAAAABJRU5ErkJggmljMTQAAApQiVBORw0KGgoAAAANSUhEUgAAAgAAAAIA
CAYAAAD0eNT6AAAKD0lEQVR4Xu3dv26bVRyA4QZFTWVfBBfgiQ2lI5tHBHOnznTqPZCpe6ciMZU5C0LqQhYGJm8MvglbYkBBnZBQ
QO6x4+Tz+zyzz/fHx0peneX35AkAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAwMM7e/hHGDObzW7H
VgJwTNvtdrL/a07ZZ6f8cgDA3QQAAAQJAAAIEgAAECQAACBIAABAkAAAgCABAABBAgAAggQAAAQJAAAIEgAAECQAACDovPbOm82m
9soABzGfzw9yHR4HJwAAECQAACBIAABAkAAAgCABAABBAgAAggQAAAQJAAAIEgAAECQAACBIAABAkAAAgCABAABBuWmAo778/Ouh
pRcXF2Prnj0dW+d+d/K9/Mf3cuzfmd/n3b/PI+/D9c2PQ39fOC1OAAAgSAAAQJAAAIAgAQAAQQIAAIIEAAAECQAACBIAABAkAAAg
SAAAQJAAAIAgAQAAQQIAAIJMAwQ4kK+++eJAV9rNbz//sdsH4Q5OAAAgSAAAQJAAAIAgAQAAQQIAAIIEAAAECQAACBIAABAkAAAg
SAAAQJAAAIAgAQAAQQIAAIIEAAAECQAACBIAABAkAAAgSAAAQJAAAIAgAQAAQQIAAIIEAAAECQAACBIAABAkAAAgSAAAQJAAAICg
8+A7A9yLX376fei6F8+ejq27uBhaBx85AQCAIAEAAEECAACCBAAABAkAAAgSAAAQJAAAIEgAAECQAACAIAEAAEECAACCBAAABAkA
AAgyDXBH3//w3Y6fBB6P28FH+fOo6/4avNt2cB185AQAAIIEAAAECQAACBIAABAkAAAgSAAAQJAAAIAgAQAAQQIAAIIEAAAECQAA
CBIAABAkAAAgyDTAe7ZcLu/5DkDV9fV19dU5ACcAABAkAAAgSAAAQJAAAIAgAQAAQQIAAIIEAAAECQAACBIAABAkAAAgSAAAQJAA
AIAgAQAAQaYBAnCvZrPZ7b3e4F+22+3ZMe83VU4AACBIAABAkAAAgCABAABBAgAAggQAAAQJAAAIEgAAECQAACBIAABAkAAAgCAB
AABBAgAAgkwDZC/f3vw6tP795fOhdRzWZrMZuuB6vR5at1gshtYxbQ/wOxuaPlibIugEAACCBAAABAkAAAgSAAAQJAAAIEgAAECQ
AACAIAEAAEECAACCBAAABAkAAAgSAAAQJAAAIMg0QB6EKYKPw3w+H3qQ0eluq9Vq6H6mCB7W1dXV0AVH9/3Y0yNrU/1GOQEAgCAB
AABBAgAAggQAAAQJAAAIEgAAECQAACBIAABAkAAAgCABAABBAgAAggQAAAQJAAAIMg2QSTFFEOAwnAAAQJAAAIAgAQAAQQIAAIIE
AAAECQAACBIAABAkAAAgSAAAQJAAAIAgAQAAQQIAAIIEAAAEmQZIgimChzWfz4cuuNlshtatVquhdYvFYmjdVCyXy6FHHd2H9Xo9
dL/Rfdhut2dDN2QnTgAAIEgAAECQAACAIAEAAEECAACCBAAABAkAAAgSAAAQJAAAIEgAAECQAACAIAEAAEECAACCTAMEjsYUwcMy
1Y99OAEAgCABAABBAgAAggQAAAQJAAAIEgAAECQAACBIAABAkAAAgCABAABBAgAAggQAAAQJAAAIMg2QhPeXzxPvCbArJwAAECQA
ACBIAABAkAAAgCABAABBAgAAggQAAAQJAAAIEgAAECQAACBIAABAkAAAgCABAABBpgEyKab6Nc3n86EX32w2Q+tWq9XQusViMbRu
9DnX6/XQ/Uafk9PiBAAAggQAAAQJAAAIEgAAECQAACBIAABAkAAAgCABAABBAgAAggQAAAQJAAAIEgAAECQAACDINEAehKl+HMNU
pggee6rf69evh77+q6uroXU8Tk4AACBIAABAkAAAgCABAABBAgAAggQAAAQJAAAIEgAAECQAACBIAABAkAAAgCABAABBAgAAgkwD
ZC+m+sE/3r17N/R1vHjxYmgd7MMJAAAECQAACBIAABAkAAAgSAAAQJAAAIAgAQAAQQIAAIIEAAAECQAACBIAABAkAAAgSAAAQJBp
gAAHYqofU+IEAACCBAAABAkAAAgSAAAQJAAAIEgAAECQAACAIAEAAEECAACCBAAABAkAAAgSAAAQJAAAIMg0wHt2fX19z3eA07dc
LodecrPZDK1br9dD6xaLxdC60edcrVZD9xt9Tk6LEwAACBIAABAkAAAgSAAAQJAAAIAgAQAAQQIAAIIEAAAECQAACBIAABAkAAAg
SAAAQJAAAIAg0wB39OHDhx0/CQCPnxMAAAgSAAAQJAAAIEgAAECQAACAIAEAAEECAACCBAAABAkAAAgSAAAQJAAAIEgAAECQAACA
oLOpvvNsNrud6rMDn+bNy5tPW7CnV28v97zCcZz697Ldbif7P2oKnAAAQJAAAIAgAQAAQQIAAIIEAAAECQAACBIAABAkAAAgSAAA
QJAAAIAgAQAAQQIAAIIEAAAEmbQEJ2B0Ouaxp8mNOvZ0vqlMobPvd5vK/j00JwAAECQAACBIAABAkAAAgCABAABBAgAAggQAAAQJ
AAAIEgAAECQAACBIAABAkAAAgCABAABB58F3hkfr2NPdjj1lb9To1MKpvJ99v9se+3478lurTRF0AgAAQQIAAIIEAAAECQAACBIA
ABAkAAAgSAAAQJAAAIAgAQAAQQIAAIIEAAAECQAACBIAABBkGiDwyUanpo1OveNxsO+nxQkAAAQJAAAIEgAAECQAACBIAABAkAAA
gCABAABBAgAAggQAAAQJAAAIEgAAECQAACBIAABAkAAAgCABAABBAgAAggQAAAQJAAAIEgAAECQAACBIAABAkAAAgCABAABBAgAA
ggQAAAQJAAAIEgAAEHQefGdgT7PZ7HbPSzBB9v20OAEAgCABAABBAgAAggQAAAQJAAAIEgAAECQAACBIAABAkAAAgCABAABBAgAA
ggQAAAQJAAAIOgu+M5yc0Sltb17eTOK7ePX2cug5t9vtSf+Ns+93O/V9PxQnAAAQJAAAIEgAAECQAACAIAEAAEECAACCBAAABAkA
AAgSAAAQJAAAIEgAAECQAACAIAEAAEEnPSkL+H+j0+SOzXS3w7LvfOQEAACCBAAABAkAAAgSAAAQJAAAIEgAAECQAACAIAEAAEEC
AACCBAAABAkAAAgSAAAQJAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAO4m93h+ia7XfA2wAAAABJRU5ErkJggg==
CLIPCUTTER_EOF
if [ -s "$SUPPORT/icon.icns" ] && [ -f "$APP/Contents/Resources/applet.icns" ]; then
  cp "$SUPPORT/icon.icns" "$APP/Contents/Resources/applet.icns" || true
  rm -f "$APP/Contents/Resources/Assets.car" || true
  /usr/libexec/PlistBuddy -c "Delete :CFBundleIconName" "$APP/Contents/Info.plist" >/dev/null 2>&1 || true
  codesign --force --sign - "$APP" >/dev/null 2>&1 || true
  touch "$APP" || true
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP" >/dev/null 2>&1 || true
fi

echo
echo "Done. Clip Cutter is in the Applications folder inside your home folder."
echo "Clips are saved in Movies > Clip Cutter unless you pick another folder in the app."
open -R "$APP"
open "$APP"
