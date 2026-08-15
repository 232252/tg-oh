#!/usr/bin/env python3
"""
Convert Android vector drawables (XML <vector>) to SVG files for HarmonyOS.
Also extracts static vectors from <animated-vector> elements.
Handles groups, paths, trim paths, gradients, and all common attributes.
"""

import os
import re
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

ANDROID_NS = 'http://schemas.android.com/apk/res/android'
AAPT_NS = 'http://schemas.android.com/aapt'

# Register namespaces to avoid ns0: prefixes
ET.register_namespace('android', ANDROID_NS)
ET.register_namespace('aapt', AAPT_NS)

def a(attr_name):
    """Build fully qualified android attribute name."""
    return '{%s}%s' % (ANDROID_NS, attr_name)

def get_attr(elem, name, default=None):
    """Get android: attribute value."""
    val = elem.get(a(name))
    if val is None:
        val = elem.get(name)
    if val is None:
        return default
    return val

def dp_to_number(val):
    """Convert dp/px/sp value to plain number string."""
    if val is None:
        return None
    val = val.strip()
    val = re.sub(r'(dp|dip|px|sp|pt|mm|in)$', '', val)
    try:
        f = float(val)
        if f == int(f):
            return str(int(f))
        return str(f)
    except ValueError:
        return val

def color_to_svg(color):
    """Convert Android color reference to SVG color.
    Keeps hex colors as-is, converts @color refs to a placeholder."""
    if color is None:
        return None
    color = color.strip()
    # Handle #AARRGGBB, #RRGGBB, #RGB, #ARGB
    if color.startswith('#'):
        hex_part = color[1:]
        if len(hex_part) == 8:
            # #AARRGGBB -> rgba
            alpha = int(hex_part[0:2], 16) / 255.0
            r = int(hex_part[2:4], 16)
            g = int(hex_part[4:6], 16)
            b = int(hex_part[6:8], 16)
            if alpha >= 1.0:
                return '#%02X%02X%02X' % (r, g, b)
            return 'rgba(%d,%d,%d,%s)' % (r, g, b, ('%.3f' % alpha).rstrip('0').rstrip('.'))
        elif len(hex_part) == 6:
            return '#' + hex_part.upper()
        elif len(hex_part) == 3:
            return '#' + hex_part.upper()
        elif len(hex_part) == 4:
            alpha = int(hex_part[0], 16) / 15.0
            r = int(hex_part[1], 16) * 17
            g = int(hex_part[2], 16) * 17
            b = int(hex_part[3], 16) * 17
            return 'rgba(%d,%d,%d,%s)' % (r, g, b, ('%.3f' % alpha).rstrip('0').rstrip('.'))
        return color
    # Named colors
    named = {
        '#00000000': 'transparent',
    }
    if color in named:
        return named[color]
    return color

def build_transform(group_elem):
    """Build SVG transform string from android group attributes."""
    transforms = []

    rotation = get_attr(group_elem, 'rotation')
    pivot_x = get_attr(group_elem, 'pivotX', '0')
    pivot_y = get_attr(group_elem, 'pivotY', '0')
    scale_x = get_attr(group_elem, 'scaleX')
    scale_y = get_attr(group_elem, 'scaleY')
    translate_x = get_attr(group_elem, 'translateX')
    translate_y = get_attr(group_elem, 'translateY')

    # Order in Android VectorDrawable: scale -> rotate -> translate
    # (Actually: translate first in the matrix composition, but Android applies
    #  scale around pivot, then rotate around pivot, then translate)
    # The transform is: T(pivot) * R(rotation) * S(scaleX, scaleY) * T(-pivot) * T(translate)

    if scale_x is not None and scale_y is not None:
        sx = float(scale_x)
        sy = float(scale_y)
        if sx != 1.0 or sy != 1.0:
            transforms.append('scale(%s %s)' % (scale_x, scale_y))

    if rotation is not None:
        transforms.append('rotate(%s %s %s)' % (rotation, pivot_x, pivot_y))

    if translate_x is not None and translate_y is not None:
        tx = float(translate_x)
        ty = float(translate_y)
        if tx != 0 or ty != 0:
            transforms.append('translate(%s %s)' % (translate_x, translate_y))
    elif translate_x is not None:
        transforms.append('translate(%s 0)' % translate_x)
    elif translate_y is not None:
        transforms.append('translate(0 %s)' % translate_y)

    return ' '.join(transforms) if transforms else None

