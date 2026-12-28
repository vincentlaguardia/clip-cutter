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
@@SERVER@@
CLIPCUTTER_EOF

cat > "$SUPPORT/index.html" <<'CLIPCUTTER_EOF'
@@PAGE@@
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
@@ICON@@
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
