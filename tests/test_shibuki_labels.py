import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from shibuki_labels import brand_text


class ShibukiLabels(unittest.TestCase):
    def test_product_commands_and_formats(self):
        self.assertEqual(brand_text("Open cmux SSH workspace %@", "en"), "Open shibuki SSH workspace %@")
        self.assertEqual(brand_text("Run `cmux docs settings` in cmux.", "en"),
                         "Run `sbk docs settings` in shibuki.")
        self.assertEqual(brand_text("cmuxで%1$@を開く", "ja"), "shibukiで%1$@を開く")
        self.assertEqual(brand_text("Open cmux.json", "en", "menu.app.openCmuxSettingsFile"), "Open Settings File")
        self.assertEqual(brand_text("cmux.jsonを開く", "ja", "menu.app.openCmuxSettingsFile"), "設定ファイルを開く")

    def test_external_targets_and_technical_identifiers(self):
        value = 'cmux uses $CMUX_SOCKET_PATH, com.cmuxterm.app and https://example.test/cmux.'
        self.assertEqual(brand_text(value, "en"), value.replace("cmux uses", "shibuki uses"))
        self.assertEqual(brand_text("cmux Project License", "en", "about.licenses.projectHeading"),
                         "cmux Project License")
