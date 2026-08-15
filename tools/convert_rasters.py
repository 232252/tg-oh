#!/usr/bin/env python3
"""
Migrate Android raster drawables (PNG/WebP) to HarmonyOS media resources.

Strategy:
  - For each unique drawable basename, pick the highest-density source available:
      drawable-xxxhdpi > drawable-xxhdpi > drawable-xhdpi > drawable-hdpi
      > drawable-mdpi > drawable-nodpi
  - Copy as-is, preserving extension (.webp stays .webp, .png stays .png).
  - Nine-patch (.9.png) basenames: HarmonyOS media names cannot contain an extra
    dot, so `foo.9` becomes `foo_9.png`. (HarmonyOS does not natively parse the
    Android 1px nine-patch border; callers treat these as stretchable images.
    The 1px guide border is stripped below so it does not render as a visible
    frame, except when PIL is unavailable — in which case the file is copied
    verbatim with a warning.)
  - Skip true monetization assets (premium / stars / sponsored / boost /
    giveaway / monetize / fragment / noads). Functional icons that happen to
    share substrings (e.g. calls_menu_headset, msg_download_settings) are KEPT.
  - Skip files that already exist in the HarmonyOS media dir.
  - Launcher mipmaps are handled separately by convert_launcher.py.
"""

import os
import re
import shutil
import sys

try:
    from PIL import Image  # type: ignore
    HAS_PIL = True
except Exception:
    HAS_PIL = False

# 按需改为本机路径: 安卓端 (Telegram for Android 源码) res 目录与本仓库 media 目录
ANDROID_RES = os.environ.get('TA_RES', r'..\Telegram\TMessagesProj\src\main\res')
HARMONYOS_MEDIA = os.environ.get('TGOH_MEDIA', r'..\harmonyos-telegram\entry\src\main\resources\base\media')

# Density search order, highest first.
DENSITY_DIRS = [
    'drawable-xxxhdpi',
    'drawable-xxhdpi',
    'drawable-xhdpi',
    'drawable-hdpi',
    'drawable-mdpi',
    'drawable-nodpi',
]

RASTER_EXT = ('.webp', '.png', '.jpg', '.jpeg')

# Basenames whose ONLY purpose is ads / premium membership / Stars monetization.
# Tight list — verified by hand. Functional icons are intentionally NOT here.
SKIP_KEYWORDS = [
    'premium', 'stars', 'sponsored', 'boost', 'giveaway', 'monetize',
    'fragment', 'noads',
]

# Exact-match extra exclusions (assets with non-obvious names).
SKIP_EXACT = {
    'large_ads_info', 'large_boosts', 'large_monetize',
    'menu_feature_noads', 'menu_feature_premium',
    'menu_stars_gift', 'menu_gift',
    'mini_boost_badge', 'mini_boost_button',
    'mini_boost_profile_badge', 'mini_boost_profile_badge2',
    'mini_boost_remove', 'mini_gift',
    'msg_gift_premium', 'msg_input_gift',
    'msg_mini_premiumlock', 'msg_premium_ads',
    'msg_premium_avatar', 'msg_premium_badge',
    'msg_premium_emoji', 'msg_premium_icons',
    'msg_premium_limits', 'msg_premium_liststar',
    'msg_premium_lock2', 'msg_premium_normal',
    'msg_premium_prolfilestar', 'msg_premium_reactions',
    'msg_premium_speed', 'msg_premium_stickers',
    'msg_premium_translate', 'msg_premium_uploads',
    'msg_premium_voice', 'msg_settings_premium',
    'premium_colors', 'premium_status', 'premium_tags', 'premium_wallpaper',
    'googlepay_button_no_shadow_background_image.9',
    'googlepay_button_overlay',
    'filled_gift_premium', 'filled_giveaway_premium',
    'filled_giveaway_stars', 'filled_limit_boost',
    'filled_premium_away', 'filled_premium_bots',
    'filled_premium_business', 'filled_premium_camera',
    'filled_premium_chatlink', 'filled_premium_hours',
    'filled_premium_intro', 'filled_premium_status2',
    'filled_boost_plus',
}


