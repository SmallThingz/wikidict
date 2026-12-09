import argparse
import bz2
import json
import os
import hashlib
import gzip
import lzma
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.dont_write_bytecode = True
from validate_corpus import check_main_pages, check_record_extent, compare_verified_counts, validate, verifier_inputs
from audit_checkpoint import file_binding
from edition_publication import check_language_members, fallback_record_counts


def write_test_stream(root, mode, data):
    from compression import zstd
    wire = (bz2.compress if mode=='bz2' else zstd.compress)(data)
    (root/'dump').write_bytes(wire)
    (root/'dump-streams.tsv').write_text(f'# dict-dump-streams-v1\n0\t0\t{len(wire)}\n')


class CorpusPublicationTest(unittest.TestCase):
    def test_full_index_cannot_hide_a_false_or_repeated_writer_main_page_count(self):
        self.run_scenarios(('main_count_underclaim','main_count_twice','selected_count_twice'))

    def test_writer_main_ceiling_uses_source_present_rows_not_total_index_size(self):
        from page_index_audit import selected_index_census
        index=Path(__file__).with_name('testdata')/'gv-regional-proper-nouns'/'dated-page-index.tsv'
        census=selected_index_census(index)
        self.assertEqual(census['page_index_sha256'],'fe90eb7d04e2d2f2f0caaead9c595ccf5e56eb74915ba43de3dfd2d6a6d4a540')
        self.assertEqual((census['input_pages'],census['namespace_rows']['0']),(1560,613))
        check_main_pages(613,census,None)
        with self.assertRaisesRegex(ValueError,'0..613, got 614'):
            check_main_pages(614,census,None)
        withheld=dict(census,rows_without_source={'0':1})
        with self.assertRaisesRegex(ValueError,'0..612, got 613'):
            check_main_pages(613,withheld,None)
        # Only completed and metadata main pages prove a lower bound. Duplicate
        # rows, other namespaces and record multiplicity do not raise it.
        row=dict(id=0,expanded_pages=600,fallback_pages=2,site_metadata_rows=1,duplicate_rows=9)
        coverage=dict(namespaces=[dict(row,id=10),row])
        check_main_pages(603,withheld,coverage)
        with self.assertRaisesRegex(ValueError,'603..612, got 602'):
            check_main_pages(602,withheld,coverage)

    def test_preverification_catalog_fits_the_actual_native_reader_limit(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            # One byte above the Reader limit, sparse: do not write or parse 16 MiB of text.
            with (root/'languages.tsv').open('wb') as catalog:
                catalog.truncate(16 * 1024 * 1024 + 1)
            with self.assertRaisesRegex(ValueError,'language catalog'):
                verifier_inputs(root,check_catalog=True)

    def test_bound_catalog_bytes_still_select_the_retained_italian_member(self):
        root = Path(__file__).resolve().parents[2]/'desktop/tests/fixtures/it-cediglia-disclosure'
        files = {'languages.tsv': dict(size=17, sha256='26b96e37e99806d7fd54ca15386b1c10c3c668fc987aa52d169ae355d915b9b7'),
                 'languages/2cb4c2ac5779606a1fc2ff523ddacb4fd3a31294935a676b44c8e5a966586c5a.wikblb': {}}
        with patch('edition_publication.MAX_LANGUAGE_CATALOG_BYTES', 17):
            check_language_members(root, files)
        with patch('edition_publication.MAX_LANGUAGE_CATALOG_BYTES', 16), self.assertRaisesRegex(ValueError,'catalog size'):
            check_language_members(root, files)
        for altered in ({'size': 17.0}, {'sha256': 'a' * 64}):
            with self.subTest(altered=altered), self.assertRaisesRegex(ValueError,'inventory changed'):
                check_language_members(root, {**files, 'languages.tsv': {**files['languages.tsv'], **altered}})

    def test_physical_output_belongs_to_deep_verifier(self):
        self.run_scenarios(("orphan_language", "unseen_fixed", "missing_selected_language", "compressed_only", "dual_representation", "unfinished_representation",
                            "changed_blob", "added_after_verify", "changed_catalog", "changed_namespace",
                            "envelopes", "incomplete_envelopes", "unbound_envelope", "duplicate_envelope",
                            "wrong_kind_envelope", "wrong_count_envelope"))

    def test_verifier_byte_measurements_bind_to_selected_members_before_publication(self):
        self.run_scenarios(('raw_bytes_envelope', 'catalog_bytes_envelope', 'missing_size_envelope',
                            'xz_bool_envelope', 'xz_catalog_envelope', 'xz_logical_envelope_ok'))

    def test_xz_logical_measurements_must_match_the_selected_stream_indexes(self):
        self.run_scenarios(('xz_transport_envelope', 'xz_extra_byte_envelope',
                            'xz_first_stream_envelope', 'xz_broken_index_envelope', 'xz_logical_envelope_ok'))

    def test_retained_cediglia_member_and_catalog_sizes_are_not_interchangeable(self):
        # Real file bindings, controlled verifier protocol; not a native run.
        root = Path(__file__).resolve().parents[2]/'desktop/tests/fixtures/it-cediglia-disclosure'
        files = verifier_inputs(root, check_catalog=True)
        name = 'languages/2cb4c2ac5779606a1fc2ff523ddacb4fd3a31294935a676b44c8e5a966586c5a.wikblb'
        self.assertEqual(hashlib.sha256((root/name).read_bytes()).hexdigest(),
                         '43cd39cdfbd3cf14a1dee5e925a872e5b718184d27446690d8e3c6007ff80ee0')
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp)/'verifier.log'
            def compare(logical, catalog):
                row = dict(schema='wikidict.verified-blob-reader-envelope.v1', path=str(root/name),
                           kind='language', measurements=dict(records=1, logical_bytes=logical, catalog_bytes=catalog))
                log.write_text('BLOB_READER_ENVELOPE '+json.dumps(row)+'\n'
                               'verified compiled blobs: language_blobs=1 language_records=1\n')
                return compare_verified_counts(log,0,{},root,files)
            self.assertEqual(compare(8368,17)[1],1)
            for logical,catalog in ((8367,17),(8368,18),(17,8368),(8368,True),(8368.0,17)):
                with self.subTest(logical=logical,catalog=catalog), self.assertRaisesRegex(ValueError,'bytes'):
                    compare(logical,catalog)

    def test_single_writer_record_must_fill_the_verifiers_reported_extent(self):
        # A genuine one-row raw member, not a whole Italian edition or a verifier run.
        root = Path(__file__).resolve().parents[2]/'desktop/tests/fixtures/it-cediglia-disclosure'
        files = verifier_inputs(root, check_catalog=True)
        name, = (path for path in files if path.endswith('.wikblb'))
        raw = (root/name).read_bytes()
        self.assertEqual(hashlib.sha256(raw).hexdigest(),
                         '43cd39cdfbd3cf14a1dee5e925a872e5b718184d27446690d8e3c6007ff80ee0')
        self.assertEqual(raw[21:32], b'cediglia\0\x90A')  # canonical varint for 8336
        measured = dict(records=1, logical_bytes=len(raw), catalog_bytes=17, header_bytes=21,
                        native_index_bytes=25, largest_record_bytes=8336)
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp)/'verifier.log'
            def compare(**changes):
                row = dict(schema='wikidict.verified-blob-reader-envelope.v1', path=str(root/name),
                           kind='language', measurements=measured | changes)
                log.write_text('BLOB_READER_ENVELOPE '+json.dumps(row)+'\n'
                               'verified compiled blobs: language_blobs=1 language_records=1\n')
                return compare_verified_counts(log, 0, {}, root, files)
            self.assertEqual(compare()[1], 1)
            for field, wrong in (('largest_record_bytes',8335), ('largest_record_bytes',8337),
                                 ('header_bytes',20), ('header_bytes',22), ('native_index_bytes',24),
                                 ('native_index_bytes',26), ('native_index_bytes',False),
                                 ('largest_record_bytes',1 << 64)):
                with self.subTest(field=field, wrong=wrong), self.assertRaisesRegex(ValueError, 'record extent'):
                    compare(**{field:wrong})

    def test_record_extent_bounds_respect_varint_width_and_unreported_measurements(self):
        # A fixed member has a known 9-byte header and each single-character
        # key uses two bytes on disk (18 in the native index).
        def check(count, size, **measurements):
            check_record_extent('supplemental.wikblb', 'supplemental',
                                dict(records=count, logical_bytes=size, **measurements))
        check(0, 9, header_bytes=9, native_index_bytes=0, largest_record_bytes=0)
        for wrong in (dict(header_bytes=10), dict(native_index_bytes=1), dict(largest_record_bytes=1)):
            with self.subTest(wrong=wrong), self.assertRaisesRegex(ValueError, 'record extent'):
                check(0, 9, **wrong)
        for maximum, width in ((127,1),(128,2),(16383,2),(16384,3)):
            minimum = 9 + 4 + (4 + 1) + maximum + width
            maximum_size = 9 + 4 + 2 * (maximum + width)
            for size in (minimum, maximum_size):
                check(2, size, native_index_bytes=36, largest_record_bytes=maximum)
            for size in (minimum - 1, maximum_size + 1):
                with self.subTest(size=size), self.assertRaisesRegex(ValueError, 'record extent'):
                    check(2, size, native_index_bytes=36, largest_record_bytes=maximum)
            # Without an exact key length, extra bytes can belong to a title.
            check(2, maximum_size + 1, largest_record_bytes=maximum)
        with self.assertRaisesRegex(ValueError, 'record extent'):
            check(1 << 62, 8368, largest_record_bytes=4)
        check(1, 1)  # Legacy totals alone never claim these measurements.

    def test_publication_requires_complete_encoding_and_verification(self):
        self.run_scenarios(("pass", "encode_failure", "short_corpus", "missing_count", "repeated_count", "verify_failure",
                         "missing_coverage", "foreign_index", "offset", "limited", "changed_index", "changed_dump", "changed_coverage",
                         "with_diagnostics", "invalid_diagnostics", "legacy_summary", "lost_language_record", "lost_alias",
                         "no_verifier_summary", "repeated_verifier_summary", "encoder_only_spoof", "missing_verified_field",
                         "malformed_verified", "duplicates_in_writer", "partial_writer_summary", "all_zero_records"))

    def test_measured_reserved_header_distinguishes_missing_code_from_a_coded_heading(self):
        # Writer24 retained Odia record. Only the verifier log and catalog are
        # controlled here; bind the original file in place, not a new edition.
        member = Path(__file__).resolve().parents[2]/'desktop/web/testdata/or-audio/3667.wikblb'
        with member.open('rb') as f:
            self.assertEqual(hashlib.file_digest(f, 'sha256').hexdigest(),
                             'fa5327f158ffb72ba90b48b8233f693600c6351ed571726d6d425fc68b450057')
            f.seek(0)
            self.assertEqual(f.read(23), b'WIKBLB08\x01\0Unclassified\0')
        name = 'languages/' + hashlib.sha256(b'Unclassified').hexdigest() + '.wikblb'
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            catalog = root/'languages.tsv'
            catalog.write_bytes(b'heading\nUnclassified\n')
            bindings = {name:file_binding(member), catalog.name:file_binding(catalog)}
            def check(header, blobs):
                metrics = dict(records=1, logical_bytes=member.stat().st_size, catalog_bytes=catalog.stat().st_size)
                if header is not None:
                    metrics['header_bytes'] = header
                row = dict(schema='wikidict.verified-blob-reader-envelope.v1', kind='language',
                           path=str(root/name), measurements=metrics)
                lines = ['BLOB_READER_ENVELOPE '+json.dumps(row),
                         'verified compiled blobs: language_blobs=1 language_records=1']
                if blobs is not None:
                    lines.append(f'unverified language data: blobs={blobs} records={blobs}')
                log = root/'verifier.log'
                log.write_text('\n'.join(lines)+'\n')
                return compare_verified_counts(log, 0, {}, root, bindings)[2]
            self.assertEqual(check(23,1), dict(blobs=1, records=1))
            # The name alone never means an absent code: two extra metadata
            # bytes allow a coded collection with the same literal heading.
            self.assertEqual(check(25,0), dict(blobs=0, records=0))
            self.assertEqual(check(None,0), dict(blobs=0, records=0))
            self.assertIsNone(check(23,None))
            for header, blobs in ((23,0),(25,1),(22,None)):
                with self.subTest(header=header, blobs=blobs), self.assertRaisesRegex(ValueError, 'reserved.*header'):
                    check(header,blobs)

    def test_unresolved_records_bind_to_the_reserved_member(self):
        # These are verifier *protocol* cases, not a replacement for its binary.
        member = 'languages/' + hashlib.sha256(b'Unclassified').hexdigest() + '.wikblb'
        other = 'languages/' + hashlib.sha256(b'English').hexdigest() + '.wikblb'
        def envelope(name, count):
            return 'BLOB_READER_ENVELOPE ' + json.dumps(dict(
                schema='wikidict.verified-blob-reader-envelope.v1', path=str(root/name),
                kind='language', measurements=dict(records=count, logical_bytes=64, catalog_bytes=17)))
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp)/'combined'
            root = Path(tmp)/'root'
            (root/'languages').mkdir(parents=True)
            (root/other).write_bytes(bytes(64))
            (root/(member+'.xz')).write_bytes(lzma.compress(bytes(64), preset=0))
            (root/'languages.tsv').write_bytes(bytes(17))
            before = b'unverified language data: blobs=1 records=9999\n'
            def run(counts, *, reserved=True, envelopes=True, total=5):
                files = [other] + ([member+'.xz'] if reserved else [])
                lines = ([envelope(other,total-2 if reserved else total)] +
                         ([envelope(member,2)] if reserved else [])) if envelopes else []
                lines.append(f'verified compiled blobs: language_blobs={len(files)} language_records={total}')
                lines.extend('unverified language data: '+line for line in counts)
                log.write_bytes(before + ('\n'.join(lines)+'\n').encode())
                bindings = {name:file_binding(root/name) for name in [*files,'languages.tsv']}
                return compare_verified_counts(log,len(before),{},root,bindings)[2]
            self.assertIsNone(run([]))  # omitted is unknown, not zero
            self.assertEqual(run(['blobs=0 records=0']),dict(blobs=0,records=0))
            self.assertEqual(run(['blobs=1 records=2']),dict(blobs=1,records=2))
            self.assertEqual(run(['blobs=1 records=2'],envelopes=False),dict(blobs=1,records=2))
            self.assertEqual(run(['blobs=1 records=4'],envelopes=False),dict(blobs=1,records=4))
            for counts, options in [
                (['blobs=1 records=2'], {'reserved':False}),
                (['blobs=1 records=3'], {}),  # still below total, but from another member
                (['blobs=0 records=2'], {}), (['blobs=2 records=5'], {}),
                (['blobs=1 records=6'], {'envelopes':False}),
                (['blobs=1 records=5'], {'envelopes':False}),  # leaves English empty
                (['blobs=1 records=0'], {'envelopes':False}),  # reserved member itself empty
                (['blobs=1'], {}), (['blobs=1 records=-1'], {}),
                (['blobs=1 records=2 records=2'], {}),
                (['blobs=1 records=2','blobs=0 records=0'], {}),
            ]:
                with self.subTest(counts=counts,options=options), self.assertRaises(ValueError):
                    run(counts,**options)

    def test_fallback_titles_on_the_retained_upper_sorbian_stream_index(self):
        # Original producer index, controlled claims. These rows do not assert
        # a fallback actually occurred or that the compiled edition is present.
        index = Path(__file__).with_name('testdata')/'hsb-figure242'/'page-index.tsv'
        with index.open('rb') as stream:
            self.assertEqual(hashlib.file_digest(stream,'sha256').hexdigest(),
                             'bd4d46438ae01d1d97392d0b4026f66b0a735bca2f5fbdaed3720c87ad9ab0ce')
        def check(owners):
            lines = (json.dumps(dict(namespace=ns,title=t,reasons=['controlled'])) for ns,t in owners)
            return fallback_record_counts(lines,'test claims',producer_index=index)
        home = 'Wikisłownik:Hłowna strona'
        self.assertEqual(check([(0,'Main Page'),(2,'Wužiwar:Tlustulimu'),(4,home)]),
                         ({0:1,2:1,4:1},{'controlled':3}))
        # Main Page redirects to home. Its destination exists as a page of
        # namespace 4; neither fact makes it an original title in namespace 0.
        with self.assertRaisesRegex(ValueError,'absent from selected producer index'):
            check([(0,home)])

    def test_whole_corpus_checks_fallback_reasons_and_page_dispositions(self):
        self.run_scenarios(('with_diagnostics','missing_fallback','extra_fallback','wrong_namespace_fallback','foreign_fallback_title',
                            'unavailable_fallback_title','compressed_fallback','legacy_summary',
                            'operational_fallback','missing_input_fallback','changed_fallback','duplicate_fallback_reports'))

    def test_summary_only_verifier_cannot_count_records_without_their_published_member(self):
        # Matching writer/verifier summaries are not independent of the inventory.
        # Exercise the publication decision, even with no per-member envelopes.
        self.run_scenarios(('empty_with_records', 'wrong_language_blob_total', 'missing_alias_owner',
                            'swapped_fixed_owner', 'present_zero_record_owner'))

    def test_other_records_cannot_hide_an_empty_named_language_member(self):
        self.run_scenarios(('empty_language_envelope','too_few_language_records','zero_feature_envelope_ok'))

    def test_exposes_native_unresolved_counts_in_published_status(self):
        self.run_scenarios(('unresolved_member',))

    def test_completed_page_floor_distinguishes_empty_corpora_from_lost_records(self):
        self.run_scenarios(('all_zero_records','completed_but_no_member','completed_but_short_output','multiple_records_per_page','aliases_are_records'))

    def test_alias_classified_namespaces_cannot_trade_records_between_kinds(self):
        # The writer and verifier report the SAME counts. Two selected pages,
        # one main and one rhyme, each either expanded or an emitted redirect.
        # All cases clear the aggregate floor and have all four physical files.
        cases = {
            # rhyme-source aliases, language records, ordinary rhymes, aliases, mismatch
            'missing_main': (0, 0, 2, 0, 'language'),
            'missing_rhyme_summary': (0, 3, 1, 0, 'unreported'),
            'rhyme_ordinary': (0, 3, 1, 0, None),
            'rhyme_is_alias': (1, 3, 0, 1, None),
            'lost_rhyme_in_language': (0, 4, 0, 0, 'rhymes'),
            'extra_rhyme_from_language': (0, 2, 2, 0, 'rhymes'),
            'lost_rhyme_alias': (1, 4, 0, 0, 'alias'),
            'extra_alias_from_language': (0, 2, 1, 1, 'alias'),
        }
        self.run_scenarios(cases, namespace_cases=cases)

    def test_namespace_dispositions_must_describe_the_selected_index(self):
        self.run_scenarios(('wrong_source_namespace','wrong_redirect_source','lost_source_unavailable','indexed_bz2','indexed_zstd'))

    def test_only_source_present_rows_can_supply_completed_aliases(self):
        # Same namespace/redirect/availability totals throughout; which row
        # has source determines whether the only completed row can be an alias.
        self.run_scenarios(('unavailable_redirect_ok','unavailable_ordinary_ok',
                            'unavailable_redirect_claimed','only_redirect_not_counted'))

    def test_dated_italian_routing_is_bound_before_any_writer_work(self):
        # Real co-selected inputs for 我, p49004/r4026594, not a compiled edition.
        # The sentinel represents entry into Writer; neither Writer nor verifier runs.
        class ReachedWriter(Exception): pass
        data = Path(__file__).with_name('testdata')
        namespace = (data/'it-per/namespace-registry.tsv').read_bytes()
        site = (data/'it-wo275/figure-siteinfo.raw.json').read_bytes()
        row = (data/'it-wo275/index-row.tsv').read_bytes()
        for raw, digest in ((namespace,'8fc73407a5f932ba725c3339034fc0aa9894078272b08a5ae62566a834496996'),
                            (site,'58177d7029c25bdbb248f6b457c5872f304f2a4012cf054f68c35786f14e77db'),
                            (row,'484c2265634ce38e5d74ccff9bc233701f2980b0d8ba00f38cb3074d94394bdc')):
            self.assertEqual(hashlib.sha256(raw).hexdigest(),digest)
        header = b'# dict-page-index-v3\tmultistream-zstd\n'
        for variant,error in (('current',None),('no_site',None),('legacy',None),
                              ('missing_route','unregistered namespace'),('unused_second_main','registry routing'),
                              ('wrong_date','site identity'),('foreign_registry','site identity'),
                              ('other_query_wiki','site identity'),('other_language','site identity')):
            with self.subTest(variant=variant), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                selected = namespace
                if variant=='unused_second_main':
                    selected = selected.replace(b'compile_only\tvirtual_namespace',b'main\tvirtual_namespace',1)
                    self.assertNotEqual(selected,namespace)
                (root/'namespace-registry.tsv').write_bytes(selected)
                record = json.loads(site)
                if variant=='legacy': record = {'query':record['query']}
                if variant=='wrong_date': record['date']='20260901'
                if variant=='foreign_registry': record['namespace_registry_sha256']='0'*64
                if variant=='other_query_wiki': record['query']['general']['wikiid']='srwiktionary'
                if variant=='other_language': record['content_language']='fr'
                if variant!='no_site':
                    (root/'namespace-siteinfo.raw.json').write_bytes(site if variant=='current' else json.dumps(record).encode())
                fields=row.rstrip(b'\n').split(b'\t')
                if variant=='missing_route': fields[10]=b'999999'
                (root/'page-index.tsv').write_bytes(header+b'\t'.join(fields)+b'\n')
                args=argparse.Namespace(builder='writer',verifier='verifier',expander_root=root,
                                        dump=root/'dump',output=root/'published',report=root/'report',workers=1)
                # Preserve the original page's stream ID. Only the physical
                # table shape is controlled; this gate never decodes a frame.
                streams = int(fields[0]) + 1
                (root/'dump-streams.tsv').write_text('# dict-dump-streams-v1\n'+''.join(f'{i}\t{i}\t1\n' for i in range(streams)))
                args.dump.write_bytes(bytes(streams))
                with patch('validate_corpus.subprocess.run',side_effect=ReachedWriter()) as run:
                    if error:
                        with self.assertRaisesRegex(ValueError,error): validate(args)
                        run.assert_not_called()
                    else:
                        with self.assertRaises(ReachedWriter): validate(args)
                        self.assertEqual(run.call_args.args[0][0],'writer')
                        status=json.loads((args.report/'status.json').read_text())
                        self.assertEqual(status['selected_namespace_input']['wiki'],'itwiktionary')
                        self.assertEqual(status['selected_namespace_input']['date'],'20261001')
                self.assertFalse(args.output.exists())

    def test_language_snapshot_is_the_expanders_current_content_language(self):
        data = Path(__file__).with_name('testdata')
        registry = data/'it-per/namespace-registry.tsv'
        it = data/'it-per/language-registry.tsv'
        gv = data/'gv-bitw/language-registry.tsv'
        pin = '3506c4abb9b99e465be82bc038f62bd4e159cf76a507bd83512a5159c40d17e1'
        self.assertEqual(hashlib.sha256(it.read_bytes()).hexdigest(),pin)
        self.assertEqual(hashlib.sha256(gv.read_bytes()).hexdigest(),
                         '1090d56ab2249135982d548f3d39d37884f98cbea9f2a723a292c64d98595f85')
        class ReachedWriter(Exception): pass
        for case in ('foreign','correct','absent','legacy','duplicate','invalid','late_swap','late_add'):
            with self.subTest(case=case), tempfile.TemporaryDirectory() as tmp:
                root=Path(tmp); selected=root/'language-registry.tsv'
                (root/'namespace-registry.tsv').symlink_to(registry)
                if case=='foreign': selected.symlink_to(gv)
                elif case in ('correct','late_swap'): selected.symlink_to(it)
                elif case=='duplicate': selected.write_bytes(b'# content-language\tit\n# mediawiki\n# content-language\tit\n')
                elif case=='invalid': selected.write_bytes(b'# mediawiki\n# content-language\tit \n')
                elif case=='legacy': selected.write_bytes(b'it\tItalian\n')
                (root/'dump').write_bytes(b't')
                (root/'page-index.tsv').write_bytes(b'0\t1\tt\t\t9\t8\tT\tu\twikitext\t0\t1\t0\n')
                args=argparse.Namespace(builder='writer',verifier='verifier',expander_root=root,
                                        dump=root/'dump',output=root/'edition',report=root/'report',workers=1)
                def invoke(_,**opts):
                    if case not in ('late_swap','late_add'): raise ReachedWriter()
                    if case=='late_swap': selected.unlink()
                    selected.symlink_to(gv)
                    opts['stdout'].write('pages=1 main_pages=1\n')
                with patch('validate_corpus.subprocess.run',side_effect=invoke) as spawn:
                    if case in ('foreign','duplicate','invalid'):
                        with self.assertRaisesRegex(ValueError,'language registry'): validate(args)
                        spawn.assert_not_called()
                    elif case.startswith('late_'):
                        with self.assertRaisesRegex(ValueError,'routing input changed'): validate(args)
                        spawn.assert_called_once()  # Never reach verification/rename.
                    else:
                        with self.assertRaises(ReachedWriter): validate(args)
                        spawn.assert_called_once()
                        state=json.loads((args.report/'status.json').read_bytes())
                        if case=='correct':
                            self.assertEqual(state['selected_language_input'],dict(content_language='it',sha256=pin))
                        elif case=='legacy':
                            self.assertIsNone(state['selected_language_input']['content_language'])
                        else: self.assertNotIn('selected_language_input',state)
                self.assertFalse(args.output.exists())

    def test_dated_dump_and_resolved_name_cannot_cross_the_expander_generation(self):
        registry=Path(__file__).with_name('testdata')/'it-per/namespace-registry.tsv'
        # A name is a negative identity check, not a checksum or a whole edition.
        good='itwiktionary-20261001-pages-meta-current.xml'
        for supplied,physical,accept in (
                (good,good,True),('raw.xml',good,True),('raw.xml','dump.data',True),
                ('gvwiktionary-20261001-pages-meta-current.xml','dump.data',False),
                ('raw.xml','itwiktionary-20260901-pages-meta-current.xml.bz2',False),
                (good,'gvwiktionary-20261001-pages-meta-current.xml',False)):
            with self.subTest(supplied=supplied,physical=physical), tempfile.TemporaryDirectory() as tmp:
                root=Path(tmp)
                (root/'namespace-registry.tsv').symlink_to(registry)
                (root/'page-index.tsv').write_bytes(b'0\t1\tt\t\t9\t8\tT\tu\twikitext\t0\t1\t0\n')
                (root/physical).write_bytes(b't')
                if physical!=supplied: (root/supplied).symlink_to(root/physical)
                args=argparse.Namespace(builder='writer',verifier='verifier',expander_root=root,
                                        dump=root/supplied,output=root/'edition',report=root/'report',workers=1)
                class ReachedWriter(Exception): pass
                with patch('validate_corpus.subprocess.run',side_effect=ReachedWriter()) as run:
                    if accept:
                        with self.assertRaises(ReachedWriter): validate(args)
                        run.assert_called_once()
                    else:
                        with self.assertRaisesRegex(ValueError,'Dump filename differs'): validate(args)
                        run.assert_not_called()
                self.assertFalse(args.output.exists())

    def test_whole_corpus_uses_the_expanders_selected_namespace_authority(self):
        # Controlled index/writer/verifier, real dated registry. The Rymy row
        # is supplemental according to that registry, NOT a guessed rhymes
        # owner. A buggy writer could even mark it compile-only and omit it.
        source = Path(__file__).with_name('testdata')/'hsb-figure242'/'namespace-registry.tsv'
        pin = '76424f58b5b3428af4b928f92915ecb48009469c8bffc3e335513ba9c8d12d48'
        self.assertEqual(hashlib.sha256(source.read_bytes()).hexdigest(),pin)
        scratch = Path(__file__).resolve().parents[2]/'.tmp'
        scratch.mkdir(exist_ok=True)
        for variant,error in (('declared',None),('rhymes','routing differs'),('compile_only','routing differs'),
                              ('bad_pin','registry mismatch'),('absent','registry'),('late_swap','routing input changed'),
                              ('no_report','namespace coverage'),('invented_site_page','requires pinned site info')):
            with self.subTest(variant=variant), tempfile.TemporaryDirectory(dir=scratch) as tmp:
                root=Path(tmp); registry=root/'namespace-registry.tsv'; index=root/'page-index.tsv'
                if variant!='absent': registry.symlink_to(source.resolve())
                main=variant=='invented_site_page'
                index.write_bytes(b'0\t1\tx\t\t1\t1\tT\tu\twikitext\t'+(b'0' if main else b'106')+b'\t1\t0\n')
                args=argparse.Namespace(builder='builder',verifier='verifier',dump=root/'dump',expander_root=root,
                                        output=root/'published',report=root/'report',workers=1)
                args.dump.write_bytes(b'x')
                st=index.stat()
                identity=dict(device_major=os.major(st.st_dev),device_minor=os.minor(st.st_dev),inode=st.st_ino,size=st.st_size,mtime_ns=st.st_mtime_ns)
                kind = 'language' if main else None if variant=='compile_only' else 'rhymes' if variant=='rhymes' else 'supplemental'
                counter='language_records' if main else kind or 'supplemental'
                measured=f'{counter}={int(kind is not None and not main)}'
                run_log=[]
                def invoke(argv,**opts):
                    run_log.append(argv[0])
                    if argv[0]=='verifier':
                        opts['stdout'].write(f'verified compiled blobs: {measured}\n')
                        if variant=='late_swap':
                            registry.unlink()  # replace only the test-owned link
                            registry.write_bytes(b'not the selected route map')
                        return
                    stage=Path(argv[2])
                    (stage/'languages.tsv').write_text('heading\n')
                    if kind and not main: (stage/(kind+'.wikblb')).write_bytes(b'controlled member')
                    done=int(kind is not None and not main)
                    row=dict(id=0 if main else 106,name='' if main else 'Rymy',kind=kind,input_rows=1,
                             compile_only_rows=int(kind is None),source_unavailable_rows=0,dispatched_rows=done,
                             expanded_pages=done,fallback_pages=0,duplicate_rows=0,alias_pages=0,site_metadata_rows=int(main))
                    coverage=dict(version=1,registry_sha256='0'*64 if variant=='bad_pin' else pin,namespaces=[row])
                    if main: coverage['site_info_sha256']='1'*64
                    if variant!='no_report': (stage/'namespace-coverage.json').write_text(json.dumps(coverage))
                    (stage/'page-coverage.json').write_text(json.dumps(dict(version=1,start_page=0,requested_limit=None,
                        pages_seen=1,index_byte_offset=0,page_index_identity=identity)))
                    opts['stdout'].write(f'pages=1 main_pages={int(main)} {measured}\n')
                with patch('validate_corpus.subprocess.run',side_effect=invoke):
                    if error:
                        with self.assertRaisesRegex(ValueError,error):
                            validate(args)
                        self.assertFalse(args.output.exists())
                        self.assertTrue((root/'.published.building'/'.incomplete').exists())
                        self.assertEqual(run_log,['builder','verifier'] if variant=='late_swap' else ['builder'])
                    else:
                        validate(args)
                        self.assertTrue((args.output/'supplemental.wikblb').is_file())
                        self.assertEqual(run_log,['builder','verifier'])

    def test_selected_compiler_module_manifest_must_cover_its_own_raw_source(self):
        # Retained Upper Sorbian module and its producer row in a controlled
        # raw layout. Encode just the first byte as XML to check one decode.
        data=Path(__file__).with_name('testdata')/'hsb-figure242'
        record=next(r for r in map(json.loads,(data/'manifest.jsonl').read_bytes().splitlines()) if r['page_id']==6459)
        source=(data/record['path']).read_bytes()
        self.assertEqual(hashlib.sha256(source).hexdigest(),'71e384b745c21b694b91f51ea42ba7aa4c4ecc9b2d2f12094bdf92364d7dd414')
        raw=f'&#{source[0]};'.encode()+source[1:]
        original=next(line.split(b'\t')[1:] for line in (data/'page-index.tsv').read_bytes().splitlines()[1:]
                      if line.split(b'\t')[5]==b'6459')
        class ReachedWriter(Exception):pass
        for mode in ('wrong-body','empty','extra','other-revision','legacy-proofless','changed','valid'):
            with self.subTest(mode=mode),tempfile.TemporaryDirectory() as td:
                root=Path(td); dump=root/'dump';manifest=root/'manifest.jsonl'
                dump.write_bytes(raw[:-1]+bytes([raw[-1]^1]) if mode=='wrong-body' else raw)
                row=original[:];row[0]=b'0';row[1]=str(len(raw)).encode();row[11]=b'1'
                (root/'page-index.tsv').write_bytes(b'\t'.join(row)+b'\n')
                claimed=dict(record); rows=[claimed]
                if mode=='empty':rows.clear()
                if mode=='extra':rows.append(dict(claimed,page_id=99999,path='modules/99999.lua'))
                if mode=='other-revision':claimed['revision_id']+=1
                if mode=='legacy-proofless':del claimed['sha256'],claimed['bytes']
                manifest.write_text(''.join(json.dumps(r)+'\n' for r in rows))
                args=argparse.Namespace(builder='writer',verifier='verifier',dump=dump,expander_root=root,
                                        output=root/'edition',report=root/'report',workers=1)
                def at_writer(*_,**options):
                    if mode!='changed':raise ReachedWriter()
                    options['stdout'].write('pages=1 main_pages=0\n')
                    manifest.unlink()
                with patch('validate_corpus.subprocess.run',side_effect=at_writer) as writer:
                    if mode in ('valid','legacy-proofless'):
                        with self.assertRaises(ReachedWriter):validate(args)
                        actual=json.loads((args.report/'status.json').read_bytes())['selected_module_manifest']
                        self.assertEqual(actual,dict(matched_rows=1,declared_digests=int(mode=='valid'),
                            raw_dump_digests_checked=int(mode=='valid'),sha256=hashlib.sha256(manifest.read_bytes()).hexdigest()))
                    else:
                        with self.assertRaisesRegex(ValueError,'(?i)module'):validate(args)
                    self.assertEqual(writer.call_count,int(mode in ('valid','legacy-proofless','changed')))
                    self.assertFalse(args.output.exists())

    def test_matching_literal_module_hash_cannot_authorize_xml_markup_in_its_extent(self):
        from io import BytesIO
        from module_source_audit import verify_module_extent
        for raw,accepted in ((b'return 1\r\n',True),(b'return 1<',False)):
            proof=(len(raw),hashlib.sha256(raw).digest())
            if accepted:
                verify_module_extent(BytesIO(raw),7,0,len(raw),False,proof)
            else:
                with self.assertRaisesRegex(ValueError,'Invalid XML in module source at page ID 7'):
                    verify_module_extent(BytesIO(raw),7,0,len(raw),False,proof)

    def test_physical_module_source_preflight_stays_bound_until_publication(self):
        from module_source_audit import read_module_inventory
        retained=Path(__file__).with_name('testdata')/'it-nero227'
        page=491823
        rows,_=read_module_inventory(retained/'manifest.jsonl')
        rev,title,(n,digest)=rows[page]
        self.assertEqual((rev,title,n,digest.hex()),(2781860,'Modulo:languages',10582,
            '129f57d9c95edf65ba22406abc39875ec815ddde7366597c75c24c52e222058a'))
        source=(retained/'modules'/f'{page}.lua').read_bytes()
        self.assertEqual(hashlib.sha256(source).digest(),digest)
        class ReachedWriter(Exception):pass
        for mode in ('wrong-bytes','truncated','absent','no-manifest','proofless','changed','valid'):
            with self.subTest(mode=mode),tempfile.TemporaryDirectory() as td:
                root=Path(td); mods=root/'modules';mods.mkdir()
                lua=mods/f'{page}.lua'
                if mode!='absent':
                    lua.write_bytes(source[:-1]+bytes([source[-1]^1]) if mode=='wrong-bytes' else
                                    source[:-1] if mode=='truncated' else source)
                claimed=dict(page_id=page,revision_id=rev,title=title,model='Scribunto',path=f'modules/{page}.lua')
                if mode!='proofless':claimed.update(bytes=n,sha256=digest.hex())
                if mode!='no-manifest':(root/'manifest.jsonl').write_text(json.dumps(claimed)+'\n')
                # The authenticated module bytes are real; the one-module index
                # and raw operand are controls. No Lua or compiler is executed.
                encoded=source.replace(b'&',b'&amp;').replace(b'<',b'&lt;').replace(b'>',b'&gt;')
                dump=root/'control.xml';dump.write_bytes(encoded)
                (root/'page-index.tsv').write_text('\t'.join(map(str,[0,len(encoded),title,'',page,rev,'T','C',
                    'Scribunto',828,1,int(b'&' in encoded)]))+'\n')
                args=argparse.Namespace(builder='writer',verifier='verifier',dump=dump,expander_root=root,
                    output=root/'edition',report=root/'report',workers=1,verify_module_files=True)
                def at_writer(*_,**opts):
                    if mode=='changed':
                        opts['stdout'].write('pages=1 main_pages=0\n')
                        lua.write_bytes(source[:-1]+bytes([source[-1]^1]))
                        return
                    raise ReachedWriter()
                with patch('validate_corpus.subprocess.run',side_effect=at_writer) as writer:
                    if mode=='valid':
                        with self.assertRaises(ReachedWriter):validate(args)
                        receipt=json.loads((args.report/'status.json').read_bytes())['selected_module_manifest']
                        self.assertEqual((receipt['source_files_checked'],receipt['source_bytes_checked']),(1,n))
                    else:
                        with self.assertRaisesRegex(ValueError,'(?i)module'):validate(args)
                    self.assertEqual(writer.call_count,int(mode in ('valid','changed')))
                    self.assertFalse(args.output.exists())

    def test_wrong_module_redirect_refused_before_encoding_and_on_change(self):
        # The first redirect is Upper Sorbian p6188/r17210. Exercise the
        # sidecar independently of Lua bytes and of the Writer executable.
        src=b'Modul:utilities/require when needed'; dst=b'Modul:require when needed'
        class ReachedWriter(Exception): pass
        for mode in ('wrong','extra','duplicate','missing','malformed','changed','appeared','valid'):
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as tmp:
                root=Path(tmp); path=root/'module-redirects.tsv'; dump=root/'dump'; dump.write_bytes(b'x')
                redirected=mode!='appeared'
                fields=[b'0',b'1',src,dst if redirected else b'',b'6188',b'17210',b'T',b'U',b'wikitext',b'828',b'1',b'0']
                (root/'page-index.tsv').write_bytes(b'\t'.join(fields)+b'\n')
                (root/'manifest.jsonl').write_bytes(b'')
                row=b'M\t'+src+b'\t'+dst+b'\n'
                if mode not in ('missing','appeared'):
                    path.write_bytes({'wrong':row.replace(dst+b'\n',dst+b'x\n'),'extra':row+b'M\tOther\tTarget\n',
                                      'duplicate':row*2,'malformed':row.replace(b'M\t',b'X\t')}.get(mode,row))
                args=argparse.Namespace(builder='writer',verifier='verifier',dump=dump,expander_root=root,
                    output=root/'edition',report=root/'report',workers=1,verify_module_files=True)
                def writer(*_,**opts):
                    if mode in ('changed','appeared'):
                        path.write_bytes(row+b'M\tX\tY\n');opts['stdout'].write('pages=1 main_pages=0\n')
                        return
                    raise ReachedWriter()
                with patch('validate_corpus.subprocess.run',side_effect=writer) as run:
                    if mode=='valid':
                        with self.assertRaises(ReachedWriter):validate(args)
                        receipt=json.loads((args.report/'status.json').read_bytes())['selected_module_redirects']
                        self.assertEqual(receipt,{'matched_rows':1,'sha256':hashlib.sha256(row).hexdigest()})
                    else:
                        with self.assertRaisesRegex(ValueError,'module redirect'):validate(args)
                    self.assertEqual(run.call_count,int(mode in ('valid','changed','appeared')))
                    self.assertFalse(args.output.exists())

    def test_upper_sorbian_stream_index_requires_its_three_module_redirect_edges(self):
        from module_source_audit import ModuleRedirects
        from page_index_audit import selected_index_census
        root=Path(__file__).with_name('testdata')/'hsb-figure242'
        index=root/'page-index.tsv'
        # A supplied test map, not an original compiler sidecar. Map order is
        # immaterial; the digest is of the actual compared bytes in that order.
        rows=['M\tModul:R:de:Duden\tModul:Ž:de:Duden',
              'M\tModul:form of/data2\tModul:form of/data/2',
              'M\tModul:utilities/require when needed\tModul:require when needed']
        with tempfile.TemporaryDirectory() as tmp:
            path=Path(tmp)/'map'
            for changed in (False,True):
                supplied=rows.copy()
                if changed:supplied[0]=supplied[0].replace('Ž:', 'Z:')
                raw='\n'.join(supplied).encode()
                path.write_bytes(raw)
                audit=ModuleRedirects(path,file_binding(path))
                if changed:
                    with self.assertRaisesRegex(ValueError,'module redirect differs'):
                        selected_index_census(index,module_redirects=audit)
                else:
                    result=selected_index_census(index,module_redirects=audit)
                    self.assertEqual(result['page_index_sha256'],'bd4d46438ae01d1d97392d0b4026f66b0a735bca2f5fbdaed3720c87ad9ab0ce')
                    self.assertEqual(result['module_redirects'],dict(matched_rows=3,sha256=hashlib.sha256(raw).hexdigest()))

    def test_matching_but_unproducible_module_titles_do_not_qualify_a_redirect_map(self):
        from module_source_audit import ModuleRedirects
        from page_index_audit import selected_index_census
        from verify_wikimedia import select_pages
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp); index=root/'page-index.tsv'; path=root/'module-redirects.tsv'
            for field in (2,3,6,7,8):
                row=b'0\t0\tModul:A\tModul:B\t6188\t17210\tT\tU\twikitext\t828\t1\t0'.split(b'\t')
                row[field]+=b'\rX'
                index.write_bytes(b'\t'.join(row)+b'\n')
                path.write_bytes(b'M\t'+row[2]+b'\t'+row[3]+b'\n')
                with self.subTest(field=field):
                    with self.assertRaisesRegex(ValueError,'Carriage return in index'):
                        selected_index_census(index,module_redirects=ModuleRedirects(path,file_binding(path)))
                    with self.assertRaisesRegex(ValueError,'Carriage return in index'):
                        select_pages(index,0,0,[])

    def test_module_redirects_escape_literal_backslashes_and_do_not_follow_targets(self):
        from module_source_audit import ModuleRedirects
        from page_index_audit import selected_index_census
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp); path=root/'module-redirects.tsv'; index=root/'page-index.tsv'
            # A cycle, a cross-namespace destination, and a literal backslash-t
            # are source facts, not requests for preflight to resolve aliases.
            edges=[(b'Module:A',b'Module:B'),(b'Module:B',b'Module:A'),(br'Module:C\t',br'Template:P\ath')]
            index.write_bytes(b''.join(b'\t'.join([b'0',b'0',src,dst,str(i).encode(),str(i+100).encode(),
                b'T',b'U',b'wikitext',b'828',b'0',b'0'])+b'\n' for i,(src,dst) in enumerate(edges,1)))
            raw=b''.join(b'M\t'+s.replace(b'\\',b'\\\\')+b'\t'+t.replace(b'\\',b'\\\\')+b'\n' for s,t in edges)
            path.write_bytes(raw)
            seen=selected_index_census(index,module_redirects=ModuleRedirects(path,file_binding(path)))
            self.assertEqual(seen['module_redirects']['matched_rows'],3)
            path.write_bytes(raw.replace(br'C\\t',br'C\t'))
            with self.assertRaisesRegex(ValueError,'module redirect differs'):
                selected_index_census(index,module_redirects=ModuleRedirects(path,file_binding(path)))

    def test_compressed_template_and_module_inputs_join_one_upper_sorbian_census(self):
        from module_source_audit import read_module_inventory
        from page_index_audit import selected_index_census
        from template_source_audit import TemplateInputs
        root=Path(__file__).with_name('testdata')/'hsb-figure242'
        pending,sha=read_module_inventory(root/'manifest.jsonl')
        self.assertEqual(sha,'6a965cb71cfeb643488f4e35af830d689160848cb0e0659cc2542a77ce5c8cba')
        with TemplateInputs(root).open() as templates:
            seen=selected_index_census(root/'page-index.tsv',templates=templates,modules=pending)
        self.assertEqual(seen['input_pages'],7016)
        self.assertEqual(seen['template_source']['rows'],760)
        self.assertEqual(seen['module_source'],dict(matched_rows=1212,declared_digests=1212,raw_dump_digests_checked=0))

    def test_truncated_page_selection_does_not_override_the_selected_stream_completion(self):
        # All rows, offsets and the final empty footer are legal. The
        # extractor's own page total can still contradict the shorter index.
        prefix=b'# dict-page-index-v3\tmultistream-zstd\n'
        row=b'0\t70\t7\tWord\t\t18\t90\tT\tU\twikitext\t0\t1\t0\n'
        table=b'# dict-dump-streams-v1\n0\t3\t4\n1\t7\t5\n'
        current=dict(schema='wikidict.extraction-completion.v1',version=1,
                     expected_stream_count=2,consumed_stream_count=2,pages=1)
        class ReachedWriter(Exception):pass
        for mode in ('truncated','partial','footer-missing','boolean','duplicate','changed','appeared','valid','legacy'):
            with self.subTest(mode=mode),tempfile.TemporaryDirectory() as td:
                root=Path(td);dump=root/'dump';dump.write_bytes(bytes(12))
                (root/'page-index.tsv').write_bytes(prefix+row);(root/'dump-streams.tsv').write_bytes(table)
                proof=root/'extraction-completion.json'
                value=dict(current)
                if mode=='truncated':value['pages']=2
                if mode=='partial':value['consumed_stream_count']=1
                if mode=='footer-missing':value.update(expected_stream_count=1,consumed_stream_count=1)
                if mode=='boolean':value['pages']=True
                raw=json.dumps(value).encode()
                if mode=='duplicate':raw=raw.replace(b'"pages": 1',b'"pages": 2, "pages": 1')
                if mode not in ('legacy','appeared'):proof.write_bytes(raw)
                args=argparse.Namespace(builder='writer',verifier='verifier',dump=dump,expander_root=root,
                                        output=root/'edition',report=root/'report',workers=1)
                def writer(*argv,**options):
                    if mode in ('changed','appeared'):
                        proof.write_bytes(json.dumps(dict(current,pages=2)).encode())
                        options['stdout'].write('pages=1 main_pages=1\n')
                    else:raise ReachedWriter()
                with patch('validate_corpus.subprocess.run',side_effect=writer) as run:
                    if mode in ('valid','legacy'):
                        with self.assertRaises(ReachedWriter):validate(args)
                        state=json.loads((args.report/'status.json').read_bytes())
                        if mode=='valid':
                            self.assertEqual(state['selected_stream_completion'],dict(streams=2,pages=1,sha256=hashlib.sha256(raw).hexdigest()))
                        else:self.assertNotIn('selected_stream_completion',state)
                        run.assert_called_once()
                    else:
                        with self.assertRaisesRegex(ValueError,'stream completion'):validate(args)
                        self.assertEqual(run.call_count,int(mode in ('changed','appeared')))
                    self.assertFalse(args.output.exists())

    def test_compressed_source_members_cannot_overlap_skip_or_leave_a_footer_unaccounted(self):
        # Genuine v3 Italian selected row, including stream 144, and the
        # same ordinal layout under v2. Table bytes and dump are controlled.
        # Stop before any codec runs; no dictionary/manifest is manufactured.
        row=(Path(__file__).with_name('testdata')/'it-wo275/index-row.tsv').read_bytes()
        self.assertEqual(hashlib.sha256(row).hexdigest(),'484c2265634ce38e5d74ccff9bc233701f2980b0d8ba00f38cb3074d94394bdc')
        selected=int(row.split(b'\t',1)[0])
        self.assertEqual(selected,144)
        class ReachedWriter(Exception): pass
        for fmt in (b'v2\tmultistream-bz2',b'v3\tmultistream-zstd'):
            for mode in ('duplicate','overlap','gap','reversed','short-footer','valid'):
                with self.subTest(fmt=fmt,mode=mode), tempfile.TemporaryDirectory() as td:
                    root=Path(td); dump=root/'dump'; count=selected+2  # footer has no page rows
                    spans=[(7+4*i,4) for i in range(count)]
                    if mode=='duplicate': spans[selected]=spans[selected-1]
                    if mode=='overlap': spans[selected]=(spans[selected][0]-1,5)
                    if mode=='gap': spans[selected]=(spans[selected][0]+1,3)
                    if mode=='reversed': spans[1],spans[2]=spans[2],spans[1]
                    if mode=='short-footer': spans[-1]=(spans[-1][0],3)
                    dump.write_bytes(bytes(7+4*count))
                    (root/'dump-streams.tsv').write_text('# dict-dump-streams-v1\n'+''.join(
                        f'{i}\t{start}\t{length}\n' for i,(start,length) in enumerate(spans)))
                    (root/'page-index.tsv').write_bytes(b'# dict-page-index-'+fmt+b'\n'+row+b'\n')
                    args=argparse.Namespace(builder='writer',verifier='verifier',expander_root=root,dump=dump,
                                            output=root/'edition',report=root/'report',workers=1)
                    with patch('validate_corpus.subprocess.run',side_effect=ReachedWriter) as writer:
                        if mode=='valid':
                            with self.assertRaises(ReachedWriter): validate(args)
                            writer.assert_called_once()
                            table=json.loads((args.report/'status.json').read_bytes())['selected_stream_table']
                            self.assertEqual((table['streams'],table['highest_selected_id']),(count,selected))
                        else:
                            with self.assertRaisesRegex(ValueError,'stream table'): validate(args)
                            writer.assert_not_called()
                            self.assertFalse(args.output.exists())

    def test_compressed_text_spans_are_disjoint_per_member_and_fit_the_writer(self):
        from page_index_audit import selected_index_census, producer_census
        data = Path(__file__).with_name('testdata')
        for path, pin, expected in [
            ('hsb-figure242/page-index.tsv','bd4d46438ae01d1d97392d0b4026f66b0a735bca2f5fbdaed3720c87ad9ab0ce',
             (7006,109,1132920,26729754)),
            ('ru-current5573/source-anchor-page-index.tsv','697587d8f5c84d854e14fdb599741daf5c01b2b7e900adeda2ecf106effc5a3c',
             (80,21,263776,51758)),
        ]:
            result = selected_index_census(data/path)
            self.assertEqual(result['page_index_sha256'],pin)
            facts = result['compressed_text_ranges']
            self.assertEqual((facts['nonempty_rows'],facts['members_with_text'],facts['largest_end'],facts['text_bytes']),expected)
        # Use the original Russian rows with their original lengths, titles and
        # revisions. Only change stream coordinates in a private index. This
        # does not create or open a dictionary or decompress a frame.
        rows = (data/'ru-current5573/source-anchor-page-index.tsv').read_bytes().splitlines()
        a,b,c = [line.split(b'\t') for line in rows[1:4]]
        self.assertEqual([r[3].decode() for r in (a,b,c)],['あ','い','う'])
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp)/'page-index.tsv'
            def inspect(layout, fmt):
                content = [fmt, *(b'\t'.join([str(sid).encode(),str(offset).encode(),*r[2:]])
                                  for r,(sid,offset) in zip((a,b,c),layout,strict=True))]
                raw = b'\n'.join(content)+b'\n'
                path.write_bytes(raw)
                evidence = dict(page_index_sha256=hashlib.sha256(raw).hexdigest(),
                                pages_seen=3,page_index_identity=dict(size=len(raw)))
                return (lambda:selected_index_census(path), lambda:producer_census(path,evidence))
            limit = 128 * 1024 * 1024
            for fmt in (rows[0],b'# dict-page-index-v2\tmultistream-bz2'):
                # Out of order and adjacent, or identical offset in a distinct member.
                for layout in [[(0,1000),(0,560),(1,560)],[(0,limit-400),(1,10),(0,0)]]:
                    for census in inspect(layout,fmt):
                        self.assertEqual(census()['compressed_text_ranges']['nonempty_rows'],3)
                for layout,reason in [
                    ([(0,1000),(1,0),(0,1399)],'overlapping'),
                    ([(0,1000),(0,2000),(0,900)],'overlapping'),
                    ([(0,1000),(1,0),(0,1000)],'overlapping'),
                    ([(0,limit-399),(1,0),(0,0)],'decoded member limit'),
                ]:
                    for census in inspect(layout,fmt):
                        with self.subTest(fmt=fmt,layout=layout), self.assertRaisesRegex(ValueError,reason):
                            census()

    def test_overlapping_source_text_stops_the_selected_edition_before_the_encoder(self):
        data = Path(__file__).with_name('testdata')/'ru-current5573/source-anchor-page-index.tsv'
        head,a,b,*_ = data.read_bytes().splitlines()
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            args = argparse.Namespace(builder='unused',verifier='unused',dump=root/'dump',expander_root=root,
                                      output=root/'edition',report=root/'report',workers=1)
            args.dump.write_bytes(b'unread')
            # Preserve both distinct page/revision IDs and lengths; change
            # only the second page's address to that of the first.
            address = a.split(b'\t',2)[:2]
            (root/'page-index.tsv').write_bytes(b'\n'.join([head,a,b'\t'.join([*address,b.split(b'\t',2)[2]])])+b'\n')
            with patch('validate_corpus.subprocess.run',side_effect=AssertionError('encoder reached')) as run:
                with self.assertRaisesRegex(ValueError,'overlapping text ranges'):
                    validate(args)
                run.assert_not_called()
            self.assertEqual(json.loads((args.report/'status.json').read_text())['state'],'failed')
            self.assertFalse(args.output.exists())

    def test_selected_zstd_ranges_fit_the_actual_frames_including_pageless_footer(self):
        try:
            from compression import zstd
        except ImportError:
            self.skipTest('Selected Zstandard input requires Python compression.zstd')
        # This is a retained Indonesian source *frame*, not a complete XML
        # edition. A controlled table exercises the native selected-input route.
        source = Path(__file__).with_name('testdata')/'id-frequency-201342/original.wikitext.zst'
        frame = source.read_bytes()
        self.assertEqual(hashlib.sha256(frame).hexdigest(),'87bc2e9bedbda661bb6687c9509297e92fac1e3b82ed65ea70998211f51fb2ae')
        size = 950709
        footer = zstd.compress(b'')
        head = b'# dict-page-index-v3\tmultistream-zstd\n'
        class AtEncoder(Exception): pass
        for mode in ('past_end','empty_past_end','wrong_member','truncated','two_in_one','bad_footer',
                     'unknown_size','skippable','over_limit','needs_dictionary','payload_checksum','unselected_checksum',
                     'wrong_index','raw_index','ok','empty_at_end'):
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                offset,count = (size-1,1)
                sid = 0
                parts = [frame,footer]
                if mode=='past_end': offset=size
                if mode=='empty_past_end': offset,count=size+1,0
                if mode=='wrong_member': sid,offset=1,0
                if mode=='empty_at_end': offset,count=size,0
                if mode=='truncated': parts[0]=frame[:-1]
                if mode=='two_in_one': parts=[frame+footer]
                if mode=='bad_footer': parts[1]=b'not a zstd frame'
                if mode=='unknown_size': parts[1]=zstd.compress(b'footer',options={zstd.CompressionParameter.content_size_flag:0})
                if mode in ('payload_checksum','unselected_checksum'):
                    # Same original blocks and declared size. Damage only the
                    # retained frame's checksum; a header/size check still passes.
                    self.assertTrue(frame[4] & 4)
                    changed=frame[:-1]+bytes([frame[-1]^1])
                    self.assertEqual(zstd.get_frame_size(changed),len(frame))
                    parts[0 if mode=='payload_checksum' else 1]=changed
                # Empty final block with either a declared 128MiB+1 output or
                # a nonzero dictionary ID; no giant allocation/encoder needed.
                if mode=='over_limit': parts[1]=bytes.fromhex('28b52ffda001000008010000')
                if mode=='needs_dictionary': parts[1]=bytes.fromhex('28b52ffd210100010000')
                if mode=='skippable': parts[1]=bytes.fromhex('502a4d1800000000')
                prefix = b'lead'
                path = root/'source'
                path.write_bytes(prefix+b''.join(parts))
                at = len(prefix)
                rows = ['# dict-dump-streams-v1']
                for i,part in enumerate(parts):
                    rows.append(f'{i}\t{at}\t{len(part)}')
                    at += len(part)
                (root/'dump-streams.tsv').write_text('\n'.join(rows)+'\n')
                page = f'{offset}\t{count}\tEntry\t\t12\t37\tT\tU\twikitext\t0\t1\t0\n'.encode()
                (root/'page-index.tsv').write_bytes(page if mode=='raw_index' else
                    (head if mode!='wrong_index' else b'# dict-page-index-v2\tmultistream-bz2\n')+f'{sid}\t'.encode()+page)
                args = argparse.Namespace(builder='unused',verifier='unused',dump=path,expander_root=root,
                    output=root/'edition',report=root/'report',workers=1, verify_zstd_frames=True)
                with patch('validate_corpus.subprocess.run',side_effect=AtEncoder) as spawn:
                    if mode in ('ok','empty_at_end'):
                        with self.assertRaises(AtEncoder):validate(args)
                        obs=json.loads((args.report/'status.json').read_bytes())['selected_stream_table']['zstd_frames']
                        self.assertEqual(obs,dict(start=len(prefix),compressed_bytes=len(frame)+len(footer),
                            declared_bytes=size,decoded_bytes=size,sha256=hashlib.sha256(frame+footer).hexdigest()))
                    else:
                        with self.assertRaisesRegex(ValueError,'Zstd'): validate(args)
                        spawn.assert_not_called()
                self.assertFalse(args.output.exists())

    def test_staged_offset_index_must_address_the_measured_frames_including_the_footer(self):
        try:
            from compression import zstd
        except ImportError:
            self.skipTest('Selected Zstandard input requires Python compression.zstd')
        # The selected member is real; table and marker below are controlled.
        frame = (Path(__file__).with_name('testdata')/'id-frequency-201342/original.wikitext.zst').read_bytes()
        self.assertEqual(hashlib.sha256(frame).hexdigest(),'87bc2e9bedbda661bb6687c9509297e92fac1e3b82ed65ea70998211f51fb2ae')
        footer = zstd.compress(b'</mediawiki>')
        edge = len(frame)
        expected = f'0:1:member0\n{edge}:2:member1\n'.encode()
        for mode in ('matched','misaddressed','wrong_ordinal','omitted_footer','extra_row','damaged','junk',
                     'wrong_pin','wrong_size','missing_pin','changed_during_writer','appeared_during_writer'):
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as td:
                root=Path(td); dump=root/'pages.xml.zst'; index=root/'pages-index.txt.bz2'
                dump.write_bytes(frame+footer)
                (root/'dump-streams.tsv').write_text(f'# dict-dump-streams-v1\n0\t0\t{edge}\n1\t{edge}\t{len(footer)}\n')
                (root/'page-index.tsv').write_bytes(b'# dict-page-index-v3\tmultistream-zstd\n0\t0\t1\tEntry\t\t7\t81\tT\tU\twikitext\t0\t1\t0\n')
                offsets={'misaddressed':expected.replace(str(edge).encode(),str(edge+1).encode()),
                         'wrong_ordinal':expected.replace(b'member1',b'member0'),
                         'omitted_footer':expected.splitlines(keepends=True)[0],
                         'extra_row':expected+b'0:3:member2\n'}.get(mode,expected)
                packed=bz2.compress(offsets,compresslevel=1)
                if mode=='damaged': packed=packed[:-1]
                if mode=='junk': packed+=b'x'
                if mode!='appeared_during_writer': index.write_bytes(packed)
                from build_wiktionaries import DUMP_STAGING_VERSION
                claimed=dict(version=DUMP_STAGING_VERSION,dump_codec='zstd',dump_stream_kind='multistream-zstd',
                    input_sha256='a'*64,source_pages=1,dump_size=dump.stat().st_size,
                    dump_sha256=hashlib.sha256(frame+footer).hexdigest(),
                    index_size=len(packed)+(mode=='wrong_size'),
                    index_sha256='b'*64 if mode=='wrong_pin' else hashlib.sha256(packed).hexdigest())
                if mode=='missing_pin':del claimed['index_sha256']
                (root/'.complete.json').write_text(json.dumps(claimed))
                args=argparse.Namespace(builder='writer',verifier='unused',dump=dump,expander_root=root,
                    output=root/'edition',report=root/'report',workers=1,verify_zstd_frames=True)
                class AtWriter(Exception): pass
                def writer(argv,**kw):
                    if mode=='matched':raise AtWriter
                    if mode.endswith('during_writer'):
                        index.write_bytes(packed+b'!')
                        kw['stdout'].write('pages=1 main_pages=1\n')
                    else:self.fail('incorrect offset index admitted to writer')
                with patch('validate_corpus.subprocess.run',side_effect=writer) as spawn:
                    if mode=='matched':
                        with self.assertRaises(AtWriter):validate(args)
                        proof=json.loads((args.report/'status.json').read_text())['selected_staging_dump']['offset_index']
                        self.assertEqual(proof,dict(bytes=len(packed),sha256=claimed['index_sha256'],matched_stream_offsets=2))
                    else:
                        with self.assertRaisesRegex(ValueError,'offset index'):validate(args)
                        self.assertEqual(spawn.call_count,int(mode.endswith('during_writer')))
                self.assertFalse(args.output.exists())

    def test_physical_zstd_preflight_binds_declared_staged_dump_hash_and_source_count(self):
        try:
            from compression import zstd
        except ImportError:
            self.skipTest('Selected Zstandard input requires Python compression.zstd')
        from build_wiktionaries import DUMP_STAGING_VERSION
        # Small controlled source and Writer stage marker, not an edition result.
        frame=zstd.compress(b'two')
        class AtWriter(Exception): pass
        for mode in ('matched','absent','wrong_dump','wrong_size','dropped_page','bool_pages','wrong_codec',
                     'wrong_version','bad_identity','duplicate','prefixed','appears','changes'):
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as td:
                root=Path(td); dump=root/'pages.xml.zst'; marker=root/'.complete.json'
                prefix=b'lead' if mode=='prefixed' else b''
                dump.write_bytes(prefix+frame)
                (root/'page-index.tsv').write_bytes(b'# dict-page-index-v3\tmultistream-zstd\n0\t0\t3\tEntry\t\t7\t81\tT\tU\twikitext\t0\t1\t0\n')
                (root/'dump-streams.tsv').write_text(f'# dict-dump-streams-v1\n0\t{len(prefix)}\t{len(frame)}\n')
                # Only dump/page claims are being compared, not the offset
                # file, original archive fingerprint or a completed edition.
                claimed = dict(version=DUMP_STAGING_VERSION,dump_codec='zstd',dump_stream_kind='multistream-zstd',
                    input_sha256='a'*64,source_pages=1,dump_size=dump.stat().st_size,
                    dump_sha256=hashlib.sha256(prefix+frame).hexdigest(),index_size=123,index_sha256='b'*64)
                changes={'wrong_dump':dict(dump_sha256=hashlib.sha256(zstd.compress(b'one')).hexdigest()),
                         'wrong_size':dict(dump_size=len(frame)+1),'dropped_page':dict(source_pages=2),
                         'bool_pages':dict(source_pages=True),'wrong_codec':dict(dump_codec='bz2'),
                         'wrong_version':dict(version='old'),'bad_identity':dict(input_sha256='')}
                raw=json.dumps({**claimed,**changes.get(mode,{})}).encode()
                if mode=='duplicate': raw=b'{"source_pages":9,'+raw[1:]
                if mode not in ('absent','appears'):marker.write_bytes(raw)
                args=argparse.Namespace(builder='unused',verifier='unused',expander_root=root,dump=dump,
                    output=root/'edition',report=root/'report',workers=1,verify_zstd_frames=True)
                def called(argv,**kw):
                    if mode in ('appears','changes'):
                        marker.write_bytes(raw+b' ')
                        kw['stdout'].write('pages=1 main_pages=1\n')
                    else:raise AtWriter
                with patch('validate_corpus.subprocess.run',side_effect=called) as spawn:
                    if mode in ('matched','absent'):
                        with self.assertRaises(AtWriter):validate(args)
                        status=json.loads((args.report/'status.json').read_bytes())
                        if mode=='absent':self.assertNotIn('selected_staging_dump',status)
                        else:self.assertEqual(status['selected_staging_dump'],dict(marker_sha256=hashlib.sha256(raw).hexdigest(),
                             recorded_input_sha256='a'*64,source_pages=1,dump_sha256=claimed['dump_sha256']))
                    else:
                        with self.assertRaisesRegex(ValueError,'staging'): validate(args)
                        self.assertEqual(spawn.call_count, int(mode in ('appears','changes')))
                    self.assertFalse(args.output.exists())

    def test_streamed_pages_require_their_selected_physical_stream_table_through_verification(self):
        from page_index_audit import selected_index_census
        from validate_corpus import index_identity
        data=Path(__file__).with_name('testdata')/'ru-current5573/source-anchor-page-index.tsv'
        # The 80 authentic Russian index rows are non-contiguous in stream-ID
        # order. Max ID, not the number of distinct IDs, bounds the table.
        self.assertEqual(hashlib.sha256(data.read_bytes()).hexdigest(),'697587d8f5c84d854e14fdb599741daf5c01b2b7e900adeda2ecf106effc5a3c')
        self.assertEqual(selected_index_census(data)['highest_stream_id'],13133)
        class AtWriter(Exception): pass
        header=b'# dict-dump-streams-v1\n'
        valid=header+b'0\t2\t7\n1\t9\t4\n'
        for fmt in (b'v2\tmultistream-bz2',b'v3\tmultistream-zstd'):
            for variant,contents in [('absent',None),('short',header+b'0\t2\t7\n'),
                    ('duplicate_id',valid.replace(b'1\t9',b'0\t9')),('past_end',valid.replace(b'9\t4',b'9\t5')),
                    ('zero',valid.replace(b'9\t4',b'9\t0')),('changed',valid),('after_verify',valid),('current',valid)]:
                with self.subTest(fmt=fmt,variant=variant), tempfile.TemporaryDirectory() as td:
                    root=Path(td);dump=root/'dump';dump.write_bytes(b'x'*13)
                    # Logical page coordinates can exceed the physical file size.
                    (root/'page-index.tsv').write_bytes(b'# dict-page-index-'+fmt+b'\n1\t13000\t600\tEntry\t\t10\t99\tT\tU\twikitext\t0\t1\t0\n')
                    table=root/'dump-streams.tsv'
                    if contents is not None:table.write_bytes(contents)
                    args=argparse.Namespace(builder='writer',verifier='verifier',expander_root=root,dump=dump,
                                            output=root/'edition',report=root/'report',workers=1)
                    def invoke(argv,**opts):
                        if variant=='after_verify':
                            if argv[0]=='writer':
                                stage=Path(argv[2])
                                (stage/'languages.tsv').write_text('heading\n')
                                (stage/'page-coverage.json').write_text(json.dumps(dict(version=1,start_page=0,
                                    requested_limit=None,pages_seen=1,index_byte_offset=0,
                                    page_index_identity=index_identity((root/'page-index.tsv').stat()))))
                                opts['stdout'].write('pages=1 main_pages=1\n')
                            else:
                                self.assertEqual(argv[0],'verifier')
                                table.write_bytes(valid.replace(b'2\t7',b'1\t8'))
                        elif variant=='changed':
                            table.write_bytes(valid.replace(b'2\t7',b'1\t8'))
                            opts['stdout'].write('pages=1 main_pages=1\n')
                        else:raise AtWriter()
                    with patch('validate_corpus.subprocess.run',side_effect=invoke) as spawn:
                        if variant=='current':
                            with self.assertRaises(AtWriter):validate(args)
                            state=json.loads((args.report/'status.json').read_bytes())['selected_stream_table']
                            self.assertEqual(state,dict(streams=2,highest_selected_id=1,sha256=hashlib.sha256(valid).hexdigest()))
                            spawn.assert_called_once()
                        else:
                            with self.assertRaisesRegex(ValueError,'stream table'):validate(args)
                            self.assertEqual(spawn.call_count,{'changed':1,'after_verify':2}.get(variant,0))
                        self.assertFalse(args.output.exists())

    def test_revision_extent_agreement_precedes_encoding_for_multistream_inputs(self):
        from page_index_audit import selected_index_census
        source=Path(__file__).with_name('testdata')/'ru-current5573/source-anchor-page-index.tsv'
        raw=source.read_bytes()
        self.assertEqual(hashlib.sha256(raw).hexdigest(),'697587d8f5c84d854e14fdb599741daf5c01b2b7e900adeda2ecf106effc5a3c')
        # 66 literal rows have exact sizes; 14 XML-escaped rows need not.
        # This is the retained Russian input slice, not an edition verification.
        self.assertEqual(selected_index_census(source)['input_pages'],80)
        rows=raw.splitlines()
        self.assertEqual(sum(r.split(b'\t')[12]==b'0' for r in rows[1:]),66)
        bad=rows[-1].split(b'\t')
        self.assertEqual((bad[3].decode(),bad[2],bad[12],bad[-1]),('ー',b'414',b'0',b'414'))
        scratch=Path(__file__).resolve().parents[2]/'.tmp'
        scratch.mkdir(exist_ok=True)
        for format_header in (rows[0], b'# dict-page-index-v2\tmultistream-bz2'):
            for claimed in (b'413',b'415',b'0'):
                with self.subTest(header=format_header,claimed=claimed), tempfile.TemporaryDirectory(dir=scratch) as tmp:
                    root=Path(tmp); dump=root/'dump'; dump.write_bytes(b'not opened')
                    (root/'page-index.tsv').write_bytes(b'\n'.join([format_header,*rows[1:-1],
                        b'\t'.join([*bad[:-1],claimed])])+b'\n')
                    args=argparse.Namespace(builder='builder',verifier='verifier',dump=dump,expander_root=root,
                                            output=root/'edition',report=root/'report',workers=1)
                    with patch('validate_corpus.subprocess.run',side_effect=AssertionError('encoder reached')) as spawn:
                        with self.assertRaisesRegex(ValueError,'revision size.*ordinal 79'):validate(args)
                        spawn.assert_not_called()
                    self.assertFalse(args.output.exists())

    def test_impossible_escaped_revision_size_is_rejected_before_encoding(self):
        from page_index_audit import selected_index_census
        source = Path(__file__).with_name('testdata')/'ru-current5573/source-anchor-page-index.tsv'
        raw = source.read_bytes()
        self.assertEqual(hashlib.sha256(raw).hexdigest(), '697587d8f5c84d854e14fdb599741daf5c01b2b7e900adeda2ecf106effc5a3c')
        row = next(r.split(b'\t') for r in raw.splitlines() if b'\t'+'か'.encode()+b'\t' in r)
        self.assertEqual((row[2], row[12], row[-1]), (b'2185', b'1', b'2175'))
        # Offset and length refer to XML *inside* a multistream member, not
        # bytes on disk. In all three layouts the same proof cannot grow in XML decoding.
        for header in (b'', b'# dict-page-index-v2\tmultistream-bz2\n', raw.splitlines(keepends=True)[0]):
            fields = row if header else row[1:]
            with self.subTest(header=header), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                index, dump = root/'page-index.tsv', root/'dump'
                with dump.open('wb') as f:
                    f.truncate(1 if header else int(row[1])+int(row[2]))
                def claim(size):
                    index.write_bytes(header + b'\t'.join([*fields[:-1], size]) + b'\n')
                claim(row[-1])
                self.assertEqual(selected_index_census(index, dump_size=dump.stat().st_size)['input_pages'], 1)
                for size in (b'2186', b'18446744073709551615'):
                    with self.subTest(size=size), tempfile.TemporaryDirectory(dir=root) as run:
                        claim(size)
                        args = argparse.Namespace(builder='builder', verifier='verifier', dump=dump,
                            expander_root=root, output=Path(run)/'edition', report=Path(run)/'report', workers=1)
                        with patch('validate_corpus.subprocess.run', side_effect=AssertionError('encoder reached')) as spawn:
                            with self.assertRaisesRegex(ValueError, 'revision size.*ordinal 0'):
                                validate(args)
                            spawn.assert_not_called()
                        self.assertFalse(args.output.exists())

    def test_empty_source_is_not_absent_and_nonempty_extent_cannot_be_withheld_before_encoding(self):
        from page_index_audit import selected_index_census
        original=Path(__file__).with_name('testdata')/'gv-regional-proper-nouns/dated-page-index.tsv'
        raw=original.read_bytes()
        self.assertEqual(hashlib.sha256(raw).hexdigest(),'fe90eb7d04e2d2f2f0caaead9c595ccf5e56eb74915ba43de3dfd2d6a6d4a540')
        stored,empty=(next(line.split(b'\t') for line in raw.splitlines() if line.split(b'\t')[4]==pid)
                      for pid in (b'1632',b'2218'))
        self.assertEqual((stored[1],stored[-2:],empty[1],empty[-2:]),(b'172',[b'1',b'1'],b'0',[b'1',b'0']))
        for header in (b'',b'# dict-page-index-v2\tmultistream-bz2\n',b'# dict-page-index-v3\tmultistream-zstd\n'):
            with self.subTest(header=header), tempfile.TemporaryDirectory() as tmp:
                root=Path(tmp); index=root/'page-index.tsv'; dump=root/'dump'
                with dump.open('wb') as f:f.seek(int(stored[0]));f.write(b'&amp;'+b'x'*(int(stored[1])-5))
                def write(rows):
                    index.write_bytes(header+b''.join((b'0\t' if header else b'')+b'\t'.join(r)+b'\n' for r in rows))
                for tag,expected in [(b'1',{}),(b'0',{'8':1})]:
                    write([stored,[*empty[:-2],tag,b'0']])
                    self.assertEqual(selected_index_census(index)['rows_without_source'],expected)
                args=argparse.Namespace(builder='builder',verifier='verifier',dump=dump,expander_root=root,
                                        output=root/'edition',report=root/'report',workers=1)
                variants=([[*stored[:-2],b'0',b'0'],empty],
                          [stored,[*empty[:-2],b'1',b'1']], [stored,[*empty[:-2],b'0',b'1']])
                for n,rows in enumerate(variants):
                    args.output=root/f'edition-{n}';args.report=root/f'report-{n}'  # retain each failed candidate
                    write(rows)
                    with patch('validate_corpus.subprocess.run',side_effect=AssertionError('encoder reached')) as spawn:
                        with self.assertRaisesRegex(ValueError,'source flags.*extent'):validate(args)
                        spawn.assert_not_called()
                    self.assertFalse(args.output.exists())

    def test_raw_xml_decode_bit_matches_bytes_inside_the_selected_extent(self):
        from page_index_audit import selected_index_census
        title='Template:Test'
        with tempfile.TemporaryDirectory() as td:
            root=Path(td); index=root/'page-index.tsv'; dump=root/'dump'
            # The ampersand outside the first extent must not count. The one
            # inside the second extent follows more than one read buffer.
            text=b'plain&'+b'x'*131072+b'&amp;'
            dump.write_bytes(text)
            for first,second,wrong in [(0,1,None),(1,1,0),(0,0,1)]:
                index.write_text(f'0\t5\tA\t\t1\t10\tdate\tuser\twikitext\t0\t1\t{first}\n'
                    f'6\t{len(text)-6}\t{title}\t\t2\t11\tdate\tuser\twikitext\t10\t1\t{second}\n')
                if wrong is None:
                    with dump.open('rb') as f:
                        seen=selected_index_census(index,dump_size=len(text),raw_dump=f)
                    self.assertEqual((seen['raw_source_extents_checked'],seen['raw_escaped_extents_checked']),(2,1))
                    raw=index.read_bytes()
                else:
                    args=argparse.Namespace(builder='builder',verifier='verifier',dump=dump,expander_root=root,
                        output=root/f'edition-{wrong}',report=root/f'report-{wrong}',workers=1)
                    with patch('validate_corpus.subprocess.run',side_effect=AssertionError('encoder reached')) as start:
                        with self.assertRaisesRegex(ValueError,f'decode flag.*ordinal {wrong}'):validate(args)
                        start.assert_not_called()
                    self.assertFalse(args.output.exists())
            # Stream-relative offsets do not point at these physical bytes.
            for header in [b'v2\tmultistream-bz2',b'v3\tmultistream-zstd']:
                index.write_bytes(b'# dict-page-index-'+header+b'\n'+b''.join(b'0\t'+r for r in raw.splitlines(keepends=True)))
                with dump.open('rb') as f:
                    self.assertNotIn('raw_source_extents_checked',selected_index_census(index,dump_size=len(text),raw_dump=f))
                    self.assertEqual(f.tell(),0)

    def test_partial_raw_preflight_checks_entire_xml_text_even_without_a_size_proof(self):
        from page_index_audit import selected_index_census
        from io import BytesIO
        with tempfile.TemporaryDirectory() as td:
            index=Path(td)/'page-index.tsv'
            # A one-byte shift from an otherwise valid raw XML slice keeps the
            # length/escape flag intact but includes the opening byte of </text>.
            for body,escape in ((b'word',0),(b'x&amp;'+b'z'*65536,1)):
                for proved in (False,True):
                    for shift in (0,1):
                        with self.subTest(escape=escape,proved=proved,shift=shift):
                            raw=b'<text>'+body+b'</text>'
                            proof=(f'\tmw-export-0.11-single-main-wikitext-v1\t{len(body)-4*escape}' if proved else '')
                            index.write_text(f'{6+shift}\t{len(body)}\tA\t\t1\t2\tT\tU\twikitext\t0\t1\t{escape}{proof}\n')
                            if shift:
                                with self.assertRaisesRegex(ValueError,'XML.*ordinal 0'):
                                    selected_index_census(index,dump_size=len(raw),raw_dump=BytesIO(raw))
                            else:
                                result=selected_index_census(index,dump_size=len(raw),raw_dump=BytesIO(raw))
                                self.assertEqual(result['raw_source_extents_checked'],1)

    def test_stream_completion_count_cannot_hide_a_shared_current_revision_before_encoding(self):
        class AtWriter(Exception): pass
        # Two different source pages, in different streams. Neither codec nor
        # the Writer should run just to learn that the input IDs conflict.
        for codec,version in (('bz2',2),('zstd',3)):
            for revisions in ((101,101),(101,102),(0,0)):
                with self.subTest(codec=codec,revisions=revisions),tempfile.TemporaryDirectory() as td:
                    root=Path(td);dump=root/'dump';dump.write_bytes(bytes(12))
                    rows=[f'{i}\t0\t1\tword{i}\t\t{i+1}\t{rev}\tT\tU\twikitext\t0\t1\t0\n'
                          for i,rev in enumerate(revisions)]
                    (root/'page-index.tsv').write_text(f'# dict-page-index-v{version}\tmultistream-{codec}\n'+''.join(rows))
                    (root/'dump-streams.tsv').write_text('# dict-dump-streams-v1\n0\t0\t6\n1\t6\t6\n')
                    (root/'extraction-completion.json').write_text(json.dumps(dict(
                        schema='wikidict.extraction-completion.v1',version=1,expected_stream_count=2,consumed_stream_count=2,pages=2)))
                    args=argparse.Namespace(builder='writer',verifier='verifier',dump=dump,expander_root=root,
                        output=root/'edition',report=root/'report',workers=1)
                    with patch('validate_corpus.subprocess.run',side_effect=AtWriter()) as writer:
                        if revisions==(101,101):
                            with self.assertRaisesRegex(ValueError,'Duplicate producer current revision ID 101'):validate(args)
                            writer.assert_not_called()
                        else:
                            with self.assertRaises(AtWriter):validate(args)
                            writer.assert_called_once()
                            self.assertEqual(json.loads((args.report/'status.json').read_bytes())['distinct_current_revisions'],
                                             sum(rev>0 for rev in revisions))
                    self.assertFalse(args.output.exists())

    def test_whole_raw_writer_rejects_shared_current_revision_even_if_xml_and_index_agree(self):
        class AtWriter(Exception): pass
        # Two real, empty but stored Manx rows; controlled XML, not a new edition.
        index_data=Path(__file__).with_name('testdata')/'gv-regional-proper-nouns/dated-page-index.tsv'
        with index_data.open('rb') as stream:
            rows=[r for line in stream if (r:=line.rstrip(b'\n').split(b'\t'))[4] in (b'2300',b'2301')]
        self.assertEqual([(r[4],r[5],r[1],r[10]) for r in rows],
                         [(b'2300',b'5416',b'0',b'1'),(b'2301',b'5417',b'0',b'1')])
        for collision in (True,False):
            with self.subTest(collision=collision), tempfile.TemporaryDirectory() as td:
                root=Path(td); dump=root/'gv.xml'
                pages=[]; index=[]
                for r in rows:
                    rev=rows[0][5] if collision else r[5]
                    pages.append(b'<page><title>'+r[2]+b'</title><ns>'+r[9]+b'</ns><id>'+r[4]+b'</id><revision><id>'+rev+
                        b'</id><timestamp>'+r[6]+b'</timestamp><contributor><username>'+r[7]+b'</username></contributor><model>wikitext</model>'+
                        b'<format>text/x-wiki</format><text bytes="0" xml:space="preserve"/></revision></page>')
                    index.append(b'\t'.join([b'0',*r[1:5],rev,*r[6:]])+b'\n')
                dump.write_bytes(b'<mediawiki xmlns="http://www.mediawiki.org/xml/export-0.11/" version="0.11">'+b''.join(pages)+b'</mediawiki>')
                (root/'page-index.tsv').write_bytes(b''.join(reversed(index)))
                args=argparse.Namespace(builder='builder',verifier='verifier',dump=dump,expander_root=root,
                                        output=root/'edition',report=root/'report',workers=1,whole_raw_export=True)
                with patch('validate_corpus.subprocess.run',side_effect=AtWriter) as launch:
                    if collision:
                        with self.assertRaisesRegex(ValueError,'current revision ID 5416'): validate(args)
                        launch.assert_not_called()
                    else:
                        with self.assertRaises(AtWriter): validate(args)
                        launch.assert_called_once()
                        proof=json.loads((args.report/'status.json').read_bytes())['raw_xml_extent_owners']
                        self.assertEqual(proof['distinct_current_revision_ids'],2)
                    self.assertFalse(args.output.exists())

    def test_whole_raw_generation_cannot_drop_a_page_with_no_payload_bytes(self):
        from page_index_audit import selected_index_census
        # Actual Manx page/revision pairs include these zero-length rows.
        # Here the raw container is controlled; no English or Italian output is reused.
        index_data=Path(__file__).with_name('testdata')/'gv-regional-proper-nouns/dated-page-index.tsv'
        raw=index_data.read_bytes()
        self.assertEqual(hashlib.sha256(raw).hexdigest(),'fe90eb7d04e2d2f2f0caaead9c595ccf5e56eb74915ba43de3dfd2d6a6d4a540')
        rows=[line.split(b'\t') for line in raw.splitlines() if line.split(b'\t')[4] in (b'2300',b'2301')]
        self.assertEqual([(r[1],r[5],r[10]) for r in rows],[(b'0',b'5416',b'1'),(b'0',b'5417',b'1')])
        with tempfile.TemporaryDirectory() as td:
            root=Path(td); dump=root/'dump'; index=root/'index'
            head=b'<mediawiki xmlns="http://www.mediawiki.org/xml/export-0.11/" version="0.11">'
            pages=[]
            for row in rows:
                pages.append(b'<page><title>'+row[2]+b'</title><ns>2</ns><id>'+row[4]+b'</id><revision><id>'+row[5]+b'</id><timestamp>'+row[6]+b'</timestamp><contributor><username>'+row[7]+b'</username></contributor><model>'+row[8]+b'</model><text bytes="0"/></revision></page>')
            dump.write_bytes(head+b''.join(pages)+b'</mediawiki>')
            rows[0][0]=b'0'; rows[1][0]=str(dump.stat().st_size).encode()
            for variant in ('omit','other-revision','other-page','intact','reordered'):
                with self.subTest(variant=variant):
                    selected=[r[:] for r in rows]
                    if variant=='omit': selected.pop()
                    if variant=='other-revision': selected[0][5]=b'999999'
                    if variant=='other-page': selected[0][4]=b'9999'
                    if variant=='reordered': selected.reverse()
                    index.write_bytes(b''.join(b'\t'.join(r)+b'\n' for r in selected))
                    with dump.open('rb') as source:
                        if variant in ('intact','reordered'):
                            receipt=selected_index_census(index,raw_dump=source,whole_raw_export=True)['raw_xml_extent_owners']
                            self.assertEqual((receipt['nonempty'],receipt['zero_length_rows']),(0,2))
                            if variant=='intact': original=receipt
                            else: self.assertEqual(receipt,original)
                        else:
                            with self.assertRaisesRegex(ValueError,'raw XML.*zero-length'):
                                selected_index_census(index,raw_dump=source,whole_raw_export=True)

    def test_stored_empty_source_cannot_trade_places_with_a_missing_main_slot_before_encoding(self):
        class AtWriter(Exception): pass
        slots = ('<text bytes="0"/>', '<content><text>side only</text></content>',
                 '<text location="tt:3">external</text>', '<text deleted="deleted"/>',
                 '<text></text>', '<text bytes="17" xml:space="preserve"/>')
        present = [True,False,False,False,True,False]
        header = '<mediawiki version="0.11" xmlns="http://www.mediawiki.org/xml/export-0.11/">'
        xml = header+''.join(f'<page><title>p{n}</title><ns>0</ns><id>{n}</id><revision><id>{n+10}</id>'
                             f'<timestamp>T</timestamp><model>wikitext</model><format>text/x-wiki</format>{slot}</revision></page>'
                             for n,slot in enumerate(slots,1))+'</mediawiki>'
        for missing in (1,2,3,5,None):
            with self.subTest(missing=missing), tempfile.TemporaryDirectory() as td:
                root=Path(td); dump=root/'dump.xml'; dump.write_text(xml)
                flags=present.copy()
                if missing is not None:
                    flags[0],flags[missing]=flags[missing],flags[0]
                (root/'page-index.tsv').write_text(''.join(
                    f'0\t0\tp{n}\t\t{n}\t{n+10}\tT\t\twikitext\t0\t{int(flags[n-1])}\t0\n'
                    for n in range(len(slots),0,-1)))
                args=argparse.Namespace(builder='builder',verifier='verifier',dump=dump,expander_root=root,
                                        output=root/'edition',report=root/'report',workers=1,whole_raw_export=True)
                with patch('validate_corpus.subprocess.run',side_effect=AtWriter()) as spawn:
                    if missing is None:
                        with self.assertRaises(AtWriter):validate(args)
                        status=json.loads((args.report/'status.json').read_bytes())
                        proof=status['raw_xml_extent_owners']
                        self.assertEqual((proof['stored_empty_rows'],proof['unavailable_rows']),(2,4))
                    else:
                        with self.assertRaisesRegex(ValueError,'raw XML.*availability'):validate(args)
                        spawn.assert_not_called()
                    self.assertFalse(args.output.exists())

    def test_whole_raw_input_checks_page_names_and_redirect_owners_before_encoding(self):
        # Keep every main text byte and every index extent fixed. Each damaged
        # variant even preserves the sets of names, namespaces and targets.
        class AtWriter(Exception): pass
        head = b'<mediawiki version="0.11" xmlns="http://www.mediawiki.org/xml/export-0.11/">'
        specs = [('W&amp;amp;','W&amp;',0,'A&#xE9;','Aé'),('Z','Z',10,'W&amp;amp;','W&amp;')]
        xml = bytearray(head)
        rows = []
        for i,(name,title,ns,target_xml,target) in enumerate(specs,1):
            stamp,model,actor,user = ('T1','wikitext','<username>A&amp;amp;B</username>','A&amp;B') if i==1 else ('T2','javascript','<ip>192.0.2.7</ip>','192.0.2.7')
            xml.extend(f'<page><title>{name}</title><ns>{ns}</ns><id>{i}</id><redirect title="{target_xml}"/>'
                       f'<revision><id>{i+2}</id><timestamp>{stamp}</timestamp><contributor><id>90</id>{actor}</contributor><model>{model}</model><text>'.encode())
            rows.append([str(len(xml)),'1',title,target,str(i),str(i+2),stamp,user,model,str(ns),'1','0'])
            xml.extend(b'x</text></revision></page>')
        xml.extend(b'</mediawiki>')
        for swap in (2,3,9,6,7,8,None):
            with self.subTest(column=swap), tempfile.TemporaryDirectory() as td:
                root=Path(td);dump=root/'pages.xml';dump.write_bytes(xml)
                changed=[r.copy() for r in rows]
                if swap is not None:
                    changed[0][swap],changed[1][swap]=changed[1][swap],changed[0][swap]
                (root/'page-index.tsv').write_text(''.join('\t'.join(r)+'\n' for r in reversed(changed)))
                args=argparse.Namespace(builder='builder',verifier='verifier',dump=dump,expander_root=root,
                                        output=root/'edition',report=root/'report',workers=1,whole_raw_export=True)
                with patch('validate_corpus.subprocess.run',side_effect=AtWriter()) as spawn:
                    if swap is None:
                        with self.assertRaises(AtWriter):validate(args)
                        spawn.assert_called_once()
                        status=json.loads((args.report/'status.json').read_bytes())
                        self.assertEqual(status['raw_xml_extent_owners']['matched_page_routes'],2)
                    else:
                        reason='raw XML revision contributor' if swap==7 else 'raw XML revision context' if swap in (6,8) else 'raw XML page routes'
                        with self.assertRaisesRegex(ValueError,reason):validate(args)
                        spawn.assert_not_called()
                    self.assertFalse(args.output.exists())

    def test_whole_raw_writer_must_use_routes_for_the_xml_database(self):
        # The independent wiki identity comes from the real dated writer
        # routing registry; never infer it from the staging directory name.
        registry = Path(__file__).with_name('testdata')/'it-per'/'namespace-registry.tsv'
        prefix = '<mediawiki version="0.11" xmlns="http://www.mediawiki.org/xml/export-0.11/">'
        page = '<page><title>A</title><ns>0</ns><id>1</id><revision><id>2</id><timestamp>T</timestamp><model>wikitext</model><text>A</text></revision></page>'
        db = '<dbname>itwiktionary</dbname>'
        site = '<siteinfo>'+db+'</siteinfo>'
        class AtWriter(Exception): pass
        for header,tail,ok in [(site,'',True),(site.replace('itwiktionary','gvwiktionary'),'',False),
                               ('',site,False),(site,site,False),('<siteinfo>'+db+db+'</siteinfo>','',False),
                               ('<siteinfo><extra>'+db+'</extra></siteinfo>','',False),
                               ('<siteinfo><dbname>it<w/>wiktionary</dbname></siteinfo>','',False),
                               (site.replace('<dbname>', '<dbname xmlns="urn:foreign">'),'',False)]:
            with self.subTest(header=header,tail=tail), tempfile.TemporaryDirectory() as td:
                root=Path(td)
                (root/'namespace-registry.tsv').symlink_to(registry.resolve())
                dump=root/'pages.xml'
                xml=(prefix+header+page+tail+'</mediawiki>').encode()
                dump.write_bytes(xml)
                offset=xml.index(b'<text>')+len('<text>')
                (root/'page-index.tsv').write_text(f'{offset}\t1\tA\t\t1\t2\tT\t\twikitext\t0\t1\t0\n')
                args=argparse.Namespace(builder='builder',verifier='verifier',dump=dump,expander_root=root,
                                        output=root/'edition',report=root/'report',workers=1,whole_raw_export=True)
                with patch('validate_corpus.subprocess.run',side_effect=AtWriter()) as spawn:
                    if ok:
                        with self.assertRaises(AtWriter):validate(args)
                        spawn.assert_called_once()
                        status=json.loads((args.report/'status.json').read_bytes())
                        self.assertEqual(status['raw_xml_database'],status['selected_namespace_input']['wiki'])
                    else:
                        with self.assertRaisesRegex(ValueError,'raw XML.*database'):validate(args)
                        spawn.assert_not_called()
                    self.assertFalse(args.output.exists())

    def test_whole_raw_writer_checks_main_slot_bytes_outside_wikitext(self):
        # No optional index-size proof. A side slot or a matching raw extent
        # is not evidence for the declared decoded byte length of this module.
        class WriterReached(Exception):
            pass
        raw = '&amp;amp;\r\n&#x1F4AC;'.encode()
        size = len('&amp;\r\n💬'.encode())
        for mode,attrs,source,stored,count in (
            ('exact', f'bytes="{size}"',raw,True,1), ('short', f'bytes="{size-1}"',raw,True,None),
            ('xml-length',f'bytes="{len(raw)}"',raw,True,None), ('no-claim','',raw,True,0),
            ('empty','bytes="0"',b'',True,1), ('not-stored','bytes="200"',b'',False,0),
            ('suppressed','bytes="0" deleted="deleted"',b'',False,0),
            ('external','bytes="0" location="tt:1"',b'',False,0),
        ):
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as td:
                root = Path(td)
                before = (b'<mediawiki xmlns="http://www.mediawiki.org/xml/export-0.11/" version="0.11"><page>'
                          b'<title>Module:Q</title><ns>828</ns><id>11</id><revision><id>21</id><timestamp>T</timestamp>'
                          b'<model>Scribunto</model><format>text/plain</format><text '+attrs.encode()+b'>')
                xml = before+source+b'</text><content><role>aux</role><text bytes="800">X</text></content></revision></page></mediawiki>'
                dump = root/'dump.xml'
                dump.write_bytes(xml)
                (root/'page-index.tsv').write_text(f'{len(before)}\t{len(source)}\tModule:Q\t\t11\t21\tT\t\tScribunto\t828\t{int(stored)}\t{int(bool(source))}\n')
                payload = '&amp;\r\n💬'.encode() if source else b''
                module = dict(page_id=11,revision_id=21,title='Module:Q',model='Scribunto',path='modules/11.lua',
                              bytes=len(payload),sha256=hashlib.sha256(payload).hexdigest())
                (root/'manifest.jsonl').write_text(json.dumps(module)+'\n' if stored else '')
                args=argparse.Namespace(builder='writer',verifier='verifier',dump=dump,expander_root=root,
                    output=root/'edition',report=root/'report',workers=1,whole_raw_export=True)
                with patch('validate_corpus.subprocess.run',side_effect=WriterReached()) as writer:
                    if count is None:
                        with self.assertRaisesRegex(ValueError,'raw XML.*size'):validate(args)
                        writer.assert_not_called()
                    else:
                        with self.assertRaises(WriterReached):validate(args)
                        owners=json.loads((args.report/'status.json').read_bytes())['raw_xml_extent_owners']
                        self.assertEqual(owners.get('matched_main_text_size_rows',0),count)
                        self.assertEqual(owners.get('matched_main_text_bytes',0),size if count and source else 0)
                        self.assertNotIn('matched_size_declarations',owners)

    def test_raw_writer_and_sample_require_declared_main_text_digest_even_on_unselected_pages(self):
        from verify_wikimedia import main as compare
        # Put a literal CR at the last byte of the first parser feed. The
        # Writer preserves CRLF, decodes XML references once,
        # and preserves the ampersand in the literal five characters "&amp;".
        class WriterReached(Exception):
            pass

        for mode in ('match', 'changed-tail', 'invalid-digest', 'empty', 'wrong-empty',
                     'no-slot-digest', 'withheld', 'external', 'empty-external', 'comment'):
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as td:
                root = Path(td)
                xml = bytearray(b'<mediawiki xmlns="http://www.mediawiki.org/xml/export-0.11/" version="0.11">'
                                b'<siteinfo><dbname>gvwiktionary</dbname></siteinfo>')
                rows = []
                def page(pid, model, attrs, raw, *, pad=False, stored=True):
                    xml.extend(f'<page><title>P{pid}</title><ns>0</ns><id>{pid}</id><revision><id>{100+pid}</id>'
                               f'<timestamp>T</timestamp><model>{model}</model><text'.encode()+attrs+b'>')
                    if pad:
                        raw = b'a'*(65535-len(xml))+raw
                    rows.append(f"{len(xml)}\t{len(raw)}\tP{pid}\t\t{pid}\t{100+pid}\tT\t\t{model}\t0\t{int(stored)}\t{int(b'&' in raw)}\n")
                    xml.extend(raw+b'</text><content><role>aux</role><text sha1="invalid">other</text></content>'
                               b'<sha1>not-a-slot-digest</sha1></revision></page>')
                    return len(raw)
                page(1, 'wikitext', b'', b'abc')
                attrs = b' sha1="' + b'0'*31 + b'"'
                raw = b'\r\n&amp;amp;&#13;&#10;'+'ł'.encode()+b'z'
                if mode in ('empty','wrong-empty','withheld','external','empty-external'):
                    raw = b''
                if mode == 'comment': raw = b'a<!--cut-->b'
                stored = mode not in ('withheld','external','empty-external')
                if mode == 'withheld': attrs += b' deleted="deleted"'
                elif mode == 'external': attrs += b' location="elsewhere"'
                elif mode == 'empty-external': attrs += b' bytes="34"'
                elif mode == 'no-slot-digest': attrs = b''
                padded = bool(raw) and mode != 'comment'
                length = page(2, 'Scribunto', attrs, raw, pad=padded, stored=stored)
                xml.extend(b'</mediawiki>')
                logical = b'a'*(length-len(raw))+b'\r\n&amp;\r\n'+'ł'.encode()+b'z' if padded else b'ab' if raw else b''
                from string import digits, ascii_lowercase
                value = int.from_bytes(hashlib.sha1(logical).digest(), 'big')
                checksum = ''
                while value:
                    value, rem = divmod(value, 36)
                    checksum = (digits+ascii_lowercase)[rem]+checksum
                replacement = (b'G'*31 if mode=='invalid-digest' else
                               b'0' if mode=='wrong-empty' or not stored else checksum.encode())
                xml = xml.replace(b'0'*31, replacement.rjust(31,b'0'), 1)
                if mode == 'changed-tail': xml = xml.replace('łz'.encode(), 'ły'.encode())
                dump = root/'source.xml'; dump.write_bytes(xml)
                (root/'page-index.tsv').write_text(''.join(rows))
                (root/'manifest.jsonl').write_text('')
                args = argparse.Namespace(builder='writer',verifier='verifier',dump=dump,expander_root=root,
                    output=root/'edition',report=root/'report',workers=1,whole_raw_export=True)
                bad = mode in ('changed-tail','invalid-digest','wrong-empty','comment')
                with patch('validate_corpus.subprocess.run',side_effect=WriterReached()) as writer:
                    if bad:
                        with self.assertRaisesRegex(ValueError,'XML markup inside.*ordinal 1' if mode=='comment' else 'main text SHA-1'):validate(args)
                        writer.assert_not_called()
                    else:
                        with self.assertRaises(WriterReached):validate(args)
                        evidence=json.loads((args.report/'status.json').read_bytes())['raw_xml_extent_owners']
                        self.assertEqual(evidence.get('matched_main_text_sha1_rows',0), int(mode in ('match','empty')))
                if mode == 'changed-tail':
                    argv=['verify_wikimedia','--corpus-only','--samples','0','--title','P1','--no-render',
                          '--dump',str(dump),'--root',str(root),'--worker',str(dump),'--report',str(root/'sample')]
                    with patch.object(sys,'argv',argv), patch('builtins.print'), patch('verify_wikimedia.API') as api, \
                            patch('verify_wikimedia.NativeWorker') as worker:
                        with self.assertRaisesRegex(ValueError,'main text SHA-1'): compare()
                        api.assert_not_called(); worker.assert_not_called()

    def test_whole_raw_xml_claim_checks_every_extent_before_writer(self):
        # Use a controlled single raw 0.11 source. Swapping the unused row
        # with a selected row preserves all counts and both byte lengths.
        root_tag = b'<mediawiki version="0.11" xmlns="http://www.mediawiki.org/xml/export-0.11/">'
        xml = bytearray(root_tag)
        rows = []
        for pid, title, text in ((11,'L','aa'), (12,'M','bb')):
            xml.extend(f'<page><title>{title}</title><ns>0</ns><id>{pid}</id><revision><id>{pid+1}</id><timestamp>T</timestamp><model>wikitext</model><text>'.encode())
            rows.append(f'{len(xml)}\t2\t{title}\t\t{pid}\t{pid+1}\tT\t\twikitext\t0\t1\t0\n'.encode().split(b'\t'))
            xml.extend(text.encode()+b'</text></revision></page>')
        xml.extend(b'</mediawiki>')
        class ReachedWriter(Exception): pass
        for case in ('wrong','multistream','legacy','false-size','right'):
            with self.subTest(case=case), tempfile.TemporaryDirectory() as td:
                root=Path(td)
                dump,index=root/'source',root/'page-index.tsv'
                dump.write_bytes(xml if case!='legacy' else xml.replace(b'0.11',b'0.10'))
                pair=[r[:] for r in rows]
                if case=='wrong': pair[0][0],pair[1][0]=pair[1][0],pair[0][0]
                lines=[b'\t'.join(r) for r in pair]
                if case=='false-size':
                    # Exact decoded byte count, but no XML size declaration.
                    lines[1]=lines[1].rstrip(b'\n')+b'\tmw-export-0.11-single-main-wikitext-v1\t2\n'
                if case=='multistream':
                    lines=[b'# dict-page-index-v3\tmultistream-zstd\n']+[b'0\t'+line for line in lines]
                index.write_bytes(b''.join(lines))
                args=argparse.Namespace(builder='builder',verifier='verifier',dump=dump,expander_root=root,
                                        output=root/'edition',report=root/'report',workers=1,whole_raw_export=True)
                with patch('validate_corpus.subprocess.run',side_effect=ReachedWriter()) as start:
                    if case=='right':
                        with self.assertRaises(ReachedWriter): validate(args)
                        start.assert_called_once()
                        status=json.loads((args.report/'status.json').read_text())
                        self.assertEqual(status['raw_xml_extent_owners']['nonempty'],2)
                    else:
                        with self.assertRaisesRegex(ValueError,'raw XML|complete raw'): validate(args)
                        start.assert_not_called()
                        status=json.loads((args.report/'status.json').read_text())
                        self.assertEqual(status['state'],'failed')
                        self.assertNotIn('raw_xml_extent_owners',status)
                    self.assertFalse(args.output.exists())
                    self.assertTrue((root/'.edition.building'/'.incomplete').exists())

    def test_raw_extents_and_unique_page_ids_are_checked_before_encode(self):
        # Compile-only rows are part of the selected input even though the
        # writer need never read their article bytes. No native process starts.
        class ReachedWriter(Exception): pass
        scratch = Path(__file__).resolve().parents[2]/'.tmp'
        scratch.mkdir(exist_ok=True)
        for mode,start,size,page,error in (
            ('raw',1,1,2,None), ('raw',2,0,2,None),
            ('raw',2,1,2,'extent outside dump'), ('raw',3,0,2,'extent outside dump'),
            ('raw',2**64-1,2,2,'extent outside dump'), ('raw',1,1,0,'zero page ID'),
            ('raw',1,1,'+01','Duplicate producer page ID 1'), # distinct titles/namespaces
            ('bz2',900,7,2,None), ('zstd',900,7,2**64-1,None),
            ('zstd',900,7,1,'Duplicate producer page ID 1'),
        ):
            with self.subTest(mode=mode,start=start,size=size,page=page), tempfile.TemporaryDirectory(dir=scratch) as tmp:
                root=Path(tmp); args=argparse.Namespace(builder='builder',verifier='verifier',dump=root/'dump',
                    expander_root=root,output=root/'published',report=root/'report',workers=1)
                args.dump.write_bytes(b'xy')
                rows=['0\t1\tx\t\t1\t11\tT\tu\twikitext\t0\t1\t0',
                      f'{start}\t{size}\tTemplate:y\t\t{page}\t12\tT\tu\twikitext\t10\t1\t0']
                if mode!='raw':
                    # Offset refers to the *decompressed* stream, not the physical dump.
                    header='v2\tmultistream-bz2' if mode=='bz2' else 'v3\tmultistream-zstd'
                    rows=['# dict-page-index-'+header,*('0\t'+r for r in rows)]
                    write_test_stream(root,mode,b'x'*907)
                (root/'page-index.tsv').write_text('\n'.join(rows)+'\n')
                with patch('validate_corpus.subprocess.run', side_effect=ReachedWriter) as start_process:
                    if error:
                        with self.assertRaisesRegex(ValueError,error): validate(args)
                        start_process.assert_not_called()
                    else:
                        with self.assertRaises(ReachedWriter): validate(args)
                        start_process.assert_called_once()
                self.assertFalse(args.output.exists())

    def test_corpus_without_review_selection_cannot_publish_exclusions(self):
        # No --reviewed-nonlexical operand is passed. Even IDs that exactly
        # match the two source rows cannot authorize a zero-member publication.
        self.run_scenarios(('unrelated_input_review','unselected_exclusions','unselected_review_ids','unselected_review_digest',
                            'unselected_review_file','late_unselected_review_file'))

    def run_scenarios(self, scenarios, *, namespace_cases=None):
        scratch = Path(__file__).resolve().parents[2] / '.tmp'
        scratch.mkdir(exist_ok=True)
        for scenario in scenarios:
            with self.subTest(scenario=scenario), tempfile.TemporaryDirectory(dir=scratch) as directory:
                root = Path(directory)
                if scenario == 'unrelated_input_review':
                    (root/'reviewed-nonlexical.json').write_text('{}')  # not a selected argument or published file
                index = root / "page-index.tsv"
                index.write_bytes(b"0\t1\tx\t\t1\t1\tT\tu\twikitext\t0\t1\t0\n1\t1\ty\t\t2\t2\tT\tu\twikitext\t0\t1\t0\n")
                (root / "dump").write_bytes(b"xy")
                if scenario=='unavailable_fallback_title':
                    index.write_bytes(index.read_bytes().replace(b'0\t1\tx\t\t1\t1\tT\tu\twikitext\t0\t1\t0',
                                                                b'0\t0\tx\t\t1\t1\tT\tu\twikitext\t0\t0\t0'))
                if scenario in ('all_zero_records','empty_with_records'):
                    # Two real index positions but neither namespace dispatches articles.
                    index.write_bytes(index.read_bytes().replace(b'wikitext\t0\t1',b'wikitext\t10\t1'))
                if scenario == 'aliases_are_records':
                    index.write_bytes(index.read_bytes().replace(b'\tx\t\t',b'\tx\tdestination\t').replace(b'\ty\t\t',b'\ty\tdestination\t'))
                split = namespace_cases and namespace_cases[scenario]
                if split:
                    target = b'destination' if split[0] else b''
                    index.write_bytes(index.read_bytes().replace(b'y\t\t2\t2\tT\tu\twikitext\t0',
                                                                b'y\t' + target + b'\t2\t2\tT\tu\twikitext\t100'))
                if scenario == 'wrong_source_namespace':
                    index.write_bytes(index.read_bytes().replace(b'y\t\t2\t2\tT\tu\twikitext\t0',
                                                                b'y\t\t2\t2\tT\tu\twikitext\t100'))
                if scenario == 'lost_source_unavailable':
                    index.write_bytes(index.read_bytes().replace(b'0\t1\tx', b'0\t0\tx',1).replace(b'wikitext\t0\t1\t0', b'wikitext\t0\t0\t0',1))
                if scenario.startswith('indexed_'):
                    write_test_stream(root,scenario.removeprefix('indexed_'),b'xy')
                    lines = index.read_bytes().splitlines(keepends=True)
                    header = b'v3\tmultistream-zstd' if scenario == 'indexed_zstd' else b'v2\tmultistream-bz2'
                    index.write_bytes(b'# dict-page-index-' + header + b'\n' + b''.join(b'0\t' + line for line in lines))
                availability_case = scenario in ('unavailable_redirect_ok','unavailable_ordinary_ok',
                                                 'unavailable_redirect_claimed','only_redirect_not_counted')
                if availability_case:
                    absent_is_redirect = scenario.startswith('unavailable_redirect')
                    rows = [line.split(b'\t') for line in index.read_bytes().splitlines()]
                    rows[0][1] = rows[0][10] = b'0'
                    rows[0 if absent_is_redirect else 1][3] = b'destination'
                    index.write_bytes(b''.join(b'\t'.join(row) + b'\n' for row in rows))
                    emitted_aliases = int(scenario in ('unavailable_redirect_claimed','unavailable_ordinary_ok'))
                stamp = index.stat()
                identity = dict(device_major=os.major(stamp.st_dev),device_minor=os.minor(stamp.st_dev),
                                inode=stamp.st_ino,size=stamp.st_size,mtime_ns=stamp.st_mtime_ns)
                coverage = root / ".published.building" / "page-coverage.json"
                calls = []
                shared = dict(language_records=3,language_blobs=2,thesaurus=0,citations=0,reconstruction=0,rhymes=1,
                              sign_gloss=0,supplemental=0,alias_records=1)
                if scenario in ('all_zero_records','completed_but_no_member','completed_but_short_output','unselected_exclusions'):
                    shared = dict.fromkeys(shared,0)
                if scenario == 'completed_but_short_output':
                    shared.update(language_records=1,language_blobs=2)
                if scenario == 'multiple_records_per_page':
                    shared.update(rhymes=0,alias_records=0)
                if scenario == 'aliases_are_records':
                    shared = dict.fromkeys(shared,0)
                    shared['alias_records'] = 2
                if scenario == 'wrong_language_blob_total':
                    shared['language_blobs'] = 1
                if split:
                    shared.update(language_records=split[1],rhymes=split[2],alias_records=split[3])
                if scenario == 'wrong_redirect_source' or scenario.startswith('indexed_'):
                    shared['rhymes'] = 0
                    if scenario.startswith('indexed_'): shared['alias_records'] = 0
                if availability_case:
                    shared.update(rhymes=0,language_blobs=1-emitted_aliases,language_records=1-emitted_aliases,alias_records=emitted_aliases)
                if scenario == 'missing_rhyme_summary':
                    del shared['rhymes']  # Both older tools omit this counter; not a measured zero.
                if scenario == 'too_few_language_records':
                    shared['language_records'] = 1  # aggregate records across kinds still exceed completed pages
                if scenario in ('present_zero_record_owner','zero_feature_envelope_ok'):
                    shared['rhymes'] = 0
                diagnostics = (1 if scenario in ('with_diagnostics','missing_fallback','wrong_namespace_fallback',
                               'operational_fallback','missing_input_fallback','changed_fallback','duplicate_fallback_reports',
                               'foreign_fallback_title','unavailable_fallback_title','compressed_fallback')
                               else 3 if scenario=='invalid_diagnostics' else 0)
                def fields(mapping):
                    return ' '.join(f'{k}={v}' for k,v in mapping.items())
                args = argparse.Namespace(builder=Path("builder"), verifier=Path("verifier"), dump=root / "dump",
                                          expander_root=root, output=root / "published", report=root / "report", workers=2)

                list_process = subprocess.run
                def run(argv, **kwargs):
                    if argv[:4] == ['xz', '--robot', '--list', '--']:
                        return list_process(argv, **kwargs)  # metadata only; the native jobs remain controlled
                    calls.append(argv[0])
                    if argv[0] == "builder":
                        self.assertTrue((root / ".published.building" / ".incomplete").exists())
                        if scenario == "encode_failure":
                            raise subprocess.CalledProcessError(1, argv)
                        staging = coverage.parent
                        names = [] if scenario in ('all_zero_records','empty_with_records','completed_but_no_member','aliases_are_records','unselected_exclusions') else ['English','Unclassified' if scenario=='unresolved_member' else 'polski']
                        if availability_case: names=names[:shared['language_blobs']]
                        (staging/'languages.tsv').write_bytes(('heading\n'+''.join(h+'\n' for h in names)).encode())
                        if names:
                            (staging/'languages').mkdir()
                            for h in names:
                                member = staging/'languages'/(hashlib.sha256(h.encode()).hexdigest()+'.wikblb')
                                member.write_bytes(b'controlled writer output')
                        if names or availability_case:
                            (staging/'aliases.wikblb').write_bytes(b'alias')
                            (staging/'rhymes.wikblb').write_bytes(b'rhyme')
                        if scenario == 'multiple_records_per_page':
                            (staging/'aliases.wikblb').unlink()
                            (staging/'rhymes.wikblb').unlink()
                        if scenario == 'aliases_are_records':
                            (staging/'aliases.wikblb').write_bytes(b'controlled aliases')
                        if scenario == 'missing_alias_owner': (staging/'aliases.wikblb').unlink()
                        if scenario == 'swapped_fixed_owner': (staging/'rhymes.wikblb').rename(staging/'citations.wikblb')
                        if scenario == 'missing_selected_language': member.unlink()
                        if scenario == 'orphan_language': (member.parent/('a'*64+'.wikblb')).write_bytes(b'orphan')
                        if scenario == 'unseen_fixed': (staging/'other.wikblb').write_bytes(b'unvisited')
                        if scenario == 'compressed_only' or scenario.startswith('xz_') and 'envelope' in scenario:
                            # An index may describe several streams and padding. No on-disk decoded copy.
                            raw = staging/'rhymes.wikblb'
                            packed = lzma.compress(b'WIKBLB08\x05' + bytes(391), preset=0) + bytes(4) + lzma.compress(bytes(600), preset=0)
                            raw.with_suffix('.wikblb.xz').write_bytes(packed[:-1] if scenario=='xz_broken_index_envelope' else packed)
                            raw.unlink()
                        if scenario == 'dual_representation': (staging/'rhymes.wikblb.xz').write_bytes(b'unvisited')
                        if scenario == 'unfinished_representation': (staging/'rhymes.wikblb.xz.part').write_bytes(b'partial')
                        reported = int(diagnostics == 1)
                        ns = dict(id=0,name='',kind='language',input_rows=2,dispatched_rows=2,duplicate_rows=0,
                                  expanded_pages=2-reported,fallback_pages=reported,compile_only_rows=0,source_unavailable_rows=0)
                        if scenario == 'aliases_are_records': ns['alias_pages'] = 2
                        if scenario in ('all_zero_records','empty_with_records'):
                            ns.update(id=10,name='Template',kind=None,dispatched_rows=0,expanded_pages=0,compile_only_rows=2)
                        if scenario.startswith('indexed_'): ns['alias_pages'] = 0
                        if scenario == 'wrong_redirect_source': ns['alias_pages'] = 1  # spurious alias, no redirect in input
                        if availability_case:
                            ns.update(dispatched_rows=1,expanded_pages=1,source_unavailable_rows=1,alias_pages=emitted_aliases)
                        ns_rows = [ns]
                        if split:
                            ns.update(input_rows=1,dispatched_rows=1,expanded_pages=1,alias_pages=0)
                            ns_rows.append(dict(ns,id=100,name='Rhymes',kind='rhymes',alias_pages=split[0]))
                        namespace_report = dict(version=1,namespaces=ns_rows)
                        if scenario == 'unselected_exclusions':
                            self.assertNotIn('--reviewed-nonlexical',argv)
                            ns.update(dispatched_rows=0,expanded_pages=0,reviewed_nonlexical_rows=2,alias_pages=0)
                            namespace_report.update(version=2,reviewed_nonlexical_sha256='a'*64,reviewed_nonlexical_page_ids=[1,2])
                        if scenario == 'unselected_review_ids': namespace_report['reviewed_nonlexical_page_ids']=[1,2]
                        if scenario == 'unselected_review_digest': namespace_report['reviewed_nonlexical_sha256']='a'*64
                        if scenario == 'unselected_review_file':
                            # Even an older writer that omitted namespace coverage gets no review file.
                            (staging/'reviewed-nonlexical.json').write_text('{}')
                        else:
                            (staging/'namespace-coverage.json').write_text(json.dumps(namespace_report))
                        fallback = staging/'fallback-pages.jsonl'
                        if scenario not in ('legacy_summary','missing_fallback'):
                            reason = {'operational_fallback':'expansion_error:expand:OutOfMemory',
                                      'missing_input_fallback':'expansion_error:expand:LanguageNameSnapshotMissing'}.get(scenario,'missing_parameter')
                            row = dict(namespace=2 if scenario=='wrong_namespace_fallback' else 0,title='foreign' if scenario=='foreign_fallback_title' else 'x',reasons=[reason])
                            fallback.write_text(json.dumps(row)+'\n' if reported or scenario=='extra_fallback' else '')
                        if scenario=='compressed_fallback':
                            fallback.with_suffix('.jsonl.gz').write_bytes(gzip.compress(fallback.read_bytes()))
                            fallback.unlink()
                        if scenario=='duplicate_fallback_reports':
                            fallback.with_suffix('.jsonl.gz').write_bytes(b'not read')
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
                            extra = '' if scenario == 'legacy_summary' else ' pages_with_diagnostics=' + str(diagnostics)
                            modern = '' if scenario=='legacy_summary' else ' '+fields(shared)
                            if scenario=='partial_writer_summary': modern = ' language_records=3'
                            if scenario=='duplicates_in_writer': modern += ' rhymes=1'
                            if scenario=='encoder_only_spoof': log.write("verified compiled blobs: "+fields(shared)+"\n")
                            main_count = 0 if scenario == 'all_zero_records' else selected
                            if split: main_count = 1
                            if availability_case: main_count = 1
                            if scenario == 'empty_with_records': main_count = 0
                            if scenario == 'main_count_underclaim': main_count = 1
                            if scenario == 'main_count_twice': modern += ' main_pages=2'
                            if scenario == 'selected_count_twice': modern += ' pages=2'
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
                        if scenario == 'changed_fallback':
                            fallback = staging/'fallback-pages.jsonl'
                            replacement = root/'new-report'
                            replacement.write_bytes(fallback.read_bytes())
                            replacement.replace(fallback)
                        if scenario == 'changed_blob':
                            # Same logical name, byte count and contents; different physical file.
                            replacement = root/'replacement'
                            replacement.write_bytes((staging/'rhymes.wikblb').read_bytes())
                            replacement.replace(staging/'rhymes.wikblb')
                        if scenario == 'late_unselected_review_file':
                            (staging/'reviewed-nonlexical.json').symlink_to('absent-review')
                        if scenario == 'added_after_verify': (staging/'citations.wikblb').write_bytes(b'late')
                        if scenario == 'changed_catalog': (staging/'languages.tsv').write_text('heading\n')
                        if scenario == 'changed_namespace': (staging/'namespace-coverage.json').write_text('{ }')
                        if 'envelope' in scenario or scenario == 'compressed_only':
                            observations = [(str(path),'language',n) for n,path in enumerate(sorted((staging/'languages').iterdir()),1)]
                            observations += [(str(staging/'aliases.wikblb'),'alias',1),(str(staging/'rhymes.wikblb'),'rhymes',1)]
                            if scenario == 'empty_language_envelope':
                                # Unchanged totals and names, all ordinary language records in the second file.
                                observations[:2] = [(name,kind,3 if i else 0) for i,(name,kind,_) in enumerate(observations[:2])]
                            if scenario == 'zero_feature_envelope_ok': observations[-1]=(observations[-1][0],'rhymes',0)
                            if scenario == 'incomplete_envelopes': observations.pop()
                            if scenario == 'unbound_envelope': observations[-1]=(str(root/'rhymes.wikblb'),'rhymes',1)
                            if scenario == 'duplicate_envelope': observations.append(observations[-1])
                            if scenario == 'wrong_kind_envelope': observations[-1]=(observations[-1][0],'thesaurus',1)
                            if scenario == 'wrong_count_envelope': observations[-1]=(observations[-1][0],'rhymes',2)
                            for name,kind,n in observations:
                                logical = len(b'controlled writer output') if kind=='language' else 5
                                metrics = dict(records=n, logical_bytes=logical, catalog_bytes=(staging/'languages.tsv').stat().st_size)
                                if name.endswith('/rhymes.wikblb'):
                                    if scenario=='raw_bytes_envelope': metrics['logical_bytes'] += 1
                                    if scenario in ('catalog_bytes_envelope','xz_catalog_envelope'): metrics['catalog_bytes'] += 1
                                    if scenario=='missing_size_envelope': del metrics['logical_bytes']
                                    if scenario=='xz_bool_envelope': metrics['logical_bytes'] = True
                                    if scenario in ('compressed_only','xz_logical_envelope_ok','xz_broken_index_envelope'): metrics['logical_bytes'] = 1000
                                    if scenario=='xz_transport_envelope': metrics['logical_bytes'] = (staging/'rhymes.wikblb.xz').stat().st_size
                                    if scenario=='xz_extra_byte_envelope': metrics['logical_bytes'] = 1001
                                    if scenario=='xz_first_stream_envelope': metrics['logical_bytes'] = 400
                                kwargs['stdout'].write('BLOB_READER_ENVELOPE '+json.dumps(dict(
                                    schema='wikidict.verified-blob-reader-envelope.v1',path=name,kind=kind,
                                    measurements=metrics))+'\n')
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

                passed = scenario in ('pass','unrelated_input_review','with_diagnostics','legacy_summary','all_zero_records','partial_writer_summary','compressed_only','xz_logical_envelope_ok','zero_feature_envelope_ok','envelopes','unresolved_member','compressed_fallback','present_zero_record_owner','multiple_records_per_page','aliases_are_records')
                if availability_case: passed = scenario.endswith('_ok')
                if scenario.startswith('indexed_'): passed = True
                if split:
                    passed = split[4] is None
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
                    self.assertEqual(status['bound_blob_files'],{'all_zero_records':0,'aliases_are_records':1,'multiple_records_per_page':2}.get(scenario,2+shared['language_blobs'] if availability_case else 4))
                    self.assertEqual(status['observed_verifier_blob_files'],4 if scenario in ('envelopes','compressed_only','xz_logical_envelope_ok','zero_feature_envelope_ok') else None)
                    self.assertEqual(status['page_index_sha256'],hashlib.sha256(index.read_bytes()).hexdigest())
                    self.assertEqual(status['selected_pages'],2)
                    self.assertEqual(status['verified_record_counts'],None if scenario=='legacy_summary' else shared)
                    self.assertEqual(status['unverified_language_data'],dict(blobs=1,records=2) if scenario=='unresolved_member' else None)
                    self.assertEqual(status['compared_writer_counts'],None if scenario=='legacy_summary' else
                                     {'language_records':3} if scenario=='partial_writer_summary' else shared)
                    self.assertEqual(status['checked_fallback_pages'],None if scenario=='legacy_summary' else diagnostics)
                    self.assertEqual(status['fallback_reason_counts'], None if scenario=='legacy_summary' else
                                     {'missing_parameter':1} if diagnostics else {})
                    self.assertEqual(status['pages_with_diagnostics'],None if scenario=='legacy_summary' else diagnostics)
                inventory_errors = {
                    'empty_with_records':'Verifier language blob count differs from the published catalog',
                    'wrong_language_blob_total':'Verifier language blob count differs from the published catalog',
                    'missing_alias_owner':'Verifier counted records without a published member: alias_records',
                    'swapped_fixed_owner':'Verifier counted records without a published member: rhymes',
                }
                if scenario in ('completed_but_no_member','completed_but_short_output'):
                    self.assertIn('completed source pages',status['error'])
                    self.assertEqual(calls,['builder'] if scenario=='completed_but_no_member' else ['builder','verifier'])
                if passed and scenario in ('all_zero_records','multiple_records_per_page','aliases_are_records'):
                    self.assertEqual(status['minimum_completed_page_records'],0 if scenario=='all_zero_records' else 2)
                source_errors = {'wrong_source_namespace':'Namespace 0 differs',
                                 'wrong_redirect_source':'Namespace 0 redirect count differs',
                                 'lost_source_unavailable':'Namespace 0 source availability differs'}
                if scenario in source_errors:
                    self.assertIn(source_errors[scenario],status['error'])
                    self.assertIn('selected producer index',status['error'])
                    self.assertEqual(calls,['builder'])
                if scenario.startswith('indexed_'):
                    self.assertTrue(status['namespace_input_rows_checked'])
                if 'unselected_' in scenario:
                    self.assertIn('Unexpected reviewed', status['error'])
                    self.assertEqual(calls,['builder','verifier'] if scenario.startswith('late_') else ['builder'])
                if availability_case and not passed:
                    self.assertIn('Namespace 0 redirect count differs from selected producer index',status['error'])
                    self.assertEqual(calls,['builder'])
                if split and passed:
                    self.assertTrue(status['namespace_record_kinds_checked'])
                if split and not passed:
                    if split[4] == 'unreported':
                        self.assertIn('Missing verifier record count for namespace kind rhymes',status['error'])
                    else:
                        self.assertIn(f'Namespace record count differs for {split[4]}',status['error'])
                    self.assertEqual(calls,['builder','verifier'])
                if scenario in ('main_count_underclaim','main_count_twice','selected_count_twice'):
                    self.assertIn('main page count' if scenario=='main_count_underclaim' else 'repeated output counter',status['error'])
                    self.assertEqual(calls,['builder'])
                if scenario in ('raw_bytes_envelope','catalog_bytes_envelope','missing_size_envelope',
                                'xz_bool_envelope','xz_catalog_envelope','xz_transport_envelope','xz_extra_byte_envelope','xz_first_stream_envelope'):
                    self.assertIn('bytes',status['error'])
                    self.assertEqual(calls,['builder','verifier'])
                    self.assertTrue((coverage.parent/'.incomplete').is_file())
                if scenario in ('empty_language_envelope','too_few_language_records'):
                    self.assertIn('empty named language',status['error'])
                    self.assertEqual(calls,['builder','verifier'])
                    self.assertTrue((coverage.parent/'.incomplete').is_file())
                if scenario in inventory_errors:
                    self.assertEqual(status['error'],inventory_errors[scenario])
                if scenario in ('missing_coverage','foreign_index','offset','limited','changed_index','orphan_language','unseen_fixed','missing_selected_language','dual_representation','unfinished_representation'):
                    self.assertEqual(calls,['builder'])
                if scenario in ('missing_fallback','extra_fallback','wrong_namespace_fallback','operational_fallback',
                                'missing_input_fallback','duplicate_fallback_reports','foreign_fallback_title','unavailable_fallback_title'):
                    self.assertEqual(calls,['builder'])
                if scenario in ('changed_fallback','empty_with_records','wrong_language_blob_total','missing_alias_owner','swapped_fixed_owner'):
                    self.assertEqual(calls,['builder','verifier'])
                if not passed:
                    self.assertTrue((root / ".published.building" / ".incomplete").exists())


if __name__ == "__main__":
    unittest.main()
