"""Locate a clicked glyph, then take the actual pathname from cmux's viewport."""
from difflib import SequenceMatcher
from pathlib import Path
import re
import shutil
import subprocess
import xml.etree.ElementTree as ET

from container_click import path_spans


def simplified(text):
    # Keep source offsets. OCR often represents a terminal hyphen as an en dash.
    positions = [i for i, c in enumerate(text) if not c.isspace()]
    return ''.join('-' if text[i] in '‐–—' else text[i] for i in positions), positions


def terminal_hit(printed, index, screen):
    """An exact anchor must cover the clicked character and identify one target."""
    recognized, offsets = simplified(printed)
    if index not in offsets:
        return None
    at = offsets.index(index)
    rows = []
    anchors = []
    for line in screen.splitlines():
        text, positions = simplified(line)
        if not text:
            continue
        rows.append((text, positions, list(path_spans(line))))
        match = SequenceMatcher(None, recognized, text, autojunk=False)
        for start, _, size in match.get_matching_blocks():
            if size >= 4 and start <= at < start + size:
                anchors.append((recognized[start:start + size], at - start))
    if not anchors:
        return None
    longest = max(len(anchor) for anchor, _ in anchors)
    hits = set()
    for anchor, offset in set(anchors):
        if len(anchor) != longest:
            continue
        for text, positions, spans in rows:
            start = text.find(anchor)
            while start >= 0:
                pos = positions[start + offset]
                hits.add(next((path for left, right, path in spans if left <= pos < right), None))
                if len(hits) > 1:
                    return None
                start = text.find(anchor, start + 1)
    return next(iter(hits), None)


def rectangle(node, field):
    match = re.search(r'(?:^|; )' + field + r' (\d+) (\d+) (\d+) (\d+)', node.get('title', ''))
    return tuple(map(int, match.groups())) if match else None


def match_hocr(markup, x, y, screen):
    hits = set()
    for line in ET.fromstring(markup).findall(".//*[@class='ocr_line']"):
        box = rectangle(line, 'bbox')
        if not box or not (box[0] <= x <= box[2] and box[1] <= y <= box[3]):
            continue
        letters = []
        nearest, distance = [], float('inf')
        for node in line.findall(".//*[@class='ocrx_cinfo']"):
            glyph = node.text or ''
            rect = rectangle(node, 'x_bboxes')
            if not rect or len(glyph) != 1:
                continue
            gap = max(rect[0] - x, x - rect[2], 0)
            # A little side bearing is part of the character's cell. A large
            # gap between words, panes or columns is not a selectable glyph.
            if gap <= min(3, (rect[2] - rect[0]) / 2) and gap <= distance:
                if gap < distance:
                    nearest = []
                nearest.append(len(letters))
                distance = gap
            letters.append(glyph)
        for index in nearest:
            hits.add(terminal_hit(''.join(letters), index, screen))
    return hits.pop() if len(hits) == 1 else None


def read_hit(image, x, y, screen):
    binary = shutil.which('tesseract') or next((str(p) for p in (
        Path('/opt/homebrew/bin/tesseract'), Path('/usr/local/bin/tesseract')) if p.is_file()), None)
    if not binary:
        raise ValueError('1クリックプレビューには Mac に tesseract が必要です (brew install tesseract)')
    with open(image, 'rb') as png:
        result = subprocess.run([binary, 'stdin', 'stdout', '--psm', '6', '-c', 'hocr_char_boxes=1', 'hocr'],
                                stdin=png, capture_output=True, timeout=5)
    if result.returncode:
        raise ValueError('クリック位置の文字を読み取れませんでした')
    return match_hocr(result.stdout, x, y, screen)