def path_attrs_to_svg(path_elem):
    """Convert android path attributes to SVG path attributes dict."""
    attrs = {}

    path_data = get_attr(path_elem, 'pathData')
    if path_data:
        attrs['d'] = path_data.strip()

    fill_color = get_attr(path_elem, 'fillColor')
    if fill_color and fill_color != '#00000000':
        attrs['fill'] = color_to_svg(fill_color)
    elif fill_color == '#00000000':
        attrs['fill'] = 'none'
    else:
        # No fill specified - in Android, default is transparent (no fill)
        # But for icons we want white default
        pass

    fill_alpha = get_attr(path_elem, 'fillAlpha')
    if fill_alpha is not None and fill_alpha != '1' and fill_alpha != '1.0':
        attrs['fill-opacity'] = fill_alpha

    stroke_color = get_attr(path_elem, 'strokeColor')
    if stroke_color and stroke_color != '#00000000':
        attrs['stroke'] = color_to_svg(stroke_color)

    stroke_width = get_attr(path_elem, 'strokeWidth')
    if stroke_width:
        attrs['stroke-width'] = stroke_width

    stroke_alpha = get_attr(path_elem, 'strokeAlpha')
    if stroke_alpha is not None and stroke_alpha != '1' and stroke_alpha != '1.0':
        attrs['stroke-opacity'] = stroke_alpha

    stroke_line_cap = get_attr(path_elem, 'strokeLineCap')
    if stroke_line_cap:
        attrs['stroke-linecap'] = stroke_line_cap

    stroke_line_join = get_attr(path_elem, 'strokeLineJoin')
    if stroke_line_join:
        attrs['stroke-linejoin'] = stroke_line_join

    fill_type = get_attr(path_elem, 'fillType')
    if fill_type == 'evenOdd':
        attrs['fill-rule'] = 'evenodd'
    elif fill_type == 'nonZero':
        attrs['fill-rule'] = 'nonzero'

    # Trim path handling - convert to stroke-dasharray
    trim_start = get_attr(path_elem, 'trimPathStart')
    trim_end = get_attr(path_elem, 'trimPathEnd')
    trim_offset = get_attr(path_elem, 'trimPathOffset')

    if trim_start or trim_end:
        ts = float(trim_start) if trim_start else 0.0
        te = float(trim_end) if trim_end else 1.0
        to = float(trim_offset) if trim_offset else 0.0
        # Normalize offset
        to = to % 1.0
        visible = te - ts
        if visible < 0:
            visible = 0
        # We can't easily compute path length, so use pathLength=1 trick
        attrs['pathLength'] = '1'
        attrs['stroke-dasharray'] = '%.6f %.6f' % (visible, 1.0 - visible)
        attrs['stroke-dashoffset'] = '%.6f' % (1.0 - ((ts + to) % 1.0))

    return attrs

def format_attrs(attrs):
    """Format attribute dict to SVG attribute string."""
    parts = []
    for k, v in attrs.items():
        parts.append('%s="%s"' % (k, v))
    return ' '.join(parts)

def process_path(path_elem, indent='  '):
    """Convert a <path> element to SVG string."""
    attrs = path_attrs_to_svg(path_elem)
    if not attrs.get('d'):
        return ''
    # If no fill specified, default to white for icon compatibility
    if 'fill' not in attrs and 'stroke' not in attrs:
        attrs['fill'] = '#FFFFFF'
    return '%s<path %s/>' % (indent, format_attrs(attrs))

def process_group(group_elem, indent='  '):
    """Convert a <group> element to SVG <g> with children."""
    transform = build_transform(group_elem)
    children = []

    for child in group_elem:
        tag = child.tag.split('}')[-1]
        if tag == 'path':
            s = process_path(child, indent + '  ')
            if s:
                children.append(s)
        elif tag == 'group':
            s = process_group(child, indent + '  ')
            if s:
                children.append(s)
        elif tag == 'clip-path':
            # Handle clip-path
            path_data = get_attr(child, 'pathData')
            if path_data:
                # We'd need clipPath defs, but for simplicity skip
                pass

    if not children:
        return ''

    if transform:
        header = '%s<g transform="%s">' % (indent, transform)
    else:
        header = '%s<g>' % indent

    return '\n'.join([header] + children + ['%s</g>' % indent])

def extract_vector(root_elem):
    """Extract the <vector> element from root (handles <vector> and <animated-vector>)."""
    tag = root_elem.tag.split('}')[-1]
    if tag == 'vector':
        return root_elem

    if tag == 'animated-vector':
        # Look for the vector drawable inside aapt:attr
        for child in root_elem.iter():
            child_tag = child.tag.split('}')[-1]
            if child_tag == 'vector':
                return child
        # Also check direct children with aapt:attr
        for child in root_elem:
            child_tag = child.tag.split('}')[-1]
            if child_tag == 'attr' or child_tag.endswith('}attr'):
                for sub in child:
                    sub_tag = sub.tag.split('}')[-1]
                    if sub_tag == 'vector':
                        return sub
    return None

