import copy
import hashlib
import json
from pathlib import Path
import tempfile
import unittest
from unittest import mock

import edition_publication
import ik_source_partitions as ik
import verify_presentation as audit
from test_verify_presentation import Fixture

LOOKUP = (Path(__file__).resolve().parents[1] /
          'src/encoder/testdata/ik-aasiak-lrm/reader-current100.json')
ARCHIVE = [ik.EDITION, ik.DATE, f'{ik.EDITION}-{ik.DATE}-pages-meta-current.xml.bz2',
           ik.XML_SIZE, ik.XML_SHA1]
SQL = [ik.EDITION, ik.DATE, f'{ik.EDITION}-{ik.DATE}-redirect.sql.gz', 100, '1' * 40]


def source_manifest(rows):
    return dict(edition=ik.EDITION, date=ik.DATE, build_inputs=dict(files=rows))


def retained_lookup():
    raw = LOOKUP.read_bytes()
    if hashlib.sha256(raw).hexdigest() != '8348e7c8b21b1ed021a3b8d81a64eb06371cec0689b952e2eee40a2ea663a98a':
        raise AssertionError('retained aasiak lookup changed')
    return json.loads(raw)


class InupiaqPartitionTests(unittest.TestCase):
    def test_exact_source_selection(self):
        for files in ([ARCHIVE], [ARCHIVE, SQL]):
            publication = source_manifest(files)
            review = ik.load(publication, edition_publication.reviewed_xml_member(publication))
            self.assertEqual((len(review.titles), review.expected), (105, 106))
            self.assertEqual(tuple(review.titles['sombra'][2]), ('pt', 'es'))
        for publication in (source_manifest([ARCHIVE[:-1] + ['0' * 40]]), source_manifest([ARCHIVE, ARCHIVE]),
                            source_manifest([]), dict(source_manifest([ARCHIVE]), edition='unrelatedwiktionary'),
                            dict(source_manifest([ARCHIVE]), date='20260901')):
            self.assertIsNone(ik.load(publication, edition_publication.reviewed_xml_member(publication)))

    def test_partition_counts_direct_owner_and_rejects_duplicate_owner(self):
        publication = source_manifest([ARCHIVE])
        review = ik.load(publication, edition_publication.reviewed_xml_member(publication))
        entry = dict(retained_lookup()['entries'][0], language='Kalaallisut', language_code='kl')
        first = dict(language='Kalaallisut')
        second = dict(language='Other view')
        review.observe(first, dict(entry, redirect={'followed': True}))
        review.observe(first, dict(entry, alias={}))
        self.assertNotIn(ik.VIEW_KEY, first)
        review.observe(first, entry)
        review.observe(second, dict(entry, language='Other view'))
        issues = []
        result = review.finish([first, second], issues)
        self.assertEqual(result['matched'], 0)
        selected, = [issue for issue in issues if issue['title'] == 'aasiak']
        self.assertEqual((selected['language_code'], selected['observed'], selected['reason']),
                         ('kl', 2, 'duplicate-owner'))

    def audit_export(self, lookup, *, resume=False, rows=(ARCHIVE,), source_pin=False):
        entry = lookup['entries'][0]
        heading = entry['language']
        # Only aasiak is real. The other ordinary keys match the retained
        # envelope's 43-record selection without manufacturing source evidence.
        records = [entry] + [Fixture.entry(f'zz-control-{i:02}', 'fixture filler', language=heading)
                             for i in range(lookup['record_count'] - 1)]
        with Fixture() as fixture, tempfile.TemporaryDirectory() as d:
            fixture.language(heading, records)
            fixture.page_size = 1 if resume else 1000
            members = {p.relative_to(fixture.root).as_posix(): dict(size=p.stat().st_size, sha256=audit.file_sha256(p))
                       for p in fixture.root.rglob('*') if p.is_file()}
            publication = dict(source_manifest(list(rows)), status='built', blobs=1, publication_files=members)
            manifest = fixture.root / 'complete.json'
            manifest.write_text(json.dumps(publication))
            out = Path(d)
            binary = out / 'unused-native'
            binary.touch()
            report = out / 'report.json'
            args = ['verify_presentation.py', '--root', str(fixture.root), '--binary', str(binary), '--report', str(report),
                    '--publication-sha256', audit.file_sha256(manifest)]
            if source_pin:
                args += ['--source-inventory-sha256', edition_publication._inventory_digest(rows)]
            if resume:
                args += ['--checkpoint', str(out / 'state.sqlite')]

            def respond(_, __, operation, *parts):
                if operation == 'export' and parts[-1] == 'aasiak':
                    return lookup  # Full retained response, unmodified in the genuine replay.
                return fixture.query(operation, *parts)

            with mock.patch('sys.argv', args), mock.patch('builtins.print'):
                if resume:
                    def interrupt(*parts):
                        if parts[2] == 'export' and parts[-1] == 'zz-control-00':
                            raise InterruptedError('aasiak already committed')
                        return respond(*parts)
                    with mock.patch.object(audit, 'cli_query', side_effect=interrupt):
                        self.assertEqual(audit.main(), 2)
                    partial = json.loads(report.read_bytes())
                    self.assertFalse(partial['scan_complete'])
                    self.assertEqual(partial['dated_ik_source_partitions']['status'], 'incomplete-scan')
                    self.assertNotIn('matched', partial['dated_ik_source_partitions'])
                    def remaining(*parts):
                        self.assertFalse(parts[2] == 'export' and parts[-1] == 'aasiak', 're-exported committed aasiak')
                        return respond(*parts)
                    query = remaining
                else:
                    query = respond
                with mock.patch.object(audit, 'cli_query', side_effect=query):
                    code = audit.main()
                complete = json.loads(report.read_bytes())
                if resume:
                    with mock.patch.object(audit, 'cli_query', side_effect=AssertionError('completed audit queried Reader')):
                        self.assertEqual(audit.main(), code)
                    again = json.loads(report.read_bytes())
                    for key in ('dated_ik_source_partitions', 'issues'):
                        self.assertEqual(complete[key], again[key])
            return code, complete

    def test_sealed_scan_rejects_retained_owner_and_resumes(self):
        status, report = self.audit_export(retained_lookup(), resume=True, rows=(ARCHIVE, SQL), source_pin=True)
        self.assertEqual((status, report.get('status'), report['scan_complete']), (1, 'failed', True), report.get('error'))
        self.assertEqual(report['dated_ik_source_partitions'],
                         dict(status='different', expected=106, matched=0, titles=105,
                              direct_definitions=dict(expected=106, matched=0)))
        found = [issue for issue in report['issues'] if issue['title'] == 'aasiak']
        self.assertEqual([(issue['language_code'], issue['reason']) for issue in found],
                         [('kl', 'missing-owner'), ('', 'unexpected-owner')])
        self.assertTrue(all(issue['source_page'] == 2103 and issue['source_revision'] == 5200 for issue in found))

    def test_sealed_scan_matches_owner_only_control_and_rejects_mutated_link(self):
        lookup = retained_lookup()
        lookup['language'] = lookup['entries'][0]['language'] = 'Kalaallisut'
        lookup['entries'][0]['language_code'] = 'kl'
        status, report = self.audit_export(lookup)
        self.assertEqual((status, report.get('status')), (1, 'failed'), report.get('error'))  # Other cases are absent.
        self.assertEqual(report['dated_ik_source_partitions']['matched'], 1)
        self.assertFalse([issue for issue in report['issues'] if issue['title'] == 'aasiak'])
        damaged = copy.deepcopy(lookup)
        block = next(b for b in damaged['entries'][0]['sections'][0]['blocks'] if b['kind'] == 'indent')
        next(s for s in block['spans'] if s['kind'] == 'link')['target'] = 'aarsivak'
        status, report = self.audit_export(damaged)
        self.assertEqual((status, report.get('status')), (1, 'failed'), report.get('error'))
        issue, = [issue for issue in report['issues'] if issue['title'] == 'aasiak']
        self.assertEqual(issue['reason'], 'different-definitions')
        self.assertEqual(report['dated_ik_source_partitions']['matched'], 0)

    def test_changed_xml_has_no_ik_obligation(self):
        status, report = self.audit_export(retained_lookup(), rows=(ARCHIVE[:-1] + ['0' * 40],))
        self.assertEqual((status, report['status']), (0, 'passed'), report.get('error'))
        self.assertNotIn('dated_ik_source_partitions', report)


if __name__ == '__main__':
    unittest.main()
