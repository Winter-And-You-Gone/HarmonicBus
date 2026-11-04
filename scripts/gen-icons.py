"""
从仓库根目录的 logo.png 生成各端应用图标。

用法（仓库根目录）：
    python scripts/gen-icons.py

生成：
    Android   app/android/app/src/main/res/mipmap-*/ic_launcher.png  (48/72/96/144/192)
    HarmonyOS harmonyos/entry/src/main/resources/base/media/app_icon.png (512)
              harmonyos/AppScope/resources/base/media/app_icon.png     (512)
    Windows   app/windows/runner/resources/app_icon.ico             (16..256 多尺寸)
    应用内   app/assets/brand_mark.png                              (72, 标题栏 18dp @4x)
              harmonyos/entry/src/main/resources/rawfile/brand_mark.png (72)

设计说明：
    logo.png 是黑底霓虹线条，四角不透明。直接塞进圆形/圆角图标会露出黑角，
    所以这里按各端惯例做裁剪：
      - Android：旧式 ic_launcher 是方形 PNG，系统会自行套用形状，保留方图即可。
      - HarmonyOS：应用图标由系统套圆角遮罩，同样保留方图。
      - Windows：ico 多尺寸，方图即可。
    三端都不需要额外圆角处理，因此这里只做高质量的缩放。
"""

import os
import shutil
import sys

from PIL import Image

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SRC = os.path.join(ROOT, "logo.png")

ANDROID_DENSITIES = {
    "mipmap-mdpi": 48,
    "mipmap-hdpi": 72,
    "mipmap-xhdpi": 96,
    "mipmap-xxhdpi": 144,
    "mipmap-xxxhdpi": 192,
}

HARMONY_ICONS = [
    os.path.join(ROOT, "harmonyos", "entry", "src", "main", "resources", "base", "media", "app_icon.png"),
    os.path.join(ROOT, "harmonyos", "AppScope", "resources", "base", "media", "app_icon.png"),
]
HARMONY_SIZE = 512

# 启动窗口图标单独一张 256×256。
#
# DevEco 的 start-window-icon-check 建议启动图标不超过 256×256：
# 它只在启动那一瞬显示，512 只会白白拖慢启动。
# 不能直接把 app_icon 降到 256——桌面图标也用它，会变模糊。
START_ICON_SIZE = 256
START_ICONS = [
    os.path.join(
        ROOT, "harmonyos", "entry", "src", "main", "resources", "base", "media",
        "start_window_icon.png",
    ),
]

# 应用内品牌标识（标题栏 "HarmonicBus" 前面那个 18×18 方块）。
#
# 用的就是软件图标本身，而不是再画一个图标字体。
# 之前两端都用 Material 的 graphic_eq（波形线框）当品牌标，
# 与 logo.png 的霓虹波浪完全不是一回事——用户反馈
# “软件图标已经换了，软件内的图标还没换”。
# 72px = 18dp × 4，够高分屏展示。
BRAND_MARK_SIZE = 72
BRAND_MARKS = [
    os.path.join(ROOT, "app", "assets", "brand_mark.png"),
    os.path.join(
        ROOT, "harmonyos", "entry", "src", "main", "resources", "rawfile",
        "brand_mark.png",
    ),
]

WINDOWS_ICO = os.path.join(ROOT, "app", "windows", "runner", "resources", "app_icon.ico")
# 托盘图标必须与软件图标是同一份字节：app/test/real_bridge_test.dart 里有
# 「托盘图标与软件图标一致」的断言（现场反馈过两处图标不一致）。
TRAY_ICO = os.path.join(ROOT, "app", "assets", "tray_icon.ico")
WINDOWS_SIZES = [16, 24, 32, 48, 64, 128, 256]


def resize_square(img: Image.Image, size: int) -> Image.Image:
    """等比缩放到 size×size；源图已是正方形，直接 LANCZOS。"""
    return img.resize((size, size), Image.LANCZOS)


def main() -> int:
    if not os.path.exists(SRC):
        print(f"logo not found: {SRC}", file=sys.stderr)
        return 1

    src = Image.open(SRC).convert("RGBA")
    if src.width != src.height:
        # 非正方形时居中裁成正方形，避免拉伸变形。
        side = min(src.width, src.height)
        left = (src.width - side) // 2
        top = (src.height - side) // 2
        src = src.crop((left, top, left + side, top + side))
        print(f"cropped to square: {side}x{side}")

    written = []

    for folder, size in ANDROID_DENSITIES.items():
        out = os.path.join(
            ROOT, "app", "android", "app", "src", "main", "res", folder, "ic_launcher.png"
        )
        if not os.path.isdir(os.path.dirname(out)):
            print(f"skip (no dir): {folder}")
            continue
        resize_square(src, size).save(out, "PNG", optimize=True)
        written.append((out, size))

    for out in HARMONY_ICONS:
        if not os.path.isdir(os.path.dirname(out)):
            print(f"skip (no dir): {out}")
            continue
        resize_square(src, HARMONY_SIZE).save(out, "PNG", optimize=True)
        written.append((out, HARMONY_SIZE))

    for out in BRAND_MARKS:
        if not os.path.isdir(os.path.dirname(out)):
            print(f"skip (no dir): {out}")
            continue
        resize_square(src, BRAND_MARK_SIZE).save(out, "PNG", optimize=True)
        written.append((out, BRAND_MARK_SIZE))

    for out in START_ICONS:
        if not os.path.isdir(os.path.dirname(out)):
            print(f"skip (no dir): {out}")
            continue
        resize_square(src, START_ICON_SIZE).save(out, "PNG", optimize=True)
        written.append((out, START_ICON_SIZE))

    if os.path.isdir(os.path.dirname(WINDOWS_ICO)):
        # ico 用多尺寸，Windows 会按显示场景挑最合适的一档。
        # 坑：Pillow 只认**基底帧**的尺寸集合，必须用最大那张做 save 的受体，
        # 否则只会写进第一帧的尺寸（实测曾只生成 16x16）。
        frames = [resize_square(src, s) for s in WINDOWS_SIZES]
        frames[-1].save(
            WINDOWS_ICO,
            format="ICO",
            sizes=[(s, s) for s in WINDOWS_SIZES],
        )
        written.append((WINDOWS_ICO, "multi"))

        # 托盘图标用同一份字节，避免两套视觉（有测试断言两者完全相等）。
        if os.path.isdir(os.path.dirname(TRAY_ICO)):
            shutil.copyfile(WINDOWS_ICO, TRAY_ICO)
            written.append((TRAY_ICO, "multi"))

    for path, size in written:
        rel = os.path.relpath(path, ROOT)
        print(f"  {rel}  ({size})")
    print(f"wrote {len(written)} icon files")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