def should_skip(basename):
    """Return True if this asset is pure monetization and must be excluded."""
    if basename in SKIP_EXACT:
        return True
    # Word-boundary keyword check on the basename.
    for kw in SKIP_KEYWORDS:
        if re.search(r'(^|_)' + kw + r'(_|$)', basename):
            return True
    return False


def find_source(basename):
    """Return (source_path, extension) for the highest-density copy, or None."""
    for d in DENSITY_DIRS:
        for ext in RASTER_EXT:
            cand = os.path.join(ANDROID_RES, d, basename + ext)
            if os.path.isfile(cand):
                return cand, ext
    return None


def strip_ninepatch_border(src_path, dst_path):
    """Copy a .9.png, cropping the 1px guide border off each edge.

    Falls back to a verbatim copy if PIL is missing or the image is too small.
    """
    if not HAS_PIL:
        shutil.copy2(src_path, dst_path)
        return 'copied-verbatim-no-pil'
    try:
        with Image.open(src_path) as im:
            w, h = im.size
            if w <= 2 or h <= 2:
                shutil.copy2(src_path, dst_path)
                return 'copied-too-small'
            cropped = im.crop((1, 1, w - 1, h - 1))
            # Preserve RGBA where applicable.
            cropped.save(dst_path)
            return 'stripped'
    except Exception as e:
        shutil.copy2(src_path, dst_path)
        return 'copy-fallback:%s' % e


def main():
    if not os.path.isdir(ANDROID_RES):
        print('ERROR: Android res dir not found: %s' % ANDROID_RES)
        sys.exit(1)
    os.makedirs(HARMONYOS_MEDIA, exist_ok=True)

    # Collect existing HarmonyOS basenames (strip extension).
    existing = set()
    for f in os.listdir(HARMONYOS_MEDIA):
        base = os.path.splitext(f)[0]
        existing.add(base)
        # Also map foo_9 -> foo.9 so we don't re-import nine-patches.
        if base.endswith('_9'):
            existing.add(base[:-2] + '.9')

    # Collect all unique raster basenames across density dirs.
    all_basenames = set()
    for d in DENSITY_DIRS:
        ddir = os.path.join(ANDROID_RES, d)
        if not os.path.isdir(ddir):
            continue
        for f in os.listdir(ddir):
            if f.lower().endswith(RASTER_EXT):
                stem = f
                for ext in RASTER_EXT:
                    if stem.lower().endswith(ext):
                        stem = stem[:-len(ext)]
                        break
                all_basenames.add(stem)

    copied = 0
    skipped_existing = 0
    skipped_monetization = 0
    not_found = 0
    ninepatch = 0
    details = []

    for basename in sorted(all_basenames):
        if should_skip(basename):
            skipped_monetization += 1
            continue
        # Map basename for HarmonyOS: foo.9 -> foo_9
        ho_name = basename
        is_ninepatch = False
        if basename.endswith('.9'):
            ho_name = basename[:-2] + '_9'
            is_ninepatch = True
        if ho_name in existing or basename in existing:
            skipped_existing += 1
            continue

        found = find_source(basename)
        if not found:
            not_found += 1
            details.append('NOT FOUND in any density: %s' % basename)
            continue
        src_path, ext = found

        if is_ninepatch:
            dst = os.path.join(HARMONYOS_MEDIA, ho_name + '.png')
            status = strip_ninepatch_border(src_path, dst)
            ninepatch += 1
            details.append('NINEPATCH %s -> %s (%s)' % (basename, os.path.basename(dst), status))
        else:
            dst = os.path.join(HARMONYOS_MEDIA, ho_name + ext)
            shutil.copy2(src_path, dst)

        copied += 1

    print('=== Raster Migration Complete ===')
    print('Copied:                %d' % copied)
    print('  (of which ninepatch): %d' % ninepatch)
    print('Skipped (already exist): %d' % skipped_existing)
    print('Skipped (monetization):  %d' % skipped_monetization)
    print('Not found in any density: %d' % not_found)
    print('')
    if details:
        print('--- Details (%d) ---' % len(details))
        for d in details:
            print(d)
    print('')
    total = len([f for f in os.listdir(HARMONYOS_MEDIA) if os.path.isfile(os.path.join(HARMONYOS_MEDIA, f))])
    print('Total files in HarmonyOS media dir now: %d' % total)


if __name__ == '__main__':
    main()
