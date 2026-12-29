"""Offline regression checks for the separate missing-Figure capture."""
from pathlib import Path
import json
import tempfile
import unittest

import build_wiktionaries as builder
import prepare_figure_missing_page_observations as missing

SOURCE = Path(__file__).resolve().parent / 'testdata' / 'sd-figure-catalogue01'
BOOK = SOURCE / missing.SNAPSHOT
NAMESPACE = SOURCE / 'namespace-registry.tsv'
DEFAULTS = SOURCE / 'figure-siteinfo.raw.json'


class NormalMissingBook(unittest.TestCase):
    def test_selected_and_pinned(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            path = root / 'source' / missing.SNAPSHOT
            record = missing.pack(BOOK, NAMESPACE, DEFAULTS, path.parent)
            selected = dict(wiki='sdwiktionary', date='20261001')
            builder.validate_captured_snapshot(missing.ROLE, path, selected, [], SOURCE)
            manifest, inventory = builder.validated_auxiliary_capture(missing.ROLE, path, 'sdwiktionary', '20261001')
            self.assertEqual(record, manifest)
            pinned = builder.pinned_auxiliary_snapshots({missing.ROLE: path}, {missing.ROLE: record['output_sha256']},
                root / 'pinned', {missing.ROLE: inventory[missing.MANIFEST]},
                {missing.ROLE: builder.auxiliary_artifact_digest(inventory)})
            installed = root / 'pinned' / missing.ROLE / missing.SNAPSHOT
            self.assertEqual(pinned[missing.ROLE], installed)
            self.assertEqual(missing.validated_capture(installed), (record, inventory))
            self.assertEqual(builder.auxiliary_snapshot_args(pinned), ['--figure-missing-page-observations-snapshot', str(installed)])
            with self.assertRaises(ValueError):
                missing.validated_capture(installed, 'kcgwiktionary')
            installed.write_bytes(installed.read_bytes() + b' ')
            with self.assertRaises(ValueError):
                missing.validated_capture(installed)

    def test_no_crossed_roles_or_captures(self):
        files = missing.read_files(BOOK, NAMESPACE, DEFAULTS)
        with self.assertRaises(ValueError):
            missing.capture({**files, missing.DEFAULTS: files[missing.DEFAULTS] + b' '})
        with self.assertRaises(ValueError):
            missing.capture({**files, missing.SNAPSHOT: (SOURCE / 'exact-existing-v8-book.json').read_bytes()})
        for change in (
                lambda p: p['occurrences'][0].update(missing_content=False),
                lambda p: p['figure_style_operations'][0].update(start=0),
                lambda p: p.update(revision_id=p['revision_id'] + 1),
                lambda p: p['page_styles']['responses'].reverse(),
                lambda p: p['outer_context'].update(response='no matching receipt')):
            doc = json.loads(files[missing.SNAPSHOT])
            change(doc['pages'][0])
            with self.assertRaises(ValueError):
                missing.capture({**files, missing.SNAPSHOT: json.dumps(doc).encode()})
