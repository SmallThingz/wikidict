import argparse
import json
import os
import hashlib
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.dont_write_bytecode = True
from validate_corpus import validate


class CorpusPublicationTest(unittest.TestCase):
    def test_publication_requires_complete_encoding_and_verification(self):
        scratch = Path(__file__).resolve().parents[2] / '.tmp'
        scratch.mkdir(exist_ok=True)
        for scenario in ("pass", "encode_failure", "short_corpus", "missing_count", "repeated_count", "verify_failure",
                         "missing_coverage", "foreign_index", "offset", "limited", "changed_index", "changed_dump", "changed_coverage",
                         "with_diagnostics", "invalid_diagnostics", "legacy_summary", "lost_language_record", "lost_alias",
                         "no_verifier_summary", "repeated_verifier_summary", "encoder_only_spoof", "missing_verified_field",
                         "malformed_verified", "duplicates_in_writer", "partial_writer_summary", "all_zero_records"):
            with self.subTest(scenario=scenario), tempfile.TemporaryDirectory(dir=scratch) as directory:
                root = Path(directory)
                index = root / "page-index.tsv"
                index.write_bytes(b"0\t1\tx\t\t1\t1\tT\tu\twikitext\t0\t1\t0\n1\t1\ty\t\t2\t2\tT\tu\twikitext\t0\t1\t0\n")
                (root / "dump").write_bytes(b"xy")
                stamp = index.stat()
                identity = dict(device_major=os.major(stamp.st_dev),device_minor=os.minor(stamp.st_dev),
                                inode=stamp.st_ino,size=stamp.st_size,mtime_ns=stamp.st_mtime_ns)
                coverage = root / ".published.building" / "page-coverage.json"
                calls = []
                shared = dict(language_records=3,language_blobs=2,thesaurus=0,citations=0,reconstruction=0,rhymes=1,
                              sign_gloss=0,supplemental=0,alias_records=1)
                if scenario == 'all_zero_records':
                    shared = dict.fromkeys(shared,0)
                def fields(mapping):
                    return ' '.join(f'{k}={v}' for k,v in mapping.items())
                args = argparse.Namespace(builder=Path("builder"), verifier=Path("verifier"), dump=root / "dump",
                                          expander_root=root, output=root / "published", report=root / "report", workers=2)

                def run(argv, **kwargs):
                    calls.append(argv[0])
                    if argv[0] == "builder":
                        self.assertTrue((root / ".published.building" / ".incomplete").exists())
                        if scenario == "encode_failure":
                            raise subprocess.CalledProcessError(1, argv)
                        record = dict(version=1,start_page=0,requested_limit=None,index_byte_offset=0,
                                      pages_seen=2,page_index_identity=identity.copy())
                        if scenario == 'foreign_index': record['page_index_identity']['inode'] += 1
                        if scenario == 'offset': record['index_byte_offset'] = 1
                        if scenario == 'limited': record['requested_limit'] = 2
                        if scenario != 'missing_coverage': coverage.write_text(json.dumps(record))
                        if scenario == 'changed_index':
                            replacement = root/'replace.tsv'
                            replacement.write_bytes(index.read_bytes().replace(b'\tx\t',b'\tz\t'))
                            replacement.replace(index)
                        log = kwargs["stdout"]
                        log.buffer.write(b"diagnostic from source: \xff\n")
                        if scenario == "missing_count":
                            log.write("pages=2 main_pages=unavailable\n")
                        else:
                            selected = 1 if scenario == 'short_corpus' else 2
                            extra = '' if scenario == 'legacy_summary' else ' pages_with_diagnostics=' + {
                                'with_diagnostics':'1','invalid_diagnostics':'3'}.get(scenario,'0')
                            modern = '' if scenario=='legacy_summary' else ' '+fields(shared)
                            if scenario=='partial_writer_summary': modern = ' language_records=3'
                            if scenario=='duplicates_in_writer': modern += ' rhymes=1'
                            if scenario=='encoder_only_spoof': log.write("verified compiled blobs: "+fields(shared)+"\n")
                            main_count = 0 if scenario == 'all_zero_records' else selected
                            log.write(f"pages={selected} main_pages={main_count}{extra}{modern}\n")
                        if scenario == "repeated_count":
                            log.write("pages=1 main_pages=1\n")
                    else:
                        self.assertEqual(argv[0], "verifier")
                        self.assertFalse(args.output.exists())
                        if scenario == "changed_coverage":
                            record = json.loads(coverage.read_bytes())
                            record['pages_seen'] = 1
                            coverage.write_text(json.dumps(record))
                        if scenario == 'changed_dump': (root/'dump').write_bytes(b"yx")
                        actual = shared.copy()
                        if scenario=='lost_language_record': actual['language_records'] -= 1
                        if scenario=='lost_alias':
                            actual['alias_records'] -= 1
                            actual['rhymes'] += 1  # same total; different stored kinds
                        if scenario=='missing_verified_field': del actual['language_records']
                        if scenario=='malformed_verified': actual['language_records'] = '3.0'
                        if scenario not in ('legacy_summary','encoder_only_spoof','no_verifier_summary'):
                            kwargs["stdout"].write("verified compiled blobs: "+fields(actual)+"\n")
                            if scenario=='repeated_verifier_summary':
                                kwargs["stdout"].write("verified compiled blobs: "+fields(actual)+"\n")
                        if scenario == "verify_failure":
                            raise subprocess.CalledProcessError(1, argv)

                passed = scenario in ('pass','with_diagnostics','legacy_summary','all_zero_records','partial_writer_summary')
                with patch("validate_corpus.subprocess.run", side_effect=run):
                    if passed:
                        validate(args)
                    else:
                        with self.assertRaises((subprocess.CalledProcessError, ValueError)):
                            validate(args)
                status = json.loads((args.report / "status.json").read_text())
                self.assertEqual(status["state"], "passed" if passed else "failed")
                self.assertEqual(args.output.exists(), passed)
                if passed:
                    self.assertEqual(status['page_index_sha256'],hashlib.sha256(index.read_bytes()).hexdigest())
                    self.assertEqual(status['selected_pages'],2)
                    self.assertEqual(status['verified_record_counts'],None if scenario=='legacy_summary' else shared)
                    self.assertEqual(status['compared_writer_counts'],None if scenario=='legacy_summary' else
                                     {'language_records':3} if scenario=='partial_writer_summary' else shared)
                    self.assertEqual(status['pages_with_diagnostics'],{'with_diagnostics':1,'legacy_summary':None}.get(scenario,0))
                if scenario in ('missing_coverage','foreign_index','offset','limited','changed_index'):
                    self.assertEqual(calls,['builder'])
                if not passed:
                    self.assertTrue((root / ".published.building" / ".incomplete").exists())


if __name__ == "__main__":
    unittest.main()
