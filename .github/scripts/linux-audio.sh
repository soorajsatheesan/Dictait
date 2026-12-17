#!/bin/bash
# Give headless PortAudio a real PulseAudio endpoint and a silent monitor source.
set -euo pipefail
pulseaudio --start --exit-idle-time=-1
pactl load-module module-null-sink sink_name=dictait_test
pactl set-default-source dictait_test.monitor
python - <<'PY'
import sounddevice as sd
rate = int(sd.query_devices(kind="input")["default_samplerate"])
with sd.RawInputStream(samplerate=rate, channels=1, dtype="int16") as stream:
    data, _ = stream.read(1024)
    assert len(data) == 2048
PY
