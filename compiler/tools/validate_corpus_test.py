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
from validate_corpus import compare_verified_counts, validate


class CorpusPublicationTest(unittest.TestCase):
    def test_physical_output_belongs_to_deep_verifier(self):
        self.run_scenarios(("orphan_language", "unseen_fixed", "missing_selected_language", "compressed_only", "dual_representation", "unfinished_representation",
                            "changed_blob", "added_after_verify", "changed_catalog", "changed_namespace",
                            "envelopes", "incomplete_envelopes", "unbound_envelope", "duplicate_envelope",
                            "wrong_kind_envelope", "wrong_count_envelope"))

    def test_publication_requires_complete_encoding_and_verification(self):
        self.run_scenarios(("pass", "encode_failure", "short_corpus", "missing_count", "repeated_count", "verify_failure",
                         "missing_coverage", "foreign_index", "offset", "limited", "changed_index", "changed_dump", "changed_coverage",
                         "with_diagnostics", "invalid_diagnostics", "legacy_summary", "lost_language_record", "lost_alias",
                         "no_verifier_summary", "repeated_verifier_summary", "encoder_only_spoof", "missing_verified_field",
                         "malformed_verified", "duplicates_in_writer", "partial_writer_summary", "all_zero_records"))

    def test_unresolved_records_bind_to_the_reserved_member(self):
        # These are verifier *protocol* cases, not a replacement for its binary.
        root = Path('output')
        member = 'languages/' + hashlib.sha256(b'Unclassified').hexdigest() + '.wikblb'
        other = 'languages/' + hashlib.sha256(b'English').hexdigest() + '.wikblb'
        def envelope(name, count):
            return 'BLOB_READER_ENVELOPE ' + json.dumps(dict(
                schema='wikidict.verified-blob-reader-envelope.v1', path=str(root/name),
                kind='language', measurements={'records':count}))
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp)/'combined'
            before = b'unverified language data: blobs=1 records=9999\n'
            def run(counts, *, reserved=True, envelopes=True, total=5):
                files = [other] + ([member+'.xz'] if reserved else [])
                lines = ([envelope(other,total-2 if reserved else total)] +
                         ([envelope(member,2)] if reserved else [])) if envelopes else []
                lines.append(f'verified compiled blobs: language_blobs={len(files)} language_records={total}')
                lines.extend('unverified language data: '+line for line in counts)
                log.write_bytes(before + ('\n'.join(lines)+'\n').encode())
                return compare_verified_counts(log,len(before),{},root,files)[2]
            self.assertIsNone(run([]))  # omitted is unknown, not zero
            self.assertEqual(run(['blobs=0 records=0']),dict(blobs=0,records=0))
            self.assertEqual(run(['blobs=1 records=2']),dict(blobs=1,records=2))
            self.assertEqual(run(['blobs=1 records=2'],envelopes=False),dict(blobs=1,records=2))
            for counts, options in [
                (['blobs=1 records=2'], {'reserved':False}),
                (['blobs=1 records=3'], {}),  # still below total, but from another member
                (['blobs=0 records=2'], {}), (['blobs=2 records=5'], {}),
                (['blobs=1 records=6'], {'envelopes':False}),
                (['blobs=1'], {}), (['blobs=1 records=-1'], {}),
                (['blobs=1 records=2 records=2'], {}),
                (['blobs=1 records=2','blobs=0 records=0'], {}),
            ]:
                with self.subTest(counts=counts,options=options), self.assertRaises(ValueError):
                    run(counts,**options)

    def test_exposes_native_unresolved_counts_in_published_status(self):
        self.run_scenarios(('unresolved_member',))

    def run_scenarios(self, scenarios):
        scratch = Path(__file__).resolve().parents[2] / '.tmp'
        scratch.mkdir(exist_ok=True)
        for scenario in scenarios:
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
                        staging = coverage.parent
                        names = [] if scenario == 'all_zero_records' else ['English','Unclassified' if scenario=='unresolved_member' else 'polski']
                        (staging/'languages.tsv').write_bytes(('heading\n'+''.join(h+'\n' for h in names)).encode())
                        if names:
                            (staging/'languages').mkdir()
                            for h in names:
                                member = staging/'languages'/(hashlib.sha256(h.encode()).hexdigest()+'.wikblb')
                                member.write_bytes(b'controlled writer output')
                            (staging/'aliases.wikblb').write_bytes(b'alias')
                            (staging/'rhymes.wikblb').write_bytes(b'rhyme')
                        if scenario == 'missing_selected_language': member.unlink()
                        if scenario == 'orphan_language': (member.parent/('a'*64+'.wikblb')).write_bytes(b'orphan')
                        if scenario == 'unseen_fixed': (staging/'other.wikblb').write_bytes(b'unvisited')
                        if scenario == 'compressed_only': (staging/'rhymes.wikblb').rename(staging/'rhymes.wikblb.xz')
                        if scenario == 'dual_representation': (staging/'rhymes.wikblb.xz').write_bytes(b'unvisited')
                        if scenario == 'unfinished_representation': (staging/'rhymes.wikblb.xz.part').write_bytes(b'partial')
                        (staging/'namespace-coverage.json').write_text('{}')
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
                        staging = coverage.parent
                        if scenario == 'changed_blob':
                            # Same logical name, byte count and contents; different physical file.
                            replacement = root/'replacement'
                            replacement.write_bytes((staging/'rhymes.wikblb').read_bytes())
                            replacement.replace(staging/'rhymes.wikblb')
                        if scenario == 'added_after_verify': (staging/'citations.wikblb').write_bytes(b'late')
                        if scenario == 'changed_catalog': (staging/'languages.tsv').write_text('heading\n')
                        if scenario == 'changed_namespace': (staging/'namespace-coverage.json').write_text('{ }')
                        if 'envelope' in scenario or scenario == 'compressed_only':
                            observations = [(str(path),'language',n) for n,path in enumerate(sorted((staging/'languages').iterdir()),1)]
                            observations += [(str(staging/'aliases.wikblb'),'alias',1),(str(staging/'rhymes.wikblb'),'rhymes',1)]
                            if scenario == 'incomplete_envelopes': observations.pop()
                            if scenario == 'unbound_envelope': observations[-1]=(str(root/'rhymes.wikblb'),'rhymes',1)
                            if scenario == 'duplicate_envelope': observations.append(observations[-1])
                            if scenario == 'wrong_kind_envelope': observations[-1]=(observations[-1][0],'thesaurus',1)
                            if scenario == 'wrong_count_envelope': observations[-1]=(observations[-1][0],'rhymes',2)
                            for name,kind,n in observations:
                                kwargs['stdout'].write('BLOB_READER_ENVELOPE '+json.dumps(dict(
                                    schema='wikidict.verified-blob-reader-envelope.v1',path=name,kind=kind,
                                    measurements={'records':n}))+'\n')
                        actual = shared.copy()
                        if scenario=='lost_language_record': actual['language_records'] -= 1
                        if scenario=='lost_alias':
                            actual['alias_records'] -= 1
                            actual['rhymes'] += 1  # same total; different stored kinds
                        if scenario=='missing_verified_field': del actual['language_records']
                        if scenario=='malformed_verified': actual['language_records'] = '3.0'
                        if scenario not in ('legacy_summary','encoder_only_spoof','no_verifier_summary'):
                            kwargs["stdout"].write("verified compiled blobs: "+fields(actual)+"\n")
                            if scenario=='unresolved_member':
                                kwargs['stdout'].write('unverified language data: blobs=1 records=2\n')
                            if scenario=='repeated_verifier_summary':
                                kwargs["stdout"].write("verified compiled blobs: "+fields(actual)+"\n")
                        if scenario == "verify_failure":
                            raise subprocess.CalledProcessError(1, argv)

                passed = scenario in ('pass','with_diagnostics','legacy_summary','all_zero_records','partial_writer_summary','compressed_only','envelopes','unresolved_member')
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
                    self.assertEqual(status['bound_blob_files'],0 if scenario=='all_zero_records' else 4)
                    self.assertEqual(status['observed_verifier_blob_files'],4 if scenario in ('envelopes','compressed_only') else None)
                    self.assertEqual(status['page_index_sha256'],hashlib.sha256(index.read_bytes()).hexdigest())
                    self.assertEqual(status['selected_pages'],2)
                    self.assertEqual(status['verified_record_counts'],None if scenario=='legacy_summary' else shared)
                    self.assertEqual(status['unverified_language_data'],dict(blobs=1,records=2) if scenario=='unresolved_member' else None)
                    self.assertEqual(status['compared_writer_counts'],None if scenario=='legacy_summary' else
                                     {'language_records':3} if scenario=='partial_writer_summary' else shared)
                    self.assertEqual(status['pages_with_diagnostics'],{'with_diagnostics':1,'legacy_summary':None}.get(scenario,0))
                if scenario in ('missing_coverage','foreign_index','offset','limited','changed_index','orphan_language','unseen_fixed','missing_selected_language','dual_representation','unfinished_representation'):
                    self.assertEqual(calls,['builder'])
                if not passed:
                    self.assertTrue((root / ".published.building" / ".incomplete").exists())


if __name__ == "__main__":
    unittest.main()
