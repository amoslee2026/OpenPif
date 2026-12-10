#!/usr/bin/env bash
# =============================================================================
# pd-ocr.sh — 对截图做文字识别（喂给 skill 判断 GUI 状态/报错，不依赖人工看屏）
#
#   usage:
#     bash scripts/pd/pd-ocr.sh /tmp/babelpro-pd/shots/innovus-2026....png
#     bash scripts/pd/pd-ocr.sh --latest                       # 最近一张截图
#     bash scripts/pd/pd-ocr.sh --json shot.png                # 输出 [{text,conf,box}]
#     bash scripts/pd/pd-ocr.sh --match 'ERROR|violat' shot.png # 只打印命中的行
#
#   引擎：rapidocr-onnxruntime（uv 按需拉起，模型随 wheel 分发，无需 root、无需联网推理）。
# =============================================================================
set -uo pipefail

IMG=''
JSON=0
MATCH=''
while (($#)); do
    case $1 in
        --latest)
            IMG=$(ls -t /tmp/babelpro-pd/shots/*.png 2>/dev/null | head -1)
            shift ;;
        --json)  JSON=1; shift ;;
        --match) MATCH=$2; shift 2 ;;
        -h|--help) sed -n '2,14p' "$0"; exit 0 ;;
        *) IMG=$1; shift ;;
    esac
done

if [[ -z $IMG ]]; then
    IMG=$(ls -t /tmp/babelpro-pd/shots/*.png 2>/dev/null | head -1)
fi
[[ -n $IMG && -f $IMG ]] || { echo "FAIL  找不到截图（先跑 pd-vscreen.sh shot）" >&2; exit 1; }
command -v uv >/dev/null || { echo "FAIL  缺 uv" >&2; exit 1; }

if [[ -n ${PD_OCR_PROXY:-} ]]; then
    export https_proxy=$PD_OCR_PROXY http_proxy=$PD_OCR_PROXY
fi

uv run --quiet --with rapidocr-onnxruntime python - "$IMG" "$JSON" "$MATCH" <<'PY'
import json, re, sys
from rapidocr_onnxruntime import RapidOCR

img, want_json, match = sys.argv[1], sys.argv[2] == "1", sys.argv[3]
res, _ = RapidOCR()(img)
items = [{"text": t, "conf": round(float(c), 3),
          "box": [[int(x), int(y)] for x, y in b]} for b, t, c in (res or [])]
if match:
    rx = re.compile(match, re.I)
    items = [i for i in items if rx.search(i["text"])]
if want_json:
    print(json.dumps(items, ensure_ascii=False, indent=1))
else:
    for i in items:
        print(f'{i["conf"]:.2f}  {i["text"]}')
    print(f"-- {len(items)} 行 --")
PY
