#!/usr/bin/env bash
# Waybar custom module script for Omarchy OS (`"exec": "/usr/local/bin/jync-waybar", "return-type": "json", "interval": 3`)
set -euo pipefail

STATUS="$(curl -sf --max-time 1 http://127.0.0.1:27186/api/status 2>/dev/null || true)"
if [ -z "$STATUS" ]; then
    echo '{"text":"󰄜","tooltip":"Jync daemon offline","class":"disconnected"}'
    exit 0
fi

LINUX_STATUS="$(curl -sf --max-time 1 http://127.0.0.1:27186/api/linux/status 2>/dev/null || echo '{}')"

python3 - "$STATUS" "$LINUX_STATUS" << 'PY'
import json, sys
st = json.loads(sys.argv[1])
lx = json.loads(sys.argv[2])
connected = st.get("adbConnected") or st.get("lanWsConnected") or st.get("lanUdpActive")
rtt = st.get("rttMs", -1)
disp = lx.get("display", {})
active_mon = disp.get("active", False)
if active_mon:
    text = f"󰍹 {rtt}ms" if rtt >= 0 else "󰍹 Live"
    cls = "streaming"
    tip = f"Jync Monitor active ({disp.get('mode','extend')} {disp.get('width')}x{disp.get('height')})"
elif connected:
    dev = (st.get("activeDevice") or {}).get("model") or "Android"
    text = f"󰄜 {rtt}ms" if rtt >= 0 else "󰄜"
    cls = "connected"
    tip = f"Jync connected to {dev} ({st.get('transportMode','')})"
else:
    text = "󰄜"
    cls = "idle"
    tip = "Jync ready · Click to open Control Center"
print(json.dumps({"text": text, "tooltip": tip, "class": cls}))
PY
