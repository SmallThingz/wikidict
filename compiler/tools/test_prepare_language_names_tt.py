import unittest

import prepare_language_names_autonyms as autonyms
import prepare_language_names_generic as generic


class TatarSourceProfiles(unittest.TestCase):
    def config(self, core):
        return dict(wiki='ttwiktionary', date='20261001', content_language='tt',
                    namespace_registry_sha256=generic.TT_NAMESPACE_SHA256,
                    languages=['en', 'tt'], core=core)

    def test_exact_old_and_current_profiles_are_distinct(self):
        old = generic.TT_SOURCE_PROFILE
        current = generic.TT_CURRENT_SOURCE_PROFILE
        for profile, core in ((old, generic.TT_CORE), (current, generic.TT_CURRENT_CORE)):
            with self.subTest(profile=profile):
                chosen = generic.select_name_source(self.config(core), profile)
                self.assertEqual(generic.name_source_config(chosen), profile)
                self.assertEqual(generic.explicit_source_profile(profile)[1:4],
                                 (['en', 'tt'], generic.FJ_CLDR_COMMIT, ('en', 'tt', 'ru')))
        self.assertNotEqual(generic.TT_PROFILES[old][1:], generic.TT_PROFILES[current][1:])
        self.assertNotEqual(autonyms.CURRENT_SOURCE_PROFILES[generic.TT_CORE][0],
                            autonyms.CURRENT_SOURCE_PROFILES[generic.TT_CURRENT_CORE][0])

    def test_wrong_edition_date_namespace_domain_or_revision_refused(self):
        for profile, (core, _, _) in generic.TT_PROFILES.items():
            other = next(value for value in generic.TT_CORES if value != core)
            for field, wrong in (('wiki', 'enwiktionary'), ('date', '20261101'),
                                 ('content_language', 'en'), ('namespace_registry_sha256', '0' * 64),
                                 ('languages', ['tt']), ('core', other)):
                with self.subTest(profile=profile, field=field), self.assertRaises(ValueError):
                    generic.select_name_source({**self.config(core), field: wrong}, profile)
            with self.assertRaisesRegex(ValueError, 'requires its explicit'):
                generic.select_name_source(self.config(core), None)

    def test_each_autonym_profile_refuses_wrong_edition_or_namespace(self):
        for core in generic.TT_CORES:
            config = self.config(core)
            autonyms.validate_tt_identity(config)
            for field, wrong in (('wiki', 'enwiktionary'), ('date', '20261101'),
                                 ('content_language', 'en'), ('namespace_registry_sha256', '0' * 64)):
                with self.subTest(core=core, field=field), self.assertRaisesRegex(ValueError, 'Tatar autonym'):
                    autonyms.validate_tt_identity({**config, field: wrong})


if __name__ == '__main__':
    unittest.main()
