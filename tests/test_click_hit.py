from pathlib import Path
import sys
import unittest
from xml.etree.ElementTree import Element, SubElement, tostring

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'devkit'))
from click_hit import match_hocr, terminal_hit


class ClickHit(unittest.TestCase):
    def test_point_selects_only_one_visible_path(self):
        md = 'tmp/investigate/sample-notes-review/AB_RESULT.md'
        directory = './output/'
        screen = md + '    ' + directory + '\nhttps://github.com/test/repo'
        root = Element('html')
        for row, text in enumerate(screen.splitlines()):
            y = row * 24
            line = SubElement(root, 'span', {'class': 'ocr_line', 'title': f'bbox 0 {y} {10*len(text)} {y+15}'})
            for i, glyph in enumerate(text):
                if glyph != ' ':
                    SubElement(line, 'span', {'class': 'ocrx_cinfo',
                               'title': f'x_bboxes {10*i} {y} {10*i+8} {y+15}'}).text = glyph
        xml = tostring(root)
        for x, y, target in [(104, 9, md), (len(md)*10+62, 3, directory),
                             (len(md)*10+17, 4, None), (104, 20, None), (104, 30, None)]:
            self.assertEqual(match_hocr(xml, x, y, screen), target)

    def test_ocr_never_supplies_the_returned_filename(self):
        path = '/work/a-video/full_vid.mp4'
        self.assertEqual(terminal_hit(path.replace('-', '—'), 16, path), path)
        screen = 'tmp/left/full_vid.mp4\ntmp/right/full_vid.mp4'
        self.assertIsNone(terminal_hit('full_vid.mp4', 4, screen))
        self.assertIsNone(terminal_hit('/absent', 2, screen))
        self.assertIsNone(terminal_hit('README.md', 3, 'https://example.com/README.md'))
