#!/usr/bin/env bash
# =============================================================================
# pd-vscreen.sh — 在 远端节点 的**虚拟屏**上跑 EDA GUI 并截图，不打扰本机屏幕
#
#   usage:
#     bash scripts/pd/pd-vscreen.sh start  [--display :77] [--geometry 1920x1080]
#     bash scripts/pd/pd-vscreen.sh launch [--display :77] --tool innovus [--workdir '~/Thead/temp'] [-- <args>]
#     bash scripts/pd/pd-vscreen.sh shot   [--display :77] [--out /tmp/x.png] [--root] [--ocr]
#     bash scripts/pd/pd-vscreen.sh send -- 'source /path/flow.tcl'
#     bash scripts/pd/pd-vscreen.sh status [--display :77]
#     bash scripts/pd/pd-vscreen.sh stop   [--display :77]
#
#   原理：Xvfb 跑在 远端节点，工具 DISPLAY=:NN 渲染进虚拟屏；Xvfb 的 -fbdir 把帧缓冲
#   实时落成 XWD 文件，本地取回后转 PNG（纯 stdlib 解码，无需远端 xwd/ImageMagick）。
#   全流程不需要 X11 转发，ssh 断开也不影响工具生存。
# =============================================================================
set -uo pipefail

# EDA 工具配置（REMOTE_ROOT / EDA_INVS_BIN 的唯一来源，见 AGENTS.md §7 第 10 条）
# shellcheck disable=SC1091
source "${EDA_TOOLS_CONF:-$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../../config/eda_tools.sh}" \
    || { echo "$(basename "$0"): 缺 config/eda_tools.sh" >&2; exit 1; }

HOST=${PD_HOST:-${EDA_NODE:-远端节点}}
ENVSH=${PD_ENVSH:-}
[[ -n $ENVSH ]] || ENVSH="$EDA_REMOTE_ENV_SH"
DISP=':77'
GEOM='1920x1080'
TOOL=innovus
WORKDIR="$REMOTE_ROOT/temp"
OUT=''
CROP=1
OCR=0
CMD=${1:-}
[[ -n $CMD ]] && shift

while (($#)); do
    case $1 in
        --display)  DISP=$2; shift 2 ;;
        --geometry) GEOM=$2; shift 2 ;;
        --tool)     TOOL=$2; shift 2 ;;
        --workdir)  WORKDIR=$2; shift 2 ;;
        --out)      OUT=$2; shift 2 ;;
        --root)     CROP=0; shift ;;
        --ocr)      OCR=1; shift ;;
        -H|--host)  HOST=$2; shift 2 ;;
        --)         shift; break ;;
        -h|--help)  sed -n '2,18p' "$0"; exit 0 ;;
        *) echo "unknown arg: $1" >&2; exit 2 ;;
    esac
done
EXTRA=("$@")

HERE=$(dirname "$(readlink -f "$0")")
FB=/tmp/pd-vs${DISP#:}
say() { printf '  [%s] %s\n' "$1" "$2"; }
rsh() { ssh -o BatchMode=yes -o ServerAliveInterval=30 "$HOST" "$@"; }

case $CMD in
start)
    if rsh "test -e /tmp/.X11-unix/X${DISP#:}"; then
        say OK "Xvfb ${DISP} 已存在（复用）"
    else
        # Xvfb 会继承 ssh 通道 fd 让 ssh 不退出：用 timeout 兜住，随后轮询 socket 确认
        timeout 8 ssh -o BatchMode=yes "$HOST" \
            "mkdir -p $FB; setsid nohup Xvfb $DISP -screen 0 ${GEOM}x24 -nolisten tcp -fbdir $FB >$FB/xvfb.log 2>&1 </dev/null &" >/dev/null 2>&1 || true
        ok=0
        for _ in $(seq 1 30); do
            rsh "test -e /tmp/.X11-unix/X${DISP#:}" 2>/dev/null && { ok=1; break; }
            sleep 0.5
        done
        if ((ok)); then
            say OK "Xvfb ${DISP} @ ${GEOM} 已启动，fbdir=$FB"
        else
            say FAIL "Xvfb 启动失败"
            rsh "tail -5 $FB/xvfb.log" >&2 || true
            exit 1
        fi
    fi
    ;;
