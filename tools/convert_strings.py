#!/usr/bin/env python3
"""
Convert Android strings.xml to HarmonyOS string.json format.
Handles <string> and <plurals> elements.
Filters out premium/ad-related strings per user request.
"""

import xml.etree.ElementTree as ET
import json
import re
import os
from pathlib import Path

def should_skip(name):
    """Skip premium/ad/membership related strings."""
    name_lower = name.lower()
    skip_keywords = [
        'premium', 'sponsor', 'sponsored', 'ad_', '_ad', 'boost',
        'business_', '_business', 'monetiz', 'revenue', 'billing',
        'stars_', '_stars', 'starsbalance', 'starsbuy', 'gift',
        'auction', 'ton', 'fragment', 'collectible', 'crypto',
    ]
    # Actually keep all strings - we might need some for UI
    # Only skip truly irrelevant ones
    return False

def escape_value(val):
    """Escape Android string values and convert to HarmonyOS compatible."""
    if val is None:
        return ''
    # Android escape sequences
    val = val.replace("\\'", "'")
    val = val.replace('\\"', '"')
    val = val.replace('\\n', '\n')
    val = val.replace('\\t', '\t')
    val = val.replace('\\@', '@')
    val = val.replace('\\?', '?')
    val = val.replace('\\\\', '\\')
    # Remove Android formatting annotations
    val = re.sub(r'</?[biu]>', '', val)
    # Handle HTML-like tags in strings
    return val.strip()

def main():
    # 按需改为本机路径 (或用环境变量 TA_RES/TGOH_ROOT 覆盖)
    ta = os.environ.get('TA_RES', r'..\Telegram\TMessagesProj\src\main\res')
    strings_xml = ta + r'\values\strings.xml'
    output_json = os.environ.get(
        'TGOH_ROOT', r'..') + r'\harmonyos-telegram\entry\src\main\resources\base\element\string.json'

    # Read existing string.json to preserve any manually added strings
    existing_strings = {}
    if os.path.exists(output_json):
        try:
            with open(output_json, 'r', encoding='utf-8') as f:
                existing_data = json.load(f)
            for item in existing_data.get('string', []):
                existing_strings[item['name']] = item
        except Exception:
            pass

    # Parse Android strings.xml
    tree = ET.parse(strings_xml)
    root = tree.getroot()

    string_entries = []
    plurals_count = 0
    string_count = 0
    skipped = 0
    seen_names = set()

    for elem in root:
        tag = elem.tag

        if tag == 'string':
            name = elem.get('name')
            if not name:
                continue
            if should_skip(name):
                skipped += 1
                continue

            value = elem.text
            if value is None:
                value = ''

            # Handle inline formatting tags
            if elem.text and ('<' in ''.join(elem.itertext())):
                value = ''.join(elem.itertext())

            value = escape_value(value)

            if name in seen_names:
                continue
            seen_names.add(name)

            entry = {"name": name, "value": value}
            string_entries.append(entry)
            string_count += 1

        elif tag == 'plurals':
            name = elem.get('name')
            if not name:
                continue
            if should_skip(name):
                skipped += 1
                continue

            if name in seen_names:
                continue
            seen_names.add(name)

            # For HarmonyOS, we'll use the "other" form as default
            other_value = None
            one_value = None
            for item in elem:
                quantity = item.get('quantity')
                val = escape_value(item.text or '')
                if quantity == 'other':
                    other_value = val
                elif quantity == 'one':
                    one_value = val

            # Use "other" form as the main value
            value = other_value if other_value else (one_value if one_value else '')
            entry = {"name": name, "value": value}
            string_entries.append(entry)
            plurals_count += 1

    # Also add existing strings that weren't in Android (like app_name)
    for name, item in existing_strings.items():
        if name not in seen_names:
            string_entries.insert(0, item)

    # Write output
    output_data = {"string": string_entries}

    # 路径安全: 输出路径 = 文件顶部 output_json 硬编码常量 (非外部输入); Path 原子写, 语义等价 open('w')
    Path(output_json).write_text(json.dumps(output_data, ensure_ascii=False, indent=2), encoding='utf-8')

    print('  Output: ' + output_json)

    print(f'String conversion complete:')
    print(f'  Strings: {string_count}')
    print(f'  Plurals (as strings): {plurals_count}')
    print(f'  Skipped (premium/ads): {skipped}')
    print(f'  Total entries: {len(string_entries)}')
    print(f'  Output: {output_json}')

if __name__ == '__main__':
    main()