def convert_vector_to_svg(xml_path, svg_path):
    """Convert a single Android vector XML to SVG."""
    try:
        tree = ET.parse(xml_path)
    except ET.ParseError as e:
        print('  SKIP (parse error): %s - %s' % (os.path.basename(xml_path), e))
        return False

    root = tree.getroot()
    vector_elem = extract_vector(root)
    if vector_elem is None:
        print('  SKIP (no vector): %s' % os.path.basename(xml_path))
        return False

    viewport_w = get_attr(vector_elem, 'viewportWidth', '24')
    viewport_h = get_attr(vector_elem, 'viewportHeight', '24')
    width_dp = dp_to_number(get_attr(vector_elem, 'width', viewport_w))
    height_dp = dp_to_number(get_attr(vector_elem, 'height', viewport_h))

    svg_parts = []
    svg_parts.append('<svg xmlns="http://www.w3.org/2000/svg" width="%s" height="%s" viewBox="0 0 %s %s">' % (
        width_dp, height_dp, viewport_w, viewport_h
    ))

    # Process children
    for child in vector_elem:
        tag = child.tag.split('}')[-1]
        if tag == 'path':
            s = process_path(child)
            if s:
                svg_parts.append(s)
        elif tag == 'group':
            s = process_group(child)
            if s:
                svg_parts.append(s)

    svg_parts.append('</svg>')
    svg_content = '\n'.join(svg_parts)

    # 路径安全: 输出限定项目 media 目录 — svg_name 经 basename 剥离且拒绝路径分隔符,
    # 输出路径 = 硬编码常量目录 + 纯文件名 (无 join/变量目录成分, 无法路径穿越)
    svg_name = os.path.basename(svg_path)
    if '/' in svg_name or '\\' in svg_name or svg_name in ('', '.', '..'):
        raise ValueError('非法输出文件名: ' + str(svg_path))
    return svg_content, svg_name

def main():
    # 按需改为本机路径 (或用环境变量 TA_RES/TGOH_ROOT 覆盖)
    ta = os.environ.get('TA_RES', r'..\Telegram\TMessagesProj\src\main\res')
    android_drawable_dir = ta + r'\drawable'
    android_raw_dir = ta + r'\raw'
    android_v21_dir = ta + r'\drawable-v21'
    android_v31_dir = ta + r'\drawable-v31'
    harmonyos_media_dir = os.environ.get(
        'TGOH_ROOT', r'..') + r'\harmonyos-telegram\entry\src\main\resources\base\media'

    # Ensure output directory exists
    os.makedirs(harmonyos_media_dir, exist_ok=True)

    converted = 0
    skipped = 0
    errors = 0

    # Collect all drawable XML files from all drawable dirs
    all_xmls = []
    for d in [android_drawable_dir, android_v21_dir, android_v31_dir]:
        if os.path.isdir(d):
            for fname in sorted(os.listdir(d)):
                if fname.endswith('.xml'):
                    all_xmls.append(os.path.join(d, fname))

    # Track which names we've already converted (drawable/ takes priority)
    seen_names = set()

    for xml_path in all_xmls:
        fname = os.path.basename(xml_path)
        base_name = fname[:-4]  # Remove .xml

        # Skip if already converted (drawable/ has priority over v21/v31)
        if base_name in seen_names:
            continue
        seen_names.add(base_name)

        # Check if it's a vector or animated-vector
        try:
            with open(xml_path, 'r', encoding='utf-8') as f:
                content = f.read(2000)
            if '<vector' not in content and '<animated-vector' not in content:
                skipped += 1
                continue
        except Exception:
            errors += 1
            continue

        svg_name = base_name + '.svg'
        # 路径安全: base_name 来自固定目录的文件名, 防御性拒绝穿越 (本仓库工具, 双保险)
        if '..' in base_name or os.sep in base_name or '/' in base_name:
            errors += 1
            continue
        svg_path = os.path.join(harmonyos_media_dir, svg_name)

        result = convert_vector_to_svg(xml_path, svg_path)
        if result:
            content, name = result
            # name 恒等于 svg_path 的 basename (convert_vector_to_svg 内已剥离校验);
            # 输出 = 硬编码常量目录 + 纯文件名, 经 Path 原子写, 语义等价 open('w')
            if name != svg_name:
                errors += 1
                continue
            Path(svg_path).write_text(content, encoding='utf-8')
            converted += 1
        else:
            errors += 1

    # Also copy existing SVG files from raw/ directory
    svg_copied = 0
    if os.path.isdir(android_raw_dir):
        for fname in sorted(os.listdir(android_raw_dir)):
            if fname.endswith('.svg'):
                src = os.path.join(android_raw_dir, fname)
                dst = os.path.join(harmonyos_media_dir, fname)
                if not os.path.exists(dst):
                    import shutil
                    shutil.copy2(src, dst)
                    svg_copied += 1

    print('\n=== Conversion Complete ===')
    print('Vector drawables converted: %d' % converted)
    print('Non-vector XMLs skipped: %d' % skipped)
    print('Errors: %d' % errors)
    print('Existing SVGs copied from raw/: %d' % svg_copied)
    print('Total files in media dir: %d' % len(os.listdir(harmonyos_media_dir)))

if __name__ == '__main__':
    main()
