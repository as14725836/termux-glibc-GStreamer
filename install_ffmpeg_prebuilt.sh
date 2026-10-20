#!/usr/bin/env bash
# 用 as14725836/glibc-packages 里预编译好的 FFmpeg 8.1.1（aarch64 / Termux glibc ABI）
# 取代 meson 的 FFmpeg.wrap fallback（原本会从源码编一份 7.1.1）。
#
# 这条流水线的 runner 是 ubuntu-24.04-arm（原生 aarch64），安装前缀就是
# /data/data/com.termux/files/usr/glibc，与包内路径完全一致，所以解包后
# 直接覆盖即可，不需要交叉编译。
#
# 产物布局（gst-libav 靠 pkg-config 发现它们）：
#   $PREFIX/lib/libav*.so*            实体 + soname 链接
#   $PREFIX/lib/pkgconfig/libav*.pc
#   $PREFIX/include/libav*/...        头文件
set -u

PREFIX="${INSTALL_ROOT:-/data/data/com.termux/files/usr/glibc}"
URL="${FFMPEG_PKG_URL:-https://github.com/as14725836/glibc-packages/releases/download/packages-39239132896/ffmpeg-glibc-8.1.1-1-aarch64.pkg.tar.xz}"
CACHE="${FFMPEG_PKG_CACHE:-/tmp/ffmpeg-pkg}"
TERMUX_GLIBC="/data/data/com.termux/files/usr/glibc"

log() { echo "[ffmpeg-pkg] $*"; }
die() { echo "[ffmpeg-pkg][FATAL] $*" >&2; exit 1; }

mkdir -p "$CACHE" "$PREFIX/lib" "$PREFIX/include" "$PREFIX/lib/pkgconfig" || die "无法创建目录"
f="$CACHE/$(basename "$URL")"
if [ ! -s "$f" ]; then
  log "下载 $(basename "$URL")"
  curl -fL --retry 3 --retry-delay 2 -m 900 -o "$f" "$URL" || die "下载失败: $URL"
fi
[ -s "$f" ] || die "下载得到空文件"

STAGE="$(mktemp -d /tmp/ffmpeg-stage.XXXXXX)" || die "mktemp 失败"
tar -xf "$f" -C "$STAGE" || die "解包失败"
ROOT="$(find "$STAGE" -maxdepth 12 -type d -path '*glibc/include/libavcodec' 2>/dev/null | head -n 1)"
[ -n "$ROOT" ] || die "解包后找不到 glibc/include/libavcodec"
ROOT="$(dirname "$(dirname "$ROOT")")"
log "包根目录: $ROOT"
log "包内版本: $(sed -n 's/^Version: *//p' "$ROOT/lib/pkgconfig/libavcodec.pc" 2>/dev/null)"

