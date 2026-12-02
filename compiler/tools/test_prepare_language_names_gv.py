"""Offline Manx language-name profile contracts for the 2026-10-01 edition."""
import unittest

import prepare_language_names_autonyms as autonyms
import prepare_language_names_generic as names


IDENTITY = {
    'wiki': 'gvwiktionary',
    'date': '20261001',
    'content_language': 'gv',
    'namespace_registry_sha256': '0108c61ae876d73ab9ae01a63e448f83441eb9ed595b536c038726dae00bd464',
    'core': '6f6f13ea53ad573e23fd4b1bad51773039f18b5a',
}
PROFILE = 'cldr-a37b-gv-core6f6f13-v1'
DISPLAYS = ['ar', 'de', 'en', 'eo', 'es', 'fr', 'gv', 'he', 'hi', 'it', 'ru', 'zh']
CLDR = 'a37b26a64b0dea550b8c9ac6571789ad630d8bb0'
SCRIBUNTO = '950d27e5449c1197a4728ec7984441a2ec9cd0d8'


class ManxLanguageNamesTest(unittest.TestCase):
    def test_explicit_and_autonym_profiles_bind_the_dated_namespace(self):
        config = {**IDENTITY, 'languages': DISPLAYS}
        selected = names.select_name_source(config, PROFILE)
        self.assertEqual(names.name_source_config(selected), PROFILE)
        self.assertEqual(names.explicit_source_profile(PROFILE)[:3], (IDENTITY['core'], DISPLAYS, CLDR))
        self.assertEqual(autonyms.CURRENT_SOURCE_PROFILES[IDENTITY['core']][0], 'core-6f6f13-gv-autonyms-v1')
        autonyms.validate_source_identity(IDENTITY)

        for key, changed in [('wiki', 'gdwiktionary'), ('date', '20261101'),
                             ('content_language', 'gd'), ('namespace_registry_sha256', names.TT_NAMESPACE_SHA256)]:
            with self.subTest(field=key):
                with self.assertRaisesRegex(ValueError, 'edition, date and namespace'):
                    names.name_source_config({**selected, key: changed})
                with self.assertRaisesRegex(ValueError, 'Manx autonym namespace or dump date'):
                    autonyms.validate_source_identity({**IDENTITY, key: changed})

        with self.assertRaisesRegex(ValueError, 'requires its explicit'):
            names.select_name_source(config, None)
        with self.assertRaises(ValueError):
            names.select_name_source(config, names.GD_SOURCE_PROFILE)
        with self.assertRaises(ValueError):
            names.select_name_source({**config, 'core': names.GD_CHR_CORE}, PROFILE)
        with self.assertRaises(ValueError):
            names.name_source_config({**selected, 'name_source_profile_scope': 'current-api-observation'})

    def test_explicit_displays_must_be_complete_unique_and_ordered(self):
        config = {**IDENTITY, 'languages': DISPLAYS}
        for i, language in enumerate(DISPLAYS):
            with self.subTest(omitted=language), self.assertRaises(ValueError):
                names.select_name_source({**config, 'languages': DISPLAYS[:i] + DISPLAYS[i + 1:]}, PROFILE)
        for changed in (sorted(DISPLAYS + ['ga']), sorted(DISPLAYS + ['gv']), list(reversed(DISPLAYS))):
            with self.subTest(languages=changed), self.assertRaises(ValueError):
                names.select_name_source({**config, 'languages': changed}, PROFILE)

    def test_null_display_autonyms_used_by_dated_wikipedia_calls(self):
        # Four languageinfo and siteinfo rows from the retained autonym response,
        # 9e4a877ce5c64bf0c03a250817bc5e2c5eba0c36cd2ff038aa6258c3318ee805.
        observed = {'af': 'Afrikaans', 'eo': 'Esperanto', 'fr': 'français', 'gv': 'Gaelg'}
        general = {'wikiid': 'gvwiktionary', 'lang': 'gv', 'git-hash': IDENTITY['core']}
        query = {'general': general,
                 'languageinfo': {k: {'code': k, 'autonym': v} for k, v in observed.items()},
                 'languages': [{'code': k, 'bcp47': k, 'name': v} for k, v in observed.items()]}
        self.assertEqual(autonyms.parse_response({'query': query}, 'gvwiktionary', 'gv', IDENTITY['core']),
                         (observed, observed, {}, {}))
        with self.assertRaisesRegex(ValueError, 'Exact API wiki/content/core identity changed'):
            autonyms.parse_response({'query': query}, 'gvwiktionary', 'gv', names.GD_CHR_CORE)

    def test_observed_core_and_both_extension_commits_are_required(self):
        # Fields consumed from the gv display query, SHA-256
        # 85113730a1a765203e5cf11e757823070503bdc9ee0e419dce61ab5500772939.
        general = {'wikiid': 'gvwiktionary', 'lang': 'gv', 'git-hash': IDENTITY['core']}
        extensions = [{'name': 'Scribunto', 'vcs-system': 'git', 'vcs-version': SCRIBUNTO},
                      {'name': 'cldr', 'vcs-system': 'git', 'vcs-version': CLDR}]
        query = {'general': general, 'extensions': extensions,
                 'languageinfo': {'gv': {'code': 'gv', 'name': 'Gaelg'}},
                 'languages': [{'code': 'gv', 'bcp47': 'gv', 'name': 'Gaelg'}]}

        def parse(fields):
            return names.parse_response({'query': fields}, 'gvwiktionary', 'gv', False, IDENTITY['core'], PROFILE)

        self.assertEqual(parse(query), ({'gv': 'Gaelg'}, {'gv': 'Gaelg'}, {}, {}))
        self.assertIn('extensions', names.request_query('gv', False, {}, PROFILE)['siprop'].split('|'))
        with self.assertRaisesRegex(ValueError, 'API edition/language/source contract mismatch'):
            parse({**query, 'general': {**general, 'git-hash': names.GD_CHR_CORE}})
        for i, extension in enumerate(extensions):
            other = extensions[1 - i]
            for label, records in [('missing', [other]), ('duplicate', [other, extension, extension]),
                                   ('crossed commit', [other, {**extension, 'vcs-version': other['vcs-version']}])]:
                with self.subTest(extension=extension['name'], change=label):
                    with self.assertRaisesRegex(ValueError, 'extension source contract mismatch'):
                        parse({**query, 'extensions': records})


if __name__ == '__main__':
    unittest.main()
