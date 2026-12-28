# Clip Cutter

A small Mac app for saving just one part of a YouTube video. Paste a link, mark the start and end while it plays, and download the clip.

![Clip Cutter](docs/screenshot.png)

## Install

You need a Mac with [Homebrew](https://brew.sh). Paste this into Terminal:

```
curl -fsSL https://raw.githubusercontent.com/vincentlaguardia/clip-cutter/main/install-clip-cutter.sh -o /tmp/install-clip-cutter.sh && bash /tmp/install-clip-cutter.sh
```

The installer adds yt-dlp and ffmpeg if they're missing and puts Clip Cutter in the Applications folder inside your home folder. Run it again to update or repair the app.

## Features

- Saves MP4 video, or sound only as WAV or MP3
- Cuts on the exact moment, or keeps the original quality untouched
- Saves to any folder you pick
- Updates its downloader from inside the app, for when YouTube changes something

## How it works

The app is a small Python server that only your own computer can reach, plus a page that opens in your browser. [yt-dlp](https://github.com/yt-dlp/yt-dlp) and [ffmpeg](https://ffmpeg.org) do the downloading and cutting.

| File | What it is |
| --- | --- |
| `app/server.py` | Runs the downloads |
| `app/index.html` | The window you see |
| `installer-template.sh` | The installer, without the app inside |
| `build.py` | Packs it all into `install-clip-cutter.sh` |

After changing anything in `app/`, run `python3 build.py` to rebuild the installer.

## Uninstall

Delete `~/Applications/Clip Cutter.app` and `~/Library/Application Support/Clip Cutter`.

## Please note

Only download videos you have the rights or permission to use. YouTube's terms restrict downloading.