#--------------------------------------------------------------------------
# 1) 拷贝库文件
#    - libav* / libsw* / libpostproc*：实体 + soname + 无版本号的 .so 全要（链接需要）
#    - 其余（libass/libvpx/libx264/...）：只拷带版本号的实体与 soname 链接，
#      不覆盖前面步骤已经自己编译好的无版本号 .so（例如 libvpx.so -> 1.14.0），
#      避免把 gst 的 vpx/theora 插件构建环境换掉。
#--------------------------------------------------------------------------
for src in "$ROOT"/lib/*; do
  [ -e "$src" ] || continue
  name="$(basename "$src")"
  dst="$PREFIX/lib/$name"
  case "$name" in
    libav*|libsw*|libpostproc*)
      cp -a "$src" "$dst" || die "拷贝 $name 失败"
      ;;
    *.so.*)
      cp -a "$src" "$dst" || die "拷贝 $name 失败"
      ;;
    *.so)
      [ -e "$dst" ] && continue
      cp -a "$src" "$dst" || die "拷贝 $name 失败"
      ;;
  esac
done

# 头文件：只装 ffmpeg 自己的，别覆盖 vpx/theora/x264 的（那些由前面的步骤提供）
for d in "$ROOT"/include/libav* "$ROOT"/include/libsw* "$ROOT"/include/libpostproc; do
  [ -d "$d" ] || continue
  cp -a "$d" "$PREFIX/include/" || die "拷贝 include/$(basename "$d") 失败"
done

# pkg-config：只装 ffmpeg 家族的 .pc
for pc in "$ROOT"/lib/pkgconfig/libav*.pc "$ROOT"/lib/pkgconfig/libsw*.pc; do
  [ -f "$pc" ] || continue
  cp -a "$pc" "$PREFIX/lib/pkgconfig/" || die "拷贝 $(basename "$pc") 失败"
done

#--------------------------------------------------------------------------
# 2) 修 .pc：prefix 对齐；并给 Libs 追加 -Wl,--allow-shlib-undefined
#
# 为什么必须加：这批包是按 glibc 2.44 编的（libavutil/libavfilter 里有
# GLIBC_2.44 版本符号），而 runner 是 Ubuntu 24.04（glibc 2.39）。
# meson 的 dependency('libavcodec') 会编一个测试程序去链接它，链接可执行
# 文件时 ld 会去 runner 的 libc 里解析这些版本符号，必然失败，于是报
#   gst-libav| Run-time dependency libavcodec found: NO
# 然后退回 wrap 里从源码编译 FFmpeg 7.1.1 —— 正好是我们要避开的。
#--------------------------------------------------------------------------
for pc in "$PREFIX"/lib/pkgconfig/libav*.pc "$PREFIX"/lib/pkgconfig/libsw*.pc; do
  [ -f "$pc" ] || continue
  sed -i "s#$TERMUX_GLIBC#$PREFIX#g" "$pc"
  if ! grep -q -- '--allow-shlib-undefined' "$pc"; then
    sed -i -E 's|^(Libs:.*)$|\1 -Wl,--allow-shlib-undefined|' "$pc"
  fi
done

#--------------------------------------------------------------------------
# 3) 补包外运行时依赖
#    包的 DT_NEEDED 里有 libdav1d.so.7、libogg.so.0（libtheora 需要），
#    libavfilter -> libass -> fontconfig / freetype / fribidi / harfbuzz。
#    harfbuzz -> libglib-2.0.so.0 交给设备（GStreamer 本身就跑在 glib 上）。
#--------------------------------------------------------------------------
DEPS="libdav1d7 libogg0 libfontconfig1 libfreetype6 libfribidi0 libharfbuzz0b libgraphite2-3 libexpat1 libpng16-16t64 libbrotli1 libbz2-1.0 zlib1g"
missing_apt=""
for p in $DEPS; do
  sudo apt-get install -y -qq --no-install-recommends "$p" >/dev/null 2>&1 || missing_apt="$missing_apt $p"
done
[ -n "$missing_apt" ] && log "  WARN: apt 未装上:$missing_apt"
sudo ldconfig 2>/dev/null || true

python3 - "$PREFIX" <<'PY'
import os, subprocess, sys, shutil
prefix = sys.argv[1]
libdir = os.path.join(prefix, "lib")

# 设备自己提供的（glibc 本体 + libstdc++/libgcc；glib 由 GStreamer 保证存在）
SYSTEM = {
    "libc.so.6", "libm.so.6", "libdl.so.2", "libpthread.so.0", "librt.so.1",
    "libstdc++.so.6", "libgcc_s.so.1", "ld-linux-aarch64.so.1", "libmvec.so.1",
    "libglib-2.0.so.0", "libgobject-2.0.so.0", "libgmodule-2.0.so.0",
}

cache = {}
out = subprocess.run(["ldconfig", "-p"], capture_output=True, text=True).stdout
for line in out.splitlines():
    if "=>" not in line:
        continue
    left, right = line.split("=>", 1)
    parts = left.split()
    if not parts:
        continue
    cache.setdefault(parts[0], right.strip())

def needed(p):
    try:
        d = subprocess.run(["readelf", "-d", p], capture_output=True, text=True).stdout
    except Exception:
        return []
    res = []
    for line in d.splitlines():
        if "(NEEDED)" in line and "[" in line:
            res.append(line.split("[", 1)[1].rstrip("]").strip())
    return res

copied, unresolved = [], set()
for _ in range(12):
    present = set(os.listdir(libdir))
    progressed = False
    for name in sorted(present):
        if ".so" not in name:
            continue
        p = os.path.join(libdir, name)
        if os.path.islink(p) or not os.path.isfile(p):
            continue
        for so in needed(p):
            if so in present or so in SYSTEM:
                continue
            src = cache.get(so)
            if not src or not os.path.exists(src):
                unresolved.add(so)
                continue
            # 真实文件放到 *.pkgreal，soname 用符号链接指过去。
            # 这样后面 `meson install` 想装同名 soname 符号链接时（例如 GStreamer
            # 自带 libpng16 子项目），meson 会先 unlink 现有符号链接再重建；
            # 若我们直接放普通文件，meson 会报
            #   ERROR: Destination '.../libpng16.so.16' already exists and is not a symlink
            real = so + ".pkgreal"
            dst = os.path.join(libdir, so)
            dstr = os.path.join(libdir, real)
            try:
                shutil.copyfile(os.path.realpath(src), dstr)
                os.chmod(dstr, 0o644)
                if os.path.lexists(dst):
                    os.unlink(dst)
                os.symlink(real, dst)
            except Exception:
                unresolved.add(so)
                continue
            present.add(so)
            copied.append((so, os.path.realpath(src)))
            progressed = True
    if not progressed:
        break

for so, src in copied:
    print(f"[ffmpeg-pkg]   + {so} <- {src}")
if copied:
    print(f"[ffmpeg-pkg]   共补 {len(copied)} 个运行时库")
left = sorted(x for x in unresolved if x not in SYSTEM)
if left:
    print("[ffmpeg-pkg]   WARN: 仍未解析(设备侧需自带): " + " ".join(left))
else:
    print("[ffmpeg-pkg]   DT_NEEDED 闭包已闭合（glibc/glib 由设备提供）")
PY

#--------------------------------------------------------------------------
# 4) 预检：按 gst-libav 的方式做一次 pkg-config + 链接测试
#--------------------------------------------------------------------------
tmpc="$(mktemp /tmp/ffcheck.XXXXXX.c)"
cat > "$tmpc" <<'C'
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/avutil.h>
#include <libavfilter/avfilter.h>
int main(void) { return (int)(avcodec_version() && avformat_version() && avfilter_version()); }
C
export PKG_CONFIG_PATH="$PREFIX/lib/pkgconfig:${PKG_CONFIG_PATH:-}"
if gcc "$tmpc" -o /tmp/ffcheck.bin $(pkg-config --cflags --libs libavcodec libavformat libavutil libavfilter) 2>/tmp/ffcheck.err; then
  log "链接自检通过（libavcodec $(pkg-config --modversion libavcodec)）"
else
  cat /tmp/ffcheck.err
  die "链接自检失败，gst-libav 会退回到 wrap 里的 FFmpeg 7.1.1"
fi
rm -f "$tmpc" /tmp/ffcheck.bin

log "  pkg-config 版本:"
pkg-config --modversion libavcodec libavformat libavutil libavfilter 2>/dev/null | sed 's/^/    /' || true
for want in libavcodec libavformat libavutil libavfilter; do
  pkg-config --exists "$want" || die "$want.pc 不可用"
done

log "OK: FFmpeg 8.1.1 预编译包就绪 @ $PREFIX"
rm -rf "$STAGE"