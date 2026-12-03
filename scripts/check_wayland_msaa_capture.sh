#!/usr/bin/env bash
export XDG_RUNTIME_DIR
XDG_RUNTIME_DIR="$(mktemp -d)"
export WAYLAND_DISPLAY=roc-ray-msaa
weston --backend=x11-backend.so --renderer=pixman --shell=kiosk-shell.so \
  --no-config --socket="$WAYLAND_DISPLAY" --idle-time=0 \
  --log="$XDG_RUNTIME_DIR/weston.log" &
weston_pid=$!
cleanup() {
  local status=$?
  kill "$weston_pid" 2>/dev/null || true
  wait "$weston_pid" 2>/dev/null || true
  if (( status != 0 )) && [[ -f "$XDG_RUNTIME_DIR/weston.log" ]]; then
    cat "$XDG_RUNTIME_DIR/weston.log"
  fi
  rm -rf "$XDG_RUNTIME_DIR"
}
trap cleanup EXIT
for ((attempt = 0; attempt < 100; attempt++)); do
  [[ -S "$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY" ]] && break
  kill -0 "$weston_pid" 2>/dev/null || break
  sleep 0.1
done
if [[ ! -S "$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY" ]]; then
  echo "Weston did not start a Wayland socket." >&2
  exit 1
fi
# Use the system Python that can import the apt-provided Pillow.
env -u DISPLAY PATH="/usr/bin:$PATH" blueprint run check-msaa-capture-roc -- --platform wayland