launch)
    EXTRA_Q=''
    ((${#EXTRA[@]})) && EXTRA_Q=$(printf '%q ' "${EXTRA[@]}")
    rsh "if [ -r $ENVSH ]; then source $ENVSH >/dev/null 2>&1 || true; fi
         _wd=$WORKDIR
         case \$_wd in \"~\"/*) _wd=\$HOME/\${_wd#\~/} ;; esac
         mkdir -p $FB
         test -p $FB/in.fifo || mkfifo $FB/in.fifo
         setsid nohup sh -c 'tail -f /dev/null > $FB/in.fifo' </dev/null >/dev/null 2>&1 &
         sleep 0.3
         setsid nohup env -C \"\$_wd\" DISPLAY=$DISP $TOOL $EXTRA_Q < $FB/in.fifo >$FB/$TOOL.log 2>&1 &
         sleep 1; echo \"pid=\$!\"" | sed "s/^/      /"
    say OK "已用 DISPLAY=$DISP 启动 $TOOL（stdin=$FB/in.fifo，log=$FB/$TOOL.log）"
    ;;
status)
    rsh "ps -u \$USER -o pid,etime,cmd | grep -E 'Xvfb ${DISP#:}|$TOOL' | grep -v grep | head -6" | sed 's/^/      /'
    rsh "xwininfo -display $DISP -root -tree 2>/dev/null | grep -v 'has no name' | head -12" | sed 's/^/      /'
    ;;
send)
    # 向工具 stdin 写一行（Innovus 可直接喂 Tcl，如 'source /path/x.tcl'）
    [[ -p $FB/in.fifo ]] || { echo "FAIL  $FB/in.fifo 不存在（先 launch）" >&2; exit 1; }
    rsh "printf '%s\\n' \"$*\" > $FB/in.fifo" && say OK "已发送：$*"
    ;;
shot)
    [[ -n $OUT ]] || { mkdir -p /tmp/babelpro-pd/shots; OUT=/tmp/babelpro-pd/shots/${TOOL}-$(date +%Y%m%d-%H%M%S).png; }
    mkdir -p /tmp/babelpro-pd/shots
    tmp=/tmp/babelpro-pd/shots/.fb.xwd
    rsh "cat $FB/Xvfb_screen0" >"$tmp" || { echo "FAIL  取帧缓冲失败（Xvfb 未用 -fbdir 启动？）" >&2; exit 1; }
    # 取窗口绝对几何用于裁剪
    geo=''
    if ((CROP)); then
        geo=$(rsh "id=\$(xwininfo -display $DISP -root -tree 2>/dev/null | grep -i -E 'Innovus|Tempus|Voltus|Genus|Implementation System' | grep -v 'Selection Owner' | head -1 | awk '{print \$1}'); [ -n \"\$id\" ] && xwininfo -display $DISP -id \$id 2>/dev/null | awk '/Absolute upper-left X/{x=\$NF}/Absolute upper-left Y/{y=\$NF}/Width:/{w=\$NF}/Height:/{h=\$NF}END{if(w)print x,y,w,h}'")
    fi
    python3 - "$tmp" "$OUT" "$geo" <<'PY'
import sys, struct
from PIL import Image
src, out, geo = sys.argv[1], sys.argv[2], sys.argv[3].strip()
b = open(src, "rb").read()
hdr_size, = struct.unpack(">I", b[0:4])
fmt, depth, w, h = struct.unpack(">IIII", b[8:24])
byte_order, = struct.unpack(">I", b[28:32])
bpp, bpl = struct.unpack(">II", b[44:52])
img = Image.frombytes("RGB", (w, h), b[hdr_size:], "raw", "BGRX" if byte_order == 0 else "XRGB", bpl)
if geo:
    x, y, cw, ch = (int(v) for v in geo.split())
    img = img.crop((max(0, x), max(0, y), min(w, x + cw), min(h, y + ch)))
img.save(out)
print(f"OK    XWD {w}x{h} depth={depth} bpp={bpp} -> {out} ({img.size[0]}x{img.size[1]})")
PY
    rc=$?
    ((rc == 0 && OCR)) && bash "$HERE/pd-ocr.sh" "$OUT"
    exit $rc
    ;;
stop)
    rsh "pkill -TERM -u \$USER -f 'Xvfb $DISP' 2>/dev/null; pkill -TERM -u \$USER -f 'bin/64bit/$TOOL' 2>/dev/null; pkill -TERM -u \$USER -f 'tail -f /dev/null > $FB/in.fifo' 2>/dev/null; sleep 1; echo stopped"
    say OK "已请求停止 Xvfb ${DISP} 与 $TOOL"
    ;;
*)
    sed -n '2,18p' "$0"; exit 2 ;;
esac
