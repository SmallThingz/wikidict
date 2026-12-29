import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
from urllib.parse import parse_qs, urlsplit

import prepare_language_names_parser as parser


class ParserNamesTest(unittest.TestCase):
    def test_null_and_explicit_display_have_distinct_requests_and_profiles(self):
        with tempfile.TemporaryDirectory() as tmp:
            ns = Path(tmp, 'ns')
            ns.write_bytes(b'# wikidict-namespace-registry-v1\n# wiki\twawiktionary\n# dump-date\t20261201\n# content-language\twa\n')
            for auto, suffix, profile in ((True, '', '-'), (False, '|wa', 'wa')):
                root = Path(tmp, profile)
                data = json.dumps({'expandtemplates': {'wikitext': 'français'}}).encode()
                with patch.object(parser.e, 'get_response', return_value=(200, {'content-type': 'application/json'}, data)):
                    row = parser.capture(root, ns, 'wawiktionary', '20261201', ['fr'], autonyms=auto)
                query = parse_qs(urlsplit(row['requests'][0]).query)
                self.assertEqual(query['text'], ['{{#language:fr' + suffix + '}}'])
                self.assertIn(f'N\t{profile}\tparser\tfr\tfrançais\n', (root / parser.SNAPSHOT).read_text())
                for unsafe in ('a|b', '{{x}}', 'a\nb', '<b>', '__NOTOC__'):
                    with self.assertRaises(ValueError):
                        parser.projection(root, 'wawiktionary', '20261201', [unsafe], autonyms=auto)
                (root / parser.RAW.format(0)).write_bytes(data.replace(b'fran', b'Fran'))
                with self.assertRaises(ValueError):
                    parser.validate_snapshot(root / parser.SNAPSHOT)

    def test_phrase_requires_literal_echo(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / parser.NS).write_bytes(b'# wikidict-namespace-registry-v1\n# wiki\twawiktionary\n# dump-date\t20261201\n# content-language\twa\n')
            def project(code, value):
                (root / parser.RAW.format(0)).write_text(json.dumps({'expandtemplates': {'wikitext': value}}))
                return parser.projection(root, 'wawiktionary', '20261201', [code], autonyms=True)[1]
            self.assertIn(b'\tde la\tde la\n', project('de la', 'de la'))
            for code, value in [('de la', 'de'), (' de', ' de'), ('a |b', 'a |b'), ('a b}', 'a b}')]:
                with self.assertRaises(ValueError):
                    project(code, value)
