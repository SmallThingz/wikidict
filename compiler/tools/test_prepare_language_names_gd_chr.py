"""Authentic GD/CHR name captures; offline source/receipt and grammar controls."""
import copy
import json
from pathlib import Path
import shutil
import tempfile
import unittest

import prepare_language_names_generic as names


class GaelicCherokeeNamesTest(unittest.TestCase):
    def root(self, language):
        return Path(__file__).with_name('testdata') / 'gd-chr-language-names' / language

    def observed(self, language):
        root = self.root(language)
        config = json.loads((root / 'language-names.requested.json').read_bytes())
        query = json.loads((root / 'language-names.0001.request.json').read_bytes())['query']
        data = json.loads((root / 'language-names.0001-01.raw.json').read_bytes())
        _, aliases, tables = names.primary_contract(root, names.PREFIX + 'source-',
            config['core'], config['name_source_profile'])
        return config, query, data, aliases, tables

    def reconstruct(self, language, change=None):
        config, query, data, aliases, tables = self.observed(language)
        if change:
            change(data)
        return names.reconstruct(config, [(query, data)], aliases, tables)

    def test_complete_independent_real_captures_pass_normal_verification(self):
        expected = {
            'gd': 'f217712f1728259ef16eb4af50ad6d8ceb9bcb97a877c4fe8f73435b55331f15',
            'chr': 'c74b45d1ce2fa5cef5eb76de7dbeab65878779ca7621f2459e6d6eecb3ef6a8a',
        }
        for language, digest in expected.items():
            with self.subTest(language=language):
                root = self.root(language)
                manifest = names.verify(root)
                self.assertEqual(manifest, names.validate_snapshot(root / 'language-names.tsv',
                    wiki=language + 'wiktionary', date='20261001'))
                self.assertEqual(manifest['output_sha256'], digest)
                self.assertEqual(manifest['profiles'][language], {'all': 1508, 'mw': 575, 'single': 1526})
                self.assertEqual(manifest['direction_rows'], 1524)
                self.assertFalse(manifest['corpus_query_closure_proven'])
                self.assertIn('language-names.complete.json', names.capture_artifacts(root / 'language-names.tsv'))

    def test_local_names_implicit_english_aliases_and_pig_latin_are_preserved(self):
        for language, english, local_count in [('gd', 'Beurla', 646), ('chr', 'ᎩᎵᏏ', 451)]:
            with self.subTest(language=language):
                config, query, data, aliases, tables = self.observed(language)
                self.assertEqual(data['query']['languageinfo'][language]['fallbacks'], [])
                self.assertEqual(len(data['query']['languageinfo']), 1507)
                self.assertEqual(len(tables[language]), local_count)
                profiles, directions = names.reconstruct(config, [(query, data)], aliases, tables)
                profile = profiles[language]
                self.assertEqual(profile['single']['en'], english)
                self.assertNotIn('zh-cn', tables[language])
                self.assertEqual(profile['single']['zh-cn'], 'Chinese (China)')
                self.assertEqual(profile['single']['en-simple'], profile['single']['simple'])
                self.assertEqual(profile['single']['en-simple'], 'Simple English')
                # The source's unfiltered fallback table retains this key even
                # though the API English enumeration and MW inventory omit it.
                self.assertNotIn('en-x-piglatin', data['query']['languageinfo'])
                self.assertNotIn('en-x-piglatin', profile['mw'])
                self.assertEqual(profile['all']['en-x-piglatin'], 'Pig Latin')
                self.assertEqual(directions[language], 'ltr')
                self.assertNotIn(None, profiles)  # no null-display autonym proof
                self.assertNotIn('made-up-language', profile['single'])

    def test_normal_builder_dispatch_validates_both_real_captures(self):
        import build_wiktionaries as builder
        builder._GENERIC_LANGUAGE_NAMES_REPLAYS.clear()
        builder._GENERIC_LANGUAGE_NAMES_RUNTIME = None
        self.addCleanup(builder._GENERIC_LANGUAGE_NAMES_REPLAYS.clear)
        self.addCleanup(setattr, builder, '_GENERIC_LANGUAGE_NAMES_RUNTIME', None)
        for language in ('gd', 'chr'):
            path = self.root(language) / 'language-names.tsv'
            record, artifacts = builder.validated_auxiliary_capture(
                'language-names', path, language + 'wiktionary', '20261001')
            self.assertEqual(record, names.verify(path.parent))
            self.assertEqual(artifacts, names.capture_artifacts(path, record))

    def test_exact_core_profile_and_edition_are_required(self):
        for language in ('gd', 'chr'):
            config, *_ = self.observed(language)
            for updates in ({'core': names.FJ_CORE}, {'languages': ['en']},
                            {'wiki': 'enwiktionary'}, {'content_language': 'en'},
                            {'name_source_profile': names.CHR_SOURCE_PROFILE if language == 'gd' else names.GD_SOURCE_PROFILE}):
                with self.subTest(language=language, updates=updates), self.assertRaises(ValueError):
                    names.name_source_config({**config, **updates})
            missing = {k: v for k, v in config.items() if not k.startswith('name_source_profile')}
            with self.assertRaisesRegex(ValueError, 'requires its explicit'):
                names.name_source_config(missing)
            with self.assertRaisesRegex(ValueError, 'requires its explicit'):
                names.primary_contract(self.root(language), core=names.GD_CHR_CORE)
        with self.assertRaisesRegex(ValueError, 'Unreviewed core'):
            names.core_revision(names.GD_CHR_CORE[:-1] + '0')

    def test_each_names_response_must_bind_both_observed_extension_revisions(self):
        for language in ('gd', 'chr'):
            for extension in ('Scribunto', 'cldr'):
                for mutation in ('missing', 'changed', 'duplicate'):
                    def change(data):
                        rows = data['query']['extensions']
                        row = next(x for x in rows if x['name'] == extension)
                        if mutation == 'missing':
                            rows.remove(row)
                        elif mutation == 'changed':
                            row['vcs-version'] = '0' * 40
                        else:
                            rows.append(copy.deepcopy(row))
                    with self.subTest(language=language, extension=extension, mutation=mutation):
                        with self.assertRaisesRegex(ValueError, 'extension source contract'):
                            self.reconstruct(language, change)

    def test_response_fallback_or_name_changes_cannot_be_invented(self):
        for language in ('gd', 'chr'):
            changes = (
                lambda data: data['query']['languageinfo'][language].pop('fallbacks'),
                lambda data: data['query']['languageinfo'][language].update(fallbacks=['fr']),
                lambda data: data['query']['languageinfo']['en'].update(name='invented'),
                lambda data: data['query']['languageinfo'].pop('en'),
            )
            for index, change in enumerate(changes):
                with self.subTest(language=language, index=index), self.assertRaises(ValueError):
                    self.reconstruct(language, change)

    def test_actual_sources_and_receipts_are_required_without_revision_aliasing(self):
        for language in ('gd', 'chr'):
            config, *_ = self.observed(language)
            source_names = ('LanguageLibrary.php', 'mw.language.lua', 'LanguageFallback.php',
                            'cldr-' + language + '.json', 'cldr-en.json')
            for name in source_names:
                with self.subTest(language=language, name=name), tempfile.TemporaryDirectory() as tmp:
                    root = Path(tmp) / 'capture'
                    shutil.copytree(self.root(language), root)
                    path = root / (names.PREFIX + 'source-' + name)
                    path.write_bytes(path.read_bytes() + b'\n')
                    with self.assertRaisesRegex(ValueError, 'Unreviewed primary source'):
                        names.primary_contract(root, names.PREFIX + 'source-', config['core'], config['name_source_profile'])
            for name in (names.CORE_RECEIPTS, names.CLDR_RECEIPTS, names.SCRIBUNTO_RECEIPTS):
                with self.subTest(language=language, receipt=name), tempfile.TemporaryDirectory() as tmp:
                    root = Path(tmp) / 'capture'
                    shutil.copytree(self.root(language), root)
                    path = root / (names.PREFIX + 'source-' + name)
                    record = json.loads(path.read_bytes())
                    record['sources'][0]['url'] += '?different'
                    path.write_bytes(names.evidence.encoded(record))
                    with self.assertRaisesRegex(ValueError, 'receipt differs'):
                        names.primary_contract(root, names.PREFIX + 'source-', config['core'], config['name_source_profile'])

    def test_cldr_commit_tree_and_complete_locale_cannot_be_crossed(self):
        for language in ('gd', 'chr'):
            config, *_ = self.observed(language)
            root = self.root(language)
            sources, _, _ = names.primary_contract(root, names.PREFIX + 'source-', config['core'], config['name_source_profile'])
            for name, mutate in (
                    ('cldr-commit.json', lambda d: d.update(sha='0' * 40)),
                    ('cldr-tree.json', lambda d: d.update(truncated=True)),
                    ('cldr-tree.json', lambda d: d.update(tree=[]))):
                changed = dict(sources)
                record = json.loads(changed[name]); mutate(record)
                changed[name] = names.evidence.encoded(record)
                with self.subTest(language=language, name=name), self.assertRaises(ValueError):
                    names.explicit_source_tables(root, names.PREFIX + 'source-', changed, config['name_source_profile'])

    def test_normal_verifier_rejects_crossed_namespace_and_partial_receipt(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / 'capture'
            shutil.copytree(self.root('gd'), root)
            (root / 'language-names.namespace-registry.tsv').write_bytes(
                (self.root('chr') / 'language-names.namespace-registry.tsv').read_bytes())
            with self.assertRaisesRegex(ValueError, 'Namespace registry identity'):
                names.verify(root)
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / 'capture'
            shutil.copytree(self.root('chr'), root)
            (root / 'language-names.0001-01.raw.json').unlink()
            with self.assertRaisesRegex(ValueError, 'evidence inventory'):
                names.verify(root)

    def test_other_profile_request_contracts_are_unchanged(self):
        for profile in (None, names.ITALIAN_SOURCE_PROFILE, names.ENGLISH_SOURCE_PROFILE, names.FJ_SOURCE_PROFILE):
            self.assertEqual(names.request_query('en', True, {}, profile)['siprop'], 'general|languages')
        for profile in names.GD_CHR_PROFILES:
            self.assertEqual(names.request_query(names.GD_CHR_PROFILES[profile], True, {}, profile)['siprop'],
                             'general|languages|extensions')


if __name__ == '__main__':
    unittest.main()
