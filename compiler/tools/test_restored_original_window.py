"""Restored-original adoption and partial-window contracts.

The role issuer, read-only mount, native tools, full index inspection and codec
are fixture boundaries. These tests confer no physical restoration, role,
provider, native-execution or whole-dictionary qualification.

Eight case assertions are transported from VI26's ten executed controls.
The before-signature and private-adapter driver-dispatch controls remain in
the VI26 evidence receipt, rather than embedding retired code here. All tests
in this maintained fixture are new source transport and have not been run.
"""
import copy
import hashlib
import json
import os
from contextlib import ExitStack, nullcontext
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

import build_wiktionaries as b


class FixtureRoles(b.RetainedNativeToolRoles):
    """Synthetic authenticated-issuer boundary; never instantiate native roles."""
    initial_sealed_generation = None
    closed_whole_execution = None
    sealed_expander_recovery = None
    writer_figure_transition = None

    def __init__(self, context, provenance):
        self.context = copy.deepcopy(context)
        self.restored_original_generation = copy.deepcopy(context['reference'])
        self.recorded_provenance = copy.deepcopy(provenance)
        self.post_checks = 0

    def checked_restored_original(self):
        if self.restored_original_generation != self.context['reference']:
            raise ValueError('Restored origin selector differs')
        return copy.deepcopy(self.context)

    def provenance(self):
        return copy.deepcopy(self.recorded_provenance)

    def require_unchanged(self):
        self.post_checks += 1


class RestoredOriginalWindowTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.directory = Path(self.temp.name).resolve()
        self.root = self.directory/'retained/expander/.bundle-expander'
        self.root.mkdir(parents=True)
        self.seal = self.root/'.completed-expander.json'
        self.original_seal = b'{"fixture":"immutable predecessor seal"}\n'
        self.seal.write_bytes(self.original_seal)
        self.dump = self.directory/'original-blocks.json'
        self.dump.write_bytes(b'{"fixture":"block directory"}\n')
        self.workspace = self.directory/'ordinary.shards'
        self.epoch = 1790812800
        self.window = dict(start=64, limit=16)
        self.reference = dict(path=str(self.directory/'closed.json'),
                              bytes=1, sha256='1'*64)
        self.aux = {
            'namespace-registry': '2'*64,
            'language-registry': '3'*64,
            'file-metadata': '4'*64,
        }
        providers = {b.auxiliary_snapshot_filename(k): v
                     for k, v in self.aux.items()}
        providers.update({'interwiki-map.tsv': '5'*64,
                          'page-redirects.tsv': '6'*64})
        self.context = dict(
            reference=self.reference, root=str(self.root), dump=str(self.dump),
            seal_sha256=hashlib.sha256(self.original_seal).hexdigest(),
            now_unix=self.epoch, source_pages=401579,
            edition='viwiktionary', date='20261001', providers=providers,
            # Deliberately nonempty: range argv must not inherit these.
            shared_inputs=[str(self.dump), str(self.directory/'provider.tsv')],
        )
        self.roles = FixtureRoles(self.context, {'fixture': 'four-role boundary'})
        self.identity = dict(
            source='7'*64, native_tool_roles=self.roles.provenance(),
            auxiliary_snapshot_sha256=self.aux, interwiki_map_sha256='5'*64,
        )
        self.expected = dict(
            source=self.identity['source'], edition='viwiktionary',
            date='20261001', now_unix=self.epoch,
            ordinary_window=self.window, page_redirects_sha256='6'*64,
        )
        self.kwargs = dict(
            build_identity=self.identity, dump=self.dump, native_roles=self.roles,
            restored_original_generation=self.roles.restored_original_generation,
        )
        self.stack = ExitStack()
        self.addCleanup(self.stack.close)
        self.stack.enter_context(patch.object(
            b._PREPARED_SOURCE, 'value', None, create=True))
        self.stack.enter_context(patch.object(
            b._PREPARED_SOURCE, 'request', None, create=True))
        # Only the mount observation is mocked; seal and state bytes are real
        # temporary files. This is not a test of an actual read-only mount.
        real_statvfs = os.statvfs

        def selected_mount(path):
            if Path(path) == self.root:
                return SimpleNamespace(f_flag=os.ST_RDONLY)
            return real_statvfs(path)

        self.stack.enter_context(patch.object(b.os, 'statvfs',
                                             side_effect=selected_mount))

    def adopt(self):
        return b.prepare_shard_workspace(
            self.workspace, self.expected, self.epoch, **self.kwargs)

    def test_transported_adoption_and_refusal_assertions(self):
        """Eight VI26 cases, with a new synthetic issuer/mount fixture."""
        work = self.workspace
        expected = self.expected
        identity = self.identity
        selected = self.roles
        kwargs = self.kwargs

        with self.assertRaises(ValueError):
            b.prepare_shard_workspace(work, expected, self.epoch+1, **kwargs)
        self.assertFalse(work.exists())

        bad = copy.deepcopy(identity)
        bad['auxiliary_snapshot_sha256']['file-metadata'] = '0'*64
        with self.assertRaises(ValueError):
            b.prepare_shard_workspace(
                work, expected, self.epoch,
                **dict(kwargs, build_identity=bad))
        self.assertFalse(work.exists())

        ref = selected.restored_original_generation
        selected.restored_original_generation = dict(ref, sha256='0'*64)
        try:
            with self.assertRaises(ValueError):
                b.prepare_shard_workspace(
                    work, expected, self.epoch,
                    **dict(kwargs, restored_original_generation=
                           selected.restored_original_generation))
        finally:
            selected.restored_original_generation = ref
        self.assertFalse(work.exists())

        adopted = self.adopt()
        self.assertEqual(adopted, self.epoch)
        self.assertEqual(
            b.require_restored_original_state(
                selected, work, identity, self.epoch)['reference'], ref)
        self.assertEqual(self.seal.read_bytes(), self.original_seal)

        state = work/'state.json'
        saved = state.read_bytes()
        bad = b.read_build_envelope(state)
        bad['native_generation']['seal_sha256'] = '0'*64
        try:
            state.write_text(b.build_envelope_text(bad))
            with self.assertRaises(ValueError):
                b.require_restored_original_state(
                    selected, work, identity, self.epoch)
        finally:
            state.write_bytes(saved)

        for badwindow in (dict(start=True, limit=16),
                          dict(start=65, limit=16),
                          dict(start=401568, limit=16)):
            with self.subTest(window=badwindow), self.assertRaises(ValueError):
                b.selected_ordinary_window(badwindow, 401579, 16)

    def test_range_command_and_partial_receipt_without_publication(self):
        """New unrun contract: exercise the maintained command construction.

        Index inspection, worker readiness, native execution and compression
        are mocked. No truncated index is presented as an authentic full source.
        """
        self.adopt()
        stage = self.directory/'staged'
        stage.mkdir()
        (stage/'.complete.json').write_text(json.dumps({'source_pages': 401579}))
        staging = self.directory/'publication'
        index = dict(rows=401579, offsets={64: 9001},
                     sha256='8'*64, identity={'fixture': 'full index observation'})
        events = []
        writer, verifier, merger = Mock(), Mock(), Mock()
        tools = {'dict-blob-build': writer, 'dict-blob-verify': verifier,
                 'dict-blob-merge': merger}
        archive_args = ['--bzip2-source-directory',
                        str(self.directory/'original-archive')]

        def prepare(*args, **kwargs):
            self.assertNotIn('expander_args', kwargs)
            self.assertIs(kwargs['retained_roles'], self.roles)
            return tools

        def coverage(path, start, limit, observed, offset):
            self.assertEqual((start, limit, offset), (64, 16, 9001))
            self.assertIs(observed, index)
            return {'pages_seen': 16}

        def build(tool, argv, shard, evidence, edition, date, start, limit,
                  check_inputs, validate, **kwargs):
            self.assertIs(tool, writer)
            self.assertEqual(argv[:2], [str(self.dump), str(shard)])
            self.assertEqual(argv[argv.index('--expander-root')+1], str(self.root))
            self.assertEqual(argv[argv.index('--start-page')+1], '64')
            self.assertEqual(argv[argv.index('--limit-pages')+1], '16')
            self.assertEqual(argv[argv.index('--index-byte-offset')+1], '9001')
            self.assertEqual(argv[-2:], archive_args)
            self.assertNotIn('--shared-inputs', argv)
            self.assertNotIn('--indexed-page-outputs', argv)
            self.assertNotIn('--expander-only', argv)
            check_inputs()
            shard.mkdir()
            validate()
            events.append('build')
            return 1

        def verify(*args, **kwargs):
            self.assertEqual(events, ['build'])
            events.append('verify')

        def compress(shard):
            self.assertEqual(events, ['build', 'verify'])
            self.assertTrue((shard/'.verified').is_file())
            events.append('compress')

        verifier.run.side_effect = verify
        with ExitStack() as stack:
            for name, replacement in {
                'original_archive_record': Mock(return_value={}),
                'original_archive_args': Mock(return_value=archive_args),
                'expander_ready': Mock(return_value=True),
                'inspect_page_index': Mock(return_value=index),
                'require_index_identity': Mock(),
                'prepare_blob_tools': Mock(side_effect=prepare),
                'build_shard_with_retries': Mock(side_effect=build),
                'validate_page_coverage': Mock(side_effect=coverage),
                'compress_verified_shard': Mock(side_effect=compress),
                'build_phase': Mock(side_effect=lambda *a, **k: nullcontext({})),
                'run_checked': Mock(side_effect=AssertionError('native call')),
                'timed_run': Mock(side_effect=AssertionError('native call')),
            }.items():
                stack.enter_context(patch.object(b, name, replacement))
            admission = stack.enter_context(patch.object(
                b, 'require_merge_disk_space',
                side_effect=AssertionError('whole merge admission')))
            publication = stack.enter_context(patch.object(
                b, 'seal_verified_publication_inventory',
                side_effect=AssertionError('whole publication')))
            result = b.build_sharded(
                self.dump, staging, self.workspace, self.directory/'registry',
                'unexecuted-fixture-zig', 1,
                [dict(wiki='viwiktionary', date='20261001')], self.epoch,
                expansion_workers=1, expansion_timeout_ms=180000,
                build_identity=self.identity, compress_shards=True,
                staged_input_root=stage, retained_roles=self.roles,
                shard_pages=16, page_window=self.window)
            admission.assert_not_called()
            publication.assert_not_called()

        self.assertEqual(events, ['build', 'verify', 'compress'])
        writer.run.assert_not_called()
        merger.run.assert_not_called()
        self.assertEqual(result['schema'], 'wikidict.ordinary-window.v1')
        self.assertEqual((result['start_page'], result['requested_limit'],
                          result['pages_seen'], result['input_pages']),
                         (64, 16, 16, 401579))
        self.assertFalse(result['whole_dictionary'])
        self.assertFalse(result['publication_created'])
        self.assertFalse(staging.exists())
        self.assertEqual(
            b.read_build_envelope(self.workspace/'ordinary-window.json'), result)
        self.assertEqual(self.seal.read_bytes(), self.original_seal)


if __name__ == '__main__':
    unittest.main()
