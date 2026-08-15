#!/usr/bin/env python3
"""
Migrate Android launcher icons (mipmap-*) and adaptive-icon layer assets to
HarmonyOS media resources.

Android adaptive icons live in mipmap-anydpi-v26 as XML referencing:
    @drawable/<bg>  +  @mipmap/<fg>  +  @drawable/<mono>

HarmonyOS uses a single $media:app_icon for the home-screen launcher, but the
alternate-icon PNGs (icon_2_launcher .. icon_6_launcher, foregrounds,
backgrounds) are needed for the in-app "change app icon" feature, which we
migrate 1:1.

This script:
  - Copies every raster (png/webp) from mipmap-{xxxhdpi,xxhdpi,xhdpi,hdpi,mdpi}
    at the highest available density into HarmonyOS media, skipping duplicates.
  - The foreground/background layer drawables referenced by adaptive-icon XMLs
    were already migrated by convert_rasters.py / convert_vectors.py (they live
    in drawable-*/drawable/). This script only handles the mipmap raster set.
  - Adaptive-icon XMLs themselves are NOT portable (HarmonyOS has no equivalent
    drawable-composition format); the layering is reproduced in ArkTS code where
    the alternate-icon feature is implemented.
"""

import os
import shutil
import sys

# 按需改为本机路径: 安卓端 (Telegram for Android 源码) res 目录与本仓库 media 目录
ANDROID_RES = os.environ.get('TA_RES', r'..\Telegram\TMessagesProj\src\main\res')
HARMONYOS_MEDIA = os.environ.get('TGOH_MEDIA', r'..\harmonyos-telegram\entry\src\main\resources\base\media')

MIPMAP_DIRS = [
    'mipmap-xxxhdpi',
    'mipmap-xxhdpi',
    'mipmap-xhdpi',
    'mipmap-hdpi',
    'mipmap-mdpi',
    'mipmap-anydpi-v26',
]

RASTER_EXT = ('.png', '.webp', '.jpg', '.jpeg')


def main():
    os.makedirs(HARMONYOS_MEDIA, exist_ok=True)
    existing = {os.path.splitext(f)[0] for f in os.listdir(HARMONYOS_MEDIA)}

    copied = 0
    skipped_xml = 0
    skipped_existing = 0
    skipped_dup = 0
    seen = set()

    for d in MIPMAP_DIRS:
        ddir = os.path.join(ANDROID_RES, d)
        if not os.path.isdir(ddir):
            continue
        for f in sorted(os.listdir(ddir)):
            if f.endswith('.xml'):
                skipped_xml += 1
                continue
            if not f.lower().endswith(RASTER_EXT):
                continue
            stem = f
            for ext in RASTER_EXT:
                if stem.lower().endswith(ext):
                    stem = stem[:-len(ext)]
                    break
            if stem in seen or stem in existing:
                if stem in existing:
                    skipped_existing += 1
                else:
                    skipped_dup += 1
                seen.add(stem)
                continue
            seen.add(stem)
            src = os.path.join(ddir, f)
            ext = os.path.splitext(f)[1]
            dst = os.path.join(HARMONYOS_MEDIA, stem + ext)
            shutil.copy2(src, dst)
            copied += 1

    print('=== Launcher Icon Migration Complete ===')
    print('Copied:               %d' % copied)
    print('Skipped (already exist): %d' % skipped_existing)
    print('Skipped (density dup):   %d' % skipped_dup)
    print('Skipped (adaptive XML):  %d  (layered icons reproduced in ArkTS code)' % skipped_xml)
    total = len([f for f in os.listdir(HARMONYOS_MEDIA) if os.path.isfile(os.path.join(HARMONYOS_MEDIA, f))])
    print('Total files in HarmonyOS media dir now: %d' % total)


if __name__ == '__main__':
    main()
