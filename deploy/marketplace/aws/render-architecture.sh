#!/usr/bin/env bash
# SVG -> PNG 1560x878 (требование площадки). Нужен cairosvg: python3 -m venv V && V/bin/pip install cairosvg
set -euo pipefail
d=$(cd "$(dirname "$0")" && pwd)
py=${CAIROSVG_PYTHON:-python3}
"$py" -I -c 'import sys,cairosvg; cairosvg.svg2png(url=sys.argv[1], write_to=sys.argv[2], output_width=1560, output_height=878)' "$d/architecture.svg" "$d/architecture.png"
python3 -I - "$d/architecture.png" <<'PY'
import struct,sys
b=open(sys.argv[1],'rb').read(24); w,h=struct.unpack('>II',b[16:24]); print(w,h); sys.exit(0 if (w,h)==(1560,878) else 1)
PY
