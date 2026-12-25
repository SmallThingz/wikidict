#!/usr/bin/env python3
"""Capture generic explicit display-language profiles with pinned CLDR evidence.

The legacy ar/en collector and its v1 captures remain unchanged. This v2 capture
profile retains complete current API observations and immutable source evidence;
native language-names.tsv stays v1. Autonyms and mwfile are outside this profile.
"""
import argparse
from functools import lru_cache
import hashlib
from datetime import datetime
import json
from pathlib import Path
import re
import sys
import time
import urllib.parse

sys.dont_write_bytecode = True
import prepare_file_metadata as evidence

SCHEMA = 'wikidict.language-names-capture.v2'
MAX_SOURCE = 4 * 1024 * 1024
MAX_PROFILES = 21
PREFIX = 'language-names.'
KIND = 'language-names'
COMPLETE = PREFIX + 'complete.json'
CORE = '0d3b507d19ae860ed8a1d22c73fa4bc5abf8dfcc'
# The eleven relevant core PHP sources are byte-identical at these exact
# revisions. Each capture selects one revision and binds every API response to it.
CORE_TREE_SHA256 = {
    CORE: 'df249a63ff3115609f85cdd74fee3051265f7a2b41a6a2eb7005f8e107f6d0c4',
    '79b81ba96674efc8a803fc956bc501d347d440d2': '95c6558642eb825b827726ca6f0886bc6534e9f823f00bf17245af69cc1b46d9',
}
MAX_RESPONSE = 2 * 1024 * 1024
MAX_MANIFEST = 64 * 1024
MAX_ROWS = 20000
MAX_REQUESTS = 128
SCOPES = ('all', 'mw', 'single')
# Source bytes were independently audited; the collector verifies and copies
# them into each generation so the derivation remains reviewable offline.
SOURCE_PINS = {
    'ApiQueryLanguageinfo.php': '3f37142b0d676c68b1cac50fd510ac039ff52de186388b92083428e445fe3e96',
    'ApiQuerySiteinfo.php': 'a318da6f2cae4275a15595a93aa324bcbeb433381b29bd356fc577f72d5c2ced',
    'LanguageLibrary.php': '017462f0c5ae7a1ffefdd44839845dbeea1e11a4a637fc7db8b9ec99dbd3baeb',
    'LanguageCode.php': '17962f89468aa25369f126cc7a4edd8c074cb73497c8d4de77e8cbb04858d60d',
    'Names.php': '0b0c62791924c139d7d476530c2ad9a58d053c0f34e1195595b0c2e43776b11f',
    'cldr-LanguageNames.php': '206f8f7f2ad4d3f541e995ecb66538f35cb5d2301a9ffe6e6328649432af41e7',
    'cldr-ar.json': 'a49e70ee9b7a7f8dd9048656d9e958b2f220a538c26d7f85f0b19f33b7948ef9',
    'cldr-en.json': 'a1f10dd7a54c5d222d21c75e2427cc26b81b49d79b05480221de1c95b150f138',
    'LanguageNameUtils.php': '5f55c8ed75da5dfee8f708a3c620b5f17dbe33396e99882175cb92f4828ba8f8',
    'LanguageFallback.php': 'ce6508ec338120c6d86f25681ec8f0a1f43ded08ac967507ba4c100aa497d4ed',
    'LocalisationCache.php': 'dab9de5e3b2506a4e10ada26c8dca9b8a379bb066f52f37e493e485ce31e3416',
    'cldr-Hooks.php': '4fdbd86bfa8ecb8ca319ec7166c13cb4878cc742b96083fd3ffc678114b78cf9',
    'cldr-catalog.json': '699f1ae957db93c25f5947c22b65cb5733b3f47da38ced51a35302024d5700f5',
}

# Query/name/fallback behavior is unchanged at this recorded revision. Cache
# initialization and persistent message storage changed, so their source bytes
# have distinct pins; the older source profile remains unchanged.
CURRENT_CORE = '0470f6c99a6456a366635bf25a517a1f951de6f5'
CURRENT_CORE_OVERRIDES = {
    'LanguageNameUtils.php': '2dc72ee00d7df558f80ec4ef66c1b3665d006989ad63b26702c63372efa4252a',
    'LocalisationCache.php': '7365013bb8224942d6596110e736d6c2db48a56a6bb9e0adea7cf1fef5265ce4',
}
CORE_SOURCE_PATHS = {
    'ApiQueryLanguageinfo.php': 'includes/Api/ApiQueryLanguageinfo.php',
    'ApiQuerySiteinfo.php': 'includes/Api/ApiQuerySiteinfo.php',
    'LanguageCode.php': 'includes/Language/LanguageCode.php',
    'Names.php': 'includes/Languages/Data/Names.php',
    'LanguageNameUtils.php': 'includes/Language/LanguageNameUtils.php',
    'LanguageFallback.php': 'includes/Language/LanguageFallback.php',
    'LocalisationCache.php': 'includes/Language/LocalisationCache.php',
}
CORE_RECEIPTS = 'core-source-receipts.json'
ITALIAN_SOURCE_PROFILE = 'cldr-e0dd-it-en-v1'
NAME_SOURCE_SCOPE = 'immutable-public-source-profile-not-deployment-observation'
ITALIAN_CLDR_COMMIT = 'e0dd4bba29906dd7358e8c095d329f334b7d2374'
ITALIAN_SOURCE_PINS = {
    'cldr-en.json': '1067afc386e6c5af9fd7a23dd4309d5cef089b638531bd26f291c120973304a9',
    'cldr-it.json': '504db5db38eef0245cb53c4cffe02cc509abe3f2eefdc27046a86835996e785b',
    'cldr-tree.json': 'e7fbd9b5374975e17dd3cb5221e632da3517a10a397e3e45fb1a5fbaf64952e3',
}
ITALIAN_SOURCE_PATHS = {
    'cldr-LanguageNames.php': 'includes/LanguageNames.php',
    'cldr-Hooks.php': 'includes/Hooks.php',
    'cldr-en.json': 'i18n/LanguageNames/en.json',
    'cldr-it.json': 'i18n/LanguageNames/it.json',
}
CLDR_RECEIPTS = 'cldr-source-receipts.json'

# Current English observations use this independently reviewed source tuple.
# The core change is first-class callable syntax in fallback initialization;
# the CLDR PHP change is a comment. Name data remains separately pinned.
ENGLISH_CORE = 'db332802a5f05525b779baadbf8d3394bc7d989e'
ENGLISH_CORE_OVERRIDES = {
    'LocalisationCache.php': 'b33f60a6e21a0550c59b7bc00a4d03803025f3eb99c242674a9672b03c12d459',
}
# Exact seven-core comparison for the current FJ observation: six files match
# the reviewed English tuple. ApiQuerySiteinfo changes only appendNamespaces'
# local array metadata, outside the captured general|languages response.
FJ_CORE = '901a9d48bec3e17bdde40049604019ff62aa4491'
FJ_CORE_OVERRIDES = {
    'ApiQuerySiteinfo.php': 'c940c5a88f83d8c18e2844ff5886095c34c8f9b5dc6db657e1963b1d9723d38f',
}

ENGLISH_SOURCE_PROFILE = 'cldr-bf2d-en-v1'
ENGLISH_CLDR_COMMIT = 'bf2dd4586bf7e1fdee99630fba7e0cd800c6c5d7'
ENGLISH_SOURCE_PINS = {
    'cldr-LanguageNames.php': 'b5d4eebe24ed03d81530a19223537838181010574652f19dfc1d2f2647b38f87',
    'cldr-Hooks.php': '4fdbd86bfa8ecb8ca319ec7166c13cb4878cc742b96083fd3ffc678114b78cf9',
    'cldr-en.json': 'a0ded1059408afc65bef09d1101799428bcc2ec50d62101907c013fb40c31d43',
    'cldr-extension.json': 'feeab5e5e60c2c4ae3dc146386adea7ff8e1849b461773f54ae68f0087169c70',
    'cldr-tree.json': '65b2c5a63caddce190044b1dbceed9cbcdbf8cf2a3273f63a4f2def6622d9eb3',
}
ENGLISH_SOURCE_PATHS = {
    'cldr-LanguageNames.php': 'includes/LanguageNames.php',
    'cldr-Hooks.php': 'includes/Hooks.php',
    'cldr-en.json': 'i18n/LanguageNames/en.json',
    'cldr-extension.json': 'extension.json',
}


FJ_SOURCE_PROFILE = 'cldr-a37b-fj-en-v1'
FJ_CLDR_COMMIT = 'a37b26a64b0dea550b8c9ac6571789ad630d8bb0'
FJ_CLDR_TREE = '5b67c3a63753dcec7654487da3f812c735ca9b42'
FJ_CLDR_COMMIT_URL = 'https://api.github.com/repos/wikimedia/mediawiki-extensions-cldr/commits/wmf%2F1.48.0-wmf.6'
FJ_SOURCE_PINS = {
    **ENGLISH_SOURCE_PINS,
    'cldr-en.json': '8a08836983374f550f8ed96216aef7261c9ceae682781e89dd75b43556184bdc',
    'cldr-tree.json': '671b99a053ca971b195d22d0bce1ffb983d1fc3de2d9e2059c6b2acb8d681cda',
    'cldr-commit.json': 'b4dfe0d2cd720ec63904a1cee47e86c704591f6a52cb910552b890f04162afeb',
}
FJ_SOURCE_PATHS = {**ENGLISH_SOURCE_PATHS, 'cldr-commit.json': None}

# Independently retrieved GD and Cherokee API/core/extension tuples. These
# seven files at this exact core match the reviewed FJ behavior byte-for-byte;
# no other core revision or display-language tuple is admitted by this review.
GD_CHR_CORE = '0166e5e0b2b36580c0e973edc627ca5436b8d51f'
GD_CHR_CORE_PINS = {
    'ApiQueryLanguageinfo.php': '3f37142b0d676c68b1cac50fd510ac039ff52de186388b92083428e445fe3e96',
    'ApiQuerySiteinfo.php': 'c940c5a88f83d8c18e2844ff5886095c34c8f9b5dc6db657e1963b1d9723d38f',
    'LanguageCode.php': '17962f89468aa25369f126cc7a4edd8c074cb73497c8d4de77e8cbb04858d60d',
    'Names.php': '0b0c62791924c139d7d476530c2ad9a58d053c0f34e1195595b0c2e43776b11f',
    'LanguageNameUtils.php': '2dc72ee00d7df558f80ec4ef66c1b3665d006989ad63b26702c63372efa4252a',
    'LanguageFallback.php': 'ce6508ec338120c6d86f25681ec8f0a1f43ded08ac967507ba4c100aa497d4ed',
    'LocalisationCache.php': 'b33f60a6e21a0550c59b7bc00a4d03803025f3eb99c242674a9672b03c12d459',
}
GD_SOURCE_PROFILE = 'cldr-a37b-gd-en-core0166-v1'
CHR_SOURCE_PROFILE = 'cldr-a37b-chr-en-core0166-v1'
GD_CHR_PROFILES = {GD_SOURCE_PROFILE: 'gd', CHR_SOURCE_PROFILE: 'chr'}
GD_CHR_CLDR_COMMIT = 'a37b26a64b0dea550b8c9ac6571789ad630d8bb0'
GD_CHR_CLDR_TREE = '5b67c3a63753dcec7654487da3f812c735ca9b42'
GD_CHR_SCRIBUNTO_COMMIT = '950d27e5449c1197a4728ec7984441a2ec9cd0d8'
GD_CHR_SOURCE_PINS = {
    **ENGLISH_SOURCE_PINS,
    'cldr-en.json': '8a08836983374f550f8ed96216aef7261c9ceae682781e89dd75b43556184bdc',
    'cldr-tree.json': '671b99a053ca971b195d22d0bce1ffb983d1fc3de2d9e2059c6b2acb8d681cda',
    'cldr-commit.json': '9c4caa3bb2af41254e9156e1ced072e255bfec3dbb876fdd340fa02828ea45d5',
    'mw.language.lua': 'f3623631bc6d5a33b936292ef40f8ad9028dded3466d4ecce701262a97ddbb83',
}
GD_CHR_LOCALE_PINS = {
    'gd': 'beb57c8d9825d5cbfad09980317a755b1ecc93213ae537adfe8296dc2fb296d1',
    'chr': '005f6ad76cace58da89275ad889200c767cc8b1322fe27fb679941105ceba424',
}
SCRIBUNTO_RECEIPTS = 'scribunto-source-receipts.json'
GD_CHR_SCRIBUNTO_PATHS = {
    'LanguageLibrary.php': 'includes/Engines/LuaCommon/LanguageLibrary.php',
    'mw.language.lua': 'includes/Engines/LuaCommon/lualib/mw.language.lua',
}


TT_CORE = '2cc57e980dd9a87e4317e8bc149645123deaaed3'
TT_SCRIBUNTO_PATH = 'includes/Engines/LuaCommon/LanguageLibrary.php'
TT_DEPLOYMENT_OBSERVATION = 'tt-deployment-source-observation01.json'
TT_SOURCE_PROFILE = 'cldr-a37b-tt-en-tt-v1'
TT_SOURCE_PINS = {
    **FJ_SOURCE_PINS,
    'cldr-tt.json': '41ffd2a1999c2c0300e5dc13b07232d6f0a34d0ae0ca045ad0e9c937b713c6ed',
    'cldr-ru.json': '843b4f93600c0a448b252e64b98756c069e8559025d65e7e6f9290ec9461682b',
}
TT_SOURCE_PATHS = {
    **FJ_SOURCE_PATHS,
    'cldr-tt.json': 'i18n/LanguageNames/tt.json',
    'cldr-ru.json': 'i18n/LanguageNames/ru.json',
}
TT_CURRENT_CORE = 'f74cd9c2a46b176e91f3d374c5860a1cc7942974'
TT_CURRENT_SOURCE_PROFILE = 'cldr-a37b-tt-en-tt-v1-f74cd9'
# Each profile binds its own deployed core, Scribunto revision and source observation.
TT_PROFILES = {
    TT_SOURCE_PROFILE: (TT_CORE, 'ce115abd8ef15beb000c375d54a3137b4e56c52b',
                        'b31b226dc774d60dc9e2694efbf2b5fa51b2c4a4bdf0016c2d65a8359cfc9bbd'),
    TT_CURRENT_SOURCE_PROFILE: (TT_CURRENT_CORE, '950d27e5449c1197a4728ec7984441a2ec9cd0d8',
                                'ab901f53489b9f8f2410c3de153e7cba9a22b3ca9363bac653156f67b2bab36f'),
}
TT_CORES = tuple(row[0] for row in TT_PROFILES.values())
TT_NAMESPACE_SHA256 = '3fc3fced067d56b1189b30365748b7282d5e773c11b8bfe2a6ae6ae421388de0'

GV_CORE = '6f6f13ea53ad573e23fd4b1bad51773039f18b5a'
GV_SOURCE_PROFILE = 'cldr-a37b-gv-core6f6f13-v1'
GV_NAMESPACE_SHA256 = '0108c61ae876d73ab9ae01a63e448f83441eb9ed595b536c038726dae00bd464'
# Content language plus all explicit #language display arguments in the dated index.
GV_DISPLAYS = ('ar', 'de', 'en', 'eo', 'es', 'fr', 'gv', 'he', 'hi', 'it', 'ru', 'zh')
GV_ABSENT_LOCALES = ('zh', 'zh-cn', 'zh-hk', 'zh-tw')
GV_LOCALE_PINS = {
    'cldr-ar.json': 'cde1f611e056c6ec152186b33f395662332508d79547595d2aee23f14827a116',
    'cldr-de.json': '7b8acca7b31cf3f3384a706f0691104467b3cd655875580d5df6905f5b6a0209',
    'cldr-eo.json': '89106906e057915089cccbf3ca01fd8559222cefbb1444e49fe8855ceb1bdd5b',
    'cldr-es.json': '3462b5a9ac2f229bfdd13a1c0f17a7bcd25740e58fcc2452caf4995b973a1ab6',
    'cldr-fr.json': 'cb26dda6819e621a11cd70bcfc616baff8822d339ac400a8f3213f46b2ce24ea',
    'cldr-gv.json': '3a91598c3a3e915038a7a60028eaa1bf6367cc83670d2588204e1c9d66d8f70a',
    'cldr-he.json': 'd29321c663710f21039c0990a7981742f0f137d0285ebcf4d5f0f023140c20a5',
    'cldr-hi.json': '284800d0b3185f9e81262597f9ebd528b232e1562b331b876908dadb6a38c768',
    'cldr-it.json': '4cb2be6686c956a30bae9c33cc3d82cc9daa3e8c6677450651ca210dbe8ad579',
    'cldr-ru.json': '843b4f93600c0a448b252e64b98756c069e8559025d65e7e6f9290ec9461682b',
    'cldr-zh-hans.json': '89e865a3a03e487d35b5803dfb49ebff9d059b4fdb0f5e6d7a9df21f0dddd9c6',
    'cldr-zh-hant.json': '2ee0c90191153410617cb2760992a438beebb6eb5c21258b019ba73b24061691',
}
# The seven core files, Scribunto library and CLDR implementation match the
# reviewed GD/CHR sources byte for byte. The locale data and commits differ.
VEC_CORE = '1926376d4a1eb25801d603d6df59268826efd4bb'
VEC_NAMESPACE_SHA256 = 'b2cfb820198a1b985ee1a03eee91c665577e08b0dffe9e997a2b8b41184a993e'
VEC_SOURCE_PROFILE = 'cldr-71d6-it-vec-core1926-v1'
VEC_CLDR_COMMIT = '71d6e5872ce7b54cf4620a8312ef44ac4b026db6'
VEC_CLDR_TREE = '10b1d0e920b1dbd0ddb2a17f52b1f6e7ba4531aa'
VEC_SCRIBUNTO_COMMIT = 'cd605dc74041faedf9658e913a0b9c1d4e0ae39f'
VEC_SOURCE_PINS = {
    **GD_CHR_SOURCE_PINS,
    'cldr-commit.json': '6e2bd9bbfbf7a15fb8dd75333c68177f529250f8d5276579de4cfad2b219158c',
    'cldr-tree.json': '38344a9cc88215d1170dc8ff50df02c2506ad1c49f8cde689a1e272e378f0223',
    'cldr-en.json': '9cff0522eaaac2fac072f2ecba2daf3876ed33bff4c449ddb8e29b29bf03263b',
    'cldr-it.json': '4cb2be6686c956a30bae9c33cc3d82cc9daa3e8c6677450651ca210dbe8ad579',
    'cldr-vec.json': 'ca0f3481604be12690ef46d6c76fe98c1d5df67dd63dc076db4213458e91a4f8',
}
FJ_1926_SOURCE_PROFILE = 'cldr-71d6-fj-en-core1926-v1'
FJ_1926_NAMESPACE_SHA256 = '754e3527169b7eeb2cbb7a55df940938da00130ab8a8dc9c0584e009e03104a5'
SW_1926_SOURCE_PROFILE = 'cldr-71d6-sw-en-core1926-v1'
SW_1926_NAMESPACE_SHA256 = '4492e2dfe05a13eab3be6b748b951d0e38fe7a776295f95de6f46a4c6cabc5db'
BLK_1926_SOURCE_PROFILE = 'cldr-71d6-blk-my-en-core1926-v1'
BLK_1926_NAMESPACE_SHA256 = '997a5fc74c7a99a45e7cdfc7d00c5d568bad35c3a672fdc694c3c3779bbf287b'
CA_1926_SOURCE_PROFILE = 'cldr-71d6-ca-en-core1926-v1'
CA_1926_NAMESPACE_SHA256 = '499f0af11287f3b4bd4bae94d171bad22118d45ea069cd43c1743cd5b76b8483'
CORE_1926_EDITIONS = {BLK_1926_SOURCE_PROFILE: ('blkwiktionary', 'blk', BLK_1926_NAMESPACE_SHA256),
                      CA_1926_SOURCE_PROFILE: ('cawiktionary', 'ca', CA_1926_NAMESPACE_SHA256),
                      SW_1926_SOURCE_PROFILE: ('swwiktionary', 'sw', SW_1926_NAMESPACE_SHA256),
                      VEC_SOURCE_PROFILE: ('vecwiktionary', 'vec', VEC_NAMESPACE_SHA256),
                      FJ_1926_SOURCE_PROFILE: ('fjwiktionary', 'fj', FJ_1926_NAMESPACE_SHA256)}
DEPLOYED_EXTENSION_PROFILES = (*GD_CHR_PROFILES, GV_SOURCE_PROFILE, *CORE_1926_EDITIONS)


def explicit_source_profile(profile):
    if profile in CORE_1926_EDITIONS:
        if profile in (SW_1926_SOURCE_PROFILE, CA_1926_SOURCE_PROFILE):
            locale = CORE_1926_EDITIONS[profile][1]
            pins = {'sw': '5e2c7b2de1ab35431e62ad32aed5bfef4d7a151f516645cb613d135ed2b3656f'} if locale == 'sw' else {
                'ca': '8227a6185dc87f99224fa65e71aee45c729e37c62df5528a0b95c93790ea44f8',
                'oc': '7133c53f4586fe399d179fe45ab37b4271d0de1143c5a806cb2023f67c3c2916'}
            return (VEC_CORE, [locale], VEC_CLDR_COMMIT, ('en', *pins),
                    {**VEC_SOURCE_PINS, **{f'cldr-{code}.json': digest for code, digest in pins.items()}},
                    {**ENGLISH_SOURCE_PATHS, 'cldr-commit.json': None,
                     **{f'cldr-{code}.json': f'i18n/LanguageNames/{code}.json' for code in ('it', 'vec', *pins)}})
        if profile == BLK_1926_SOURCE_PROFILE:
            return (VEC_CORE, ['blk'], VEC_CLDR_COMMIT, ('en', 'my'),
                    {**VEC_SOURCE_PINS, 'cldr-my.json': '862cc549deaa33739cda4e009c1c54838291525ed53064d48d5139a6246ff623'},
                    {**ENGLISH_SOURCE_PATHS, 'cldr-commit.json': None,
                     'cldr-it.json': 'i18n/LanguageNames/it.json', 'cldr-vec.json': 'i18n/LanguageNames/vec.json',
                     'cldr-my.json': 'i18n/LanguageNames/my.json'})
        # The same complete CLDR receipt inventory is verified for both editions.
        # Only the selected locale tables participate in fallback derivation.
        displays, locales = (['fj'], ('en',)) if profile == FJ_1926_SOURCE_PROFILE else (['it', 'vec'], ('en', 'it', 'vec'))
        return (VEC_CORE, displays, VEC_CLDR_COMMIT, locales, VEC_SOURCE_PINS,
                {**ENGLISH_SOURCE_PATHS, 'cldr-commit.json': None,
                 'cldr-it.json': 'i18n/LanguageNames/it.json', 'cldr-vec.json': 'i18n/LanguageNames/vec.json'})
    if profile == GV_SOURCE_PROFILE:
        locales = tuple(name[5:-5] for name in GV_LOCALE_PINS)
        paths = {name: 'i18n/LanguageNames/' + name[5:] for name in GV_LOCALE_PINS}
        return (GV_CORE, list(GV_DISPLAYS), GD_CHR_CLDR_COMMIT, ('en', *locales),
                {**GD_CHR_SOURCE_PINS, **GV_LOCALE_PINS},
                {**ENGLISH_SOURCE_PATHS, 'cldr-commit.json': None, **paths})
    if profile in TT_PROFILES:
        return TT_PROFILES[profile][0], ['en', 'tt'], FJ_CLDR_COMMIT, ('en', 'tt', 'ru'), TT_SOURCE_PINS, TT_SOURCE_PATHS
    if profile in GD_CHR_PROFILES:
        language = GD_CHR_PROFILES[profile]
        locale = 'cldr-' + language + '.json'
        return (GD_CHR_CORE, [language], GD_CHR_CLDR_COMMIT, ('en', language),
                {**GD_CHR_SOURCE_PINS, locale: GD_CHR_LOCALE_PINS[language]},
                {**ENGLISH_SOURCE_PATHS, 'cldr-commit.json': None,
                 locale: 'i18n/LanguageNames/' + language + '.json'})
    if profile == FJ_SOURCE_PROFILE:
        return FJ_CORE, ['fj'], FJ_CLDR_COMMIT, ('en',), FJ_SOURCE_PINS, FJ_SOURCE_PATHS
    if profile == ITALIAN_SOURCE_PROFILE:
        return CURRENT_CORE, ['it'], ITALIAN_CLDR_COMMIT, ('en', 'it'), ITALIAN_SOURCE_PINS, ITALIAN_SOURCE_PATHS
    if profile == ENGLISH_SOURCE_PROFILE:
        return ENGLISH_CORE, ['en'], ENGLISH_CLDR_COMMIT, ('en',), ENGLISH_SOURCE_PINS, ENGLISH_SOURCE_PATHS
    raise ValueError('Unreviewed explicit language-name source profile')


def name_source_config(config):
    fields = {'name_source_profile', 'name_source_profile_scope'} & set(config)
    if not fields:
        if config.get('core') in (ENGLISH_CORE, FJ_CORE, GD_CHR_CORE, GV_CORE, VEC_CORE, *TT_CORES):
            raise ValueError('Reviewed current core requires its explicit language-name source profile')
        return None
    core, languages, *_ = explicit_source_profile(config.get('name_source_profile'))
    if config.get('name_source_profile') in CORE_1926_EDITIONS:
        wiki, language, namespace = CORE_1926_EDITIONS[config['name_source_profile']]
        if (config.get('wiki'), config.get('date'), config.get('content_language'),
                config.get('namespace_registry_sha256')) != (wiki, '20261001', language, namespace):
            raise ValueError('Language-name source profile requires its edition, date and namespace')
    if config.get('name_source_profile') == GV_SOURCE_PROFILE and (
            config.get('wiki'), config.get('date'), config.get('content_language'),
            config.get('namespace_registry_sha256')) != ('gvwiktionary', '20261001', 'gv', GV_NAMESPACE_SHA256):
        raise ValueError('Manx language-name source profile requires its edition, date and namespace')
    if config.get('name_source_profile') in TT_PROFILES and (
            config.get('wiki'), config.get('date'), config.get('content_language'),
            config.get('namespace_registry_sha256')) != ('ttwiktionary', '20261001', 'tt', TT_NAMESPACE_SHA256):
        raise ValueError('TT language-name source profile requires its edition, date and namespace')
    if config.get('name_source_profile') in GD_CHR_PROFILES:
        language = GD_CHR_PROFILES[config['name_source_profile']]
        if config.get('wiki') != language + 'wiktionary' or config.get('content_language') != language:
            raise ValueError('Explicit language-name source edition differs')
    if (fields != {'name_source_profile', 'name_source_profile_scope'}
            or config['name_source_profile_scope'] != NAME_SOURCE_SCOPE
            or config.get('core') != core or config.get('languages') != languages):
        raise ValueError('Unreviewed explicit language-name source profile')
    return config['name_source_profile']


def select_name_source(config, profile):
    if profile is not None:
        config = {**config, 'name_source_profile': profile, 'name_source_profile_scope': NAME_SOURCE_SCOPE}
    name_source_config(config)
    return config


def explicit_source_tables(root, prefix, sources, profile):
    _, _, commit, locales, _, paths = explicit_source_profile(profile)
    tree = evidence.decode(sources['cldr-tree.json'])
    fj_or_tt = profile == FJ_SOURCE_PROFILE or profile in TT_PROFILES
    expected_tree = FJ_CLDR_TREE if fj_or_tt else commit
    if profile in DEPLOYED_EXTENSION_PROFILES:
        expected_tree = VEC_CLDR_TREE if profile in CORE_1926_EDITIONS else GD_CHR_CLDR_TREE
        commit_record = evidence.decode(sources['cldr-commit.json'])
        if (commit_record.get('sha') != commit
                or commit_record.get('tree', {}).get('sha') != expected_tree):
            raise ValueError('Reviewed CLDR commit/tree identity differs')
    if fj_or_tt:
        commit_record = evidence.decode(sources['cldr-commit.json'])
        if (commit_record.get('sha') != commit
                or commit_record.get('commit', {}).get('tree', {}).get('sha') != expected_tree):
            raise ValueError('Reviewed CLDR commit/tree identity differs')
    if (tree.get('sha') != expected_tree or tree.get('truncated') is not False
            or not isinstance(tree.get('tree'), list)):
        raise ValueError('Incomplete reviewed CLDR source tree')
    absent_locale = 'tt-cyrl' if profile in TT_PROFILES else 'fj'
    absent_locales = GV_ABSENT_LOCALES if profile == GV_SOURCE_PROFILE else ((absent_locale,) if fj_or_tt else ())
    if profile in (FJ_1926_SOURCE_PROFILE, BLK_1926_SOURCE_PROFILE):
        absent_locales = (CORE_1926_EDITIONS[profile][1],)
    for locale in absent_locales:
        if any(row.get('path') == f'i18n/LanguageNames/{locale}.json' for row in tree['tree']):
            raise ValueError(f'{locale.upper()} CLDR locale absence not established')
    blobs = {row['path']: row for row in tree['tree'] if row.get('type') == 'blob'}
    raw = evidence.small(root / (prefix + CLDR_RECEIPTS), MAX_MANIFEST)
    record = evidence.decode(raw)
    expected = {**paths, 'cldr-tree.json': None}
    rows = record.get('sources') if isinstance(record, dict) else None
    if (not isinstance(record, dict) or record.get('commit') != commit
            or not isinstance(rows, list) or len(rows) != len(expected)):
        raise ValueError('Incomplete reviewed CLDR source receipts')
    found = set()
    for row in rows:
        name = row.get('file') if isinstance(row, dict) else None
        if name not in expected or name in found:
            raise ValueError('Unexpected or duplicate CLDR source role')
        path = expected[name]
        url = (f'https://raw.githubusercontent.com/wikimedia/mediawiki-extensions-cldr/{commit}/{path}'
               if path else f'https://api.github.com/repos/wikimedia/mediawiki-extensions-cldr/git/trees/{expected_tree}?recursive=1')
        if name == 'cldr-commit.json' and fj_or_tt:
            url = FJ_CLDR_COMMIT_URL
        if name == 'cldr-commit.json' and profile in DEPLOYED_EXTENSION_PROFILES:
            url = f'https://api.github.com/repos/wikimedia/mediawiki-extensions-cldr/git/commits/{commit}'
        body = sources[name]
        if (row.get('source_path') != path or row.get('url') != url or row.get('status') != 200
                or row.get('bytes') != len(body) or row.get('sha256') != evidence.digest(body)):
            raise ValueError('Reviewed CLDR source receipt differs')
        if path:
            blob = blobs.get(path, {})
            if (blob.get('size') != len(body) or blob.get('sha') != hashlib.sha1(
                    b'blob ' + str(len(body)).encode() + b'\0' + body).hexdigest()):
                raise ValueError('Reviewed CLDR Git blob differs')
        found.add(name)
    sources[CLDR_RECEIPTS] = raw
    tables = {}
    for locale in locales:
        data = evidence.decode(sources['cldr-' + locale + '.json'])
        if not isinstance(data, dict):
            raise ValueError('Invalid complete CLDR locale table')
        table = {}
        for key, value in data.items():
            if not key.startswith('cldr-language-name-'):
                continue
            # Exact LanguageNames::loadLanguage PHP truthiness/filtering.
            if value in (None, False, '', '0', '-'):
                continue
            language = key[19:]
            if not code(language) or not text(value):
                raise ValueError('Invalid complete CLDR name row')
            table[language] = value
        tables[locale] = table
    for locale in absent_locales:
        # Complete pinned tree proves no locale file; loadLanguage returns [].
        tables[locale] = {}
    return tables


def core_revision(value):
    if not isinstance(value, str) or value not in (*CORE_TREE_SHA256, CURRENT_CORE, ENGLISH_CORE, FJ_CORE, GD_CHR_CORE, GV_CORE, VEC_CORE, *TT_CORES):
        raise ValueError('Unreviewed core source revision')
    return value


def code(value):
    return isinstance(value, str) and re.fullmatch(r'[a-z0-9-]{2,128}', value) is not None


def text(value):
    return isinstance(value, str) and 0 < len(value.encode('utf-8')) <= 4096 and '\0' not in value


def escaped(value):
    return value.replace('\\', '\\\\').replace('\t', '\\t').replace('\n', '\\n').replace('\r', '\\r')


def namespace_identity(raw, wiki, date):
    lines = raw.decode('utf-8').splitlines()
    if (len(lines) < 4 or lines[:3] != ['# wikidict-namespace-registry-v1',
            '# wiki\t' + wiki, '# dump-date\t' + date]
            or not lines[3].startswith('# content-language\t')):
        raise ValueError('Namespace registry identity mismatch')
    language = lines[3].split('\t', 1)[1]
    if not code(language):
        raise ValueError('Invalid content language')
    return language


def primary_contract(root, prefix='', core=CORE, name_source_profile=None):
    core = core_revision(core)
    pins = SOURCE_PINS if core not in (CURRENT_CORE, ENGLISH_CORE, FJ_CORE, *TT_CORES) else {**SOURCE_PINS, **CURRENT_CORE_OVERRIDES}
    if core == VEC_CORE:
        if name_source_profile not in CORE_1926_EDITIONS:
            raise ValueError('Reviewed core 1926 requires its explicit language-name source profile')
        pins = {**SOURCE_PINS, **GD_CHR_CORE_PINS}
    if core == GV_CORE:
        if name_source_profile != GV_SOURCE_PROFILE:
            raise ValueError('Reviewed Manx core requires its explicit language-name source profile')
        # All seven source bytes matched independently at this deployment revision.
        pins = {**SOURCE_PINS, **GD_CHR_CORE_PINS}
    if core == GD_CHR_CORE:
        if name_source_profile not in GD_CHR_PROFILES:
            raise ValueError('Reviewed GD/CHR core requires its explicit language-name source profile')
        pins = {**SOURCE_PINS, **GD_CHR_CORE_PINS}
    if core in TT_CORES and name_source_profile not in TT_PROFILES:
        raise ValueError('Reviewed TT core requires its explicit language-name source profile')
    if core in (FJ_CORE, *TT_CORES):
        pins = {**pins, **ENGLISH_CORE_OVERRIDES, **FJ_CORE_OVERRIDES}
    if core == ENGLISH_CORE:
        if name_source_profile != ENGLISH_SOURCE_PROFILE:
            raise ValueError('Reviewed English core requires its explicit language-name source profile')
        pins = {**pins, **ENGLISH_CORE_OVERRIDES}
    if name_source_profile is not None:
        profile_core, _, _, _, profile_pins, _ = explicit_source_profile(name_source_profile)
        if core != profile_core:
            raise ValueError('Unreviewed primary language-name source profile')
        pins = {name: digest for name, digest in pins.items()
                if name not in ('cldr-ar.json', 'cldr-en.json', 'cldr-catalog.json')}
        pins.update(profile_pins)
    sources = {}
    for name, digest in pins.items():
        raw = evidence.small(root / (prefix + name), MAX_SOURCE)
        if evidence.digest(raw) != digest:
            raise ValueError('Unreviewed primary source: ' + name)
        sources[name] = raw
    if core in (CURRENT_CORE, ENGLISH_CORE, FJ_CORE, GD_CHR_CORE, GV_CORE, VEC_CORE, *TT_CORES):
        raw = evidence.small(root / (prefix + CORE_RECEIPTS), MAX_MANIFEST)
        record = evidence.decode(raw)
        source_paths = CORE_SOURCE_PATHS
        scribunto = None
        if name_source_profile in TT_PROFILES:
            _, scribunto, observation_sha = TT_PROFILES[name_source_profile]
            observation = evidence.small(root / (prefix + TT_DEPLOYMENT_OBSERVATION), MAX_MANIFEST)
            if evidence.digest(observation) != observation_sha:
                raise ValueError('Reviewed TT deployment and site-info source observation differs')
            sources[TT_DEPLOYMENT_OBSERVATION] = observation
            # TT's independently pinned deployment receipt supplies ApiQuerySiteinfo.php.
            source_paths = {name: path for name, path in CORE_SOURCE_PATHS.items() if name != 'ApiQuerySiteinfo.php'}
            source_paths['LanguageLibrary.php'] = TT_SCRIBUNTO_PATH
            if not isinstance(record, dict) or record.get('scribunto') != scribunto:
                raise ValueError('Reviewed TT Scribunto revision differs')
        rows = record.get('sources') if isinstance(record, dict) else None
        if (not isinstance(record, dict) or record.get('core') != core or not isinstance(rows, list)
                or len(rows) != len(source_paths)):
            raise ValueError('Incomplete reviewed core source receipts')
        found = set()
        for row in rows:
            name = row.get('file') if isinstance(row, dict) else None
            if name not in source_paths or name in found:
                raise ValueError('Unexpected or duplicate core source role')
            path = source_paths[name]
            url = f'https://raw.githubusercontent.com/wikimedia/mediawiki/{core}/{path}'
            if scribunto is not None and name == 'LanguageLibrary.php':
                url = f'https://raw.githubusercontent.com/wikimedia/mediawiki-extensions-Scribunto/{scribunto}/{path}'
            if (row.get('source_path') != path or row.get('status') != 200
                    or row.get('url') != url
                    or row.get('bytes') != len(sources[name]) or row.get('sha256') != pins[name]):
                raise ValueError('Reviewed core source receipt differs')
            found.add(name)
        sources[CORE_RECEIPTS] = raw
    if name_source_profile in DEPLOYED_EXTENSION_PROFILES:
        scribunto = VEC_SCRIBUNTO_COMMIT if name_source_profile in CORE_1926_EDITIONS else GD_CHR_SCRIBUNTO_COMMIT
        raw = evidence.small(root / (prefix + SCRIBUNTO_RECEIPTS), MAX_MANIFEST)
        record = evidence.decode(raw)
        rows = record.get('sources') if isinstance(record, dict) else None
        if (not isinstance(record, dict) or record.get('commit') != scribunto
                or not isinstance(rows, list) or len(rows) != len(GD_CHR_SCRIBUNTO_PATHS)):
            raise ValueError('Incomplete reviewed Scribunto source receipts')
        found = set()
        for row in rows:
            name = row.get('file') if isinstance(row, dict) else None
            if name not in GD_CHR_SCRIBUNTO_PATHS or name in found:
                raise ValueError('Unexpected or duplicate Scribunto source role')
            path = GD_CHR_SCRIBUNTO_PATHS[name]
            if (row.get('source_path') != path or row.get('status') != 200
                    or row.get('url') != f'https://raw.githubusercontent.com/wikimedia/mediawiki-extensions-Scribunto/{scribunto}/{path}'
                    or row.get('bytes') != len(sources[name]) or row.get('sha256') != pins[name]):
                raise ValueError('Reviewed Scribunto source receipt differs')
            found.add(name)
        sources[SCRIBUNTO_RECEIPTS] = raw
    source = sources['LanguageCode.php'].decode()
    def mapping(name):
        block = source.split('private const ' + name + ' = [', 1)[1].split('\n\t];', 1)[0]
        return dict(re.findall(r"'([^']+)'\s*=>\s*'([^']+)'", block))
    deprecated = mapping('DEPRECATED_LANGUAGE_CODE_MAPPING')
    aliases = {external.lower(): internal for internal, external in
               mapping('NON_STANDARD_LANGUAGE_CODE_MAPPING').items()}
    aliases.update(deprecated)
    aliases = {key: deprecated.get(value, value) for key, value in aliases.items()}
    tables = (explicit_source_tables(root, prefix, sources, name_source_profile) if name_source_profile else
              source_catalog(sources['cldr-catalog.json']))
    return sources, aliases, tables


@lru_cache(maxsize=1)
def source_catalog(raw):
    # The caller re-hashes the complete source bytes before this parse cache.
    value = evidence.decode(raw)
    if (value.get('schema') != 'wikidict.cldr-language-names-source.v1'
            or value.get('commit') != 'bd57961ea538f51f992d911705bdd2b8ff666fe9'
            or not isinstance(value.get('tables'), dict) or 'en' not in value['tables']):
        raise ValueError('Invalid pinned CLDR catalog')
    tables = {}
    for locale, rows in value['tables'].items():
        # CLDR loadLanguage rejects non-built-in locale codes before reading
        # their files. Keep their raw catalog evidence without using the rows.
        if not code(locale):
            continue
        if locale == 'qqq' or not isinstance(rows, dict):
            raise ValueError('Invalid CLDR locale')
        if any(not code(k) or not text(v) or v == '-' for k, v in rows.items()):
            raise ValueError('Invalid CLDR language-name row')
        tables[locale] = rows
    return tables


DIRECTION_PROFILE = 'core-unsupported-en-v1'
EXTRA_DIRECTION_CODES = frozenset(('rmq', 'rmq-x-ca', 'rmq-x-es', 'roa-oca'))
DIRECTION_SOURCE_PINS = {
    'core-tree.json': 'df249a63ff3115609f85cdd74fee3051265f7a2b41a6a2eb7005f8e107f6d0c4',
    'wmf-config-tree.json': 'f82c56aaf86e39f2ccbd70749f834634d084f0179694bff584bea44c88d5e46a',
    'wmf-config-catalog.json': '8f632ab532524ffc83b2e22ed5b1f8647cbaa2b30f83b2211d50d83833b85955',
    'LanguageFactory.php': '26f2e1af27aee67c3e0bc898e5e1dcb9de413515530ddc313ee0d5bde4bc0bd0',
    'Language.php': '8ad4709d4e5dfa37f5dbf8b46c7108e62e2a1559ccce2ff4bda6a3281a1528cf',
    'MessagesEn.php': '72096aaf66242dd6a6ba5817c3ef8bcb0e536aabb55c153c7c6be5fdaba80fa8',
    'MainConfigSchema.php': '3431088101d64e88c2da66453929f942b72b6e7fc540ecb289a21015cd97848a',
    'mw.language.lua': 'f3623631bc6d5a33b936292ef40f8ad9028dded3466d4ecce701262a97ddbb83',
}


def extra_direction_codes(values):
    # Capture normalizes CLI arguments first; offline verification requires this
    # exact representation so omissions, duplicates and changed requests fail.
    if (not isinstance(values, list) or any(not isinstance(x, str) for x in values)
            or values != sorted(set(values)) or not set(values) <= EXTRA_DIRECTION_CODES):
        raise ValueError('Unreviewed or noncanonical extra direction codes')
    return values


def public_direction_config(sources):
    # Source-profile provenance, not an assertion of an API-observed deployed
    # configuration revision. Preserve the complete public configuration proof.
    commit = 'cb5a4a08978a7c8a180837d8236afe616c619bf8'
    tree = evidence.decode(sources['wmf-config-tree.json'])
    catalog = evidence.decode(sources['wmf-config-catalog.json'])
    if (not isinstance(tree, dict) or tree.get('sha') != commit
            or tree.get('truncated') is not False or not isinstance(tree.get('tree'), list)
            or not isinstance(catalog, dict)
            or catalog.get('schema') != 'wikidict.wmf-config-php-source.v1'
            or catalog.get('commit') != commit or not isinstance(catalog.get('records'), list)):
        raise ValueError('Incomplete public configuration source proof')
    expected = {}
    for entry in tree['tree']:
        if not isinstance(entry, dict) or not isinstance(entry.get('path'), str):
            raise ValueError('Invalid configuration source tree')
        path = entry['path']
        if entry.get('type') == 'blob' and path.endswith('.php') and not path.startswith(('tests/', 'docroot/')):
            if path in expected:
                raise ValueError('Duplicate configuration source path')
            expected[path] = entry['sha']
    found = set()
    for row in catalog['records']:
        if (not isinstance(row, dict) or row.get('path') not in expected
                or row['path'] in found or not isinstance(row.get('source'), str)):
            raise ValueError('Invalid or duplicate configuration source record')
        raw = row['source'].encode('utf-8')
        blob = hashlib.sha1(b'blob ' + str(len(raw)).encode() + b'\0' + raw).hexdigest()
        if (len(raw) != row.get('bytes') or evidence.digest(raw) != row.get('sha256')
                or blob != row.get('blob_sha1') or blob != expected[row['path']]):
            raise ValueError('Configuration source identity differs')
        if 'DummyLanguageCodes' in row['source'] or 'ExtraLanguageCodes' in row['source']:
            raise ValueError('Public configuration may override direction language mapping')
        found.add(row['path'])
    if found != set(expected):
        raise ValueError('Incomplete public configuration PHP inventory')


def extra_direction_contract(root, values, aliases, prefix='', core=CORE):
    core = core_revision(core)
    values = extra_direction_codes(values)
    if not values:
        return {}, {}
    if core not in CORE_TREE_SHA256:
        raise ValueError('Extra directions require a reviewed tree for the selected core')
    if root is None:
        raise ValueError('Extra directions require pinned primary source evidence')
    sources = {}
    pins = DIRECTION_SOURCE_PINS
    if core != CORE:
        pins = {**pins, 'core-tree.json': CORE_TREE_SHA256[core]}
    for name, digest in pins.items():
        raw = evidence.small(root / (prefix + name), MAX_SOURCE)
        if evidence.digest(raw) != digest:
            raise ValueError('Unreviewed direction primary source: ' + name)
        sources[name] = raw
    public_direction_config(sources)
    tree = evidence.decode(sources['core-tree.json'])
    if (not isinstance(tree, dict) or tree.get('sha') != core
            or tree.get('truncated') is not False or not isinstance(tree.get('tree'), list)):
        raise ValueError('Incomplete pinned core tree for extra directions')
    paths = set()
    for entry in tree['tree']:
        if not isinstance(entry, dict) or not isinstance(entry.get('path'), str):
            raise ValueError('Invalid pinned core tree entry')
        paths.add(entry['path'])
    for language in values:
        suffix = language[0].upper() + language[1:].replace('-', '_')
        candidates = (
            'includes/Languages/Language' + suffix + '.php',
            'languages/messages/Messages' + suffix + '.php',
            'languages/i18n/' + language + '.json',
        )
        if language in aliases or any(path in paths for path in candidates):
            raise ValueError('Extra direction language has unaudited core support: ' + language)
    # The pinned public configuration has no language-code mapping override.
    # This is explicitly source-derived, not a measured deployed config hash.
    # The exact pinned PHP/Lua chain proves absent core localization shallow-
    # falls to English, whose rtl is false. No inference from API omission,
    # subtags, scripts, or an arbitrary unknown-language default is used.
    return sources, {language: 'ltr' for language in values}


def merge_extra_directions(directions, derived):
    if derived and directions.get('en') != 'ltr':
        raise ValueError('API English direction conflicts with pinned fallback proof')
    if set(directions) & set(derived):
        raise ValueError('Source-derived direction overlaps an API or alias direction')
    return {**directions, **derived}

def direction_config(config):
    optional = {'extra_direction_codes', 'direction_profile'} & set(config)
    if not optional:
        return []
    if (optional != {'extra_direction_codes', 'direction_profile'}
            or config['direction_profile'] != DIRECTION_PROFILE
            or not config['extra_direction_codes']):
        raise ValueError('Incomplete or unreviewed direction profile')
    return extra_direction_codes(config['extra_direction_codes'])


def direction_provenance(derived):
    return 'current-api-plus-pinned-core' if derived else 'current-api'


def request_query(display, include_dir, continuation, source_profile=None):
    return {'action': 'query', 'format': 'json', 'formatversion': '2',
            'meta': 'siteinfo|languageinfo',
            'siprop': 'general|languages|extensions' if source_profile in DEPLOYED_EXTENSION_PROFILES else 'general|languages',
            'siinlanguagecode': display, 'uselang': display, 'licode': '*',
            'liprop': 'code|name|dir|fallbacks' if include_dir else 'code|name', 'maxlag': '5', **continuation}


def parse_response(data, wiki, content_language, include_dir, core=CORE, source_profile=None):
    core = core_revision(core)
    if not isinstance(data, dict) or any(key in data for key in ('error', 'errors', 'warnings')):
        raise ValueError('Unsuccessful or warning-bearing API response')
    query = data.get('query')
    general = query.get('general') if isinstance(query, dict) else None
    if (not isinstance(general, dict) or general.get('wikiid') != wiki
            or general.get('lang') != content_language or general.get('git-hash') != core):
        raise ValueError('API edition/language/source contract mismatch')
    if core == GD_CHR_CORE:
        name_source_config({'wiki': wiki, 'content_language': content_language, 'core': core,
                            'languages': [content_language], 'name_source_profile': source_profile,
                            'name_source_profile_scope': NAME_SOURCE_SCOPE})
    if core == GV_CORE and (source_profile, wiki, content_language) != (GV_SOURCE_PROFILE, 'gvwiktionary', 'gv'):
        raise ValueError('API Manx language-name source contract mismatch')
    if core == VEC_CORE and (source_profile not in CORE_1926_EDITIONS or
                             CORE_1926_EDITIONS[source_profile][:2] != (wiki, content_language)):
        raise ValueError('API language-name source contract mismatch')
    if core in (GV_CORE, GD_CHR_CORE, VEC_CORE):
        extensions = query.get('extensions')
        expected = {'Scribunto': GD_CHR_SCRIBUNTO_COMMIT, 'cldr': GD_CHR_CLDR_COMMIT}
        if core == VEC_CORE:
            expected = {'Scribunto': VEC_SCRIBUNTO_COMMIT, 'cldr': VEC_CLDR_COMMIT}
        if not isinstance(extensions, list) or any(not isinstance(row, dict) for row in extensions):
            raise ValueError('API language-name extension source contract mismatch')
        observed = [row for row in extensions if row.get('name') in expected]
        if (len(observed) != len(expected) or {row['name'] for row in observed} != set(expected)
                or any(row.get('vcs-system') != 'git' or row.get('vcs-version') != expected[row['name']]
                       for row in observed)):
            raise ValueError('API language-name extension source contract mismatch')
    info, languages = query.get('languageinfo'), query.get('languages')
    if not isinstance(info, dict) or not 1 <= len(info) <= MAX_ROWS:
        raise ValueError('Missing or excessive languageinfo inventory')
    if not isinstance(languages, list) or not 1 <= len(languages) <= MAX_ROWS:
        raise ValueError('Missing or excessive MW language inventory')
    names, directions, mw = {}, {}, {}
    for language, row in info.items():
        if (not code(language) or not isinstance(row, dict) or row.get('code') != language
                or not text(row.get('name'))):
            raise ValueError('Invalid languageinfo row')
        names[language] = row['name']
        if include_dir:
            if row.get('dir') not in ('ltr', 'rtl'):
                raise ValueError('Missing or invalid authoritative direction')
            fallbacks = row.get('fallbacks')
            if (not isinstance(fallbacks, list) or len(fallbacks) > 32
                    or any(not code(v) for v in fallbacks) or len(set(fallbacks)) != len(fallbacks)
                    or language in fallbacks or language == 'en' and fallbacks):
                raise ValueError('Invalid authoritative STRICT fallback chain')
            directions[language] = row['dir']
    for row in languages:
        if (not isinstance(row, dict) or not code(row.get('code')) or not text(row.get('name'))
                or row['code'] in mw):
            raise ValueError('Invalid or duplicate raw MW language row')
        mw[row['code']] = row['name']
    continuation = data.get('continue', {})
    if (not isinstance(continuation, dict) or continuation and
            (set(continuation) != {'continue', 'licontinue'} or
             any(not isinstance(v, str) or not 1 <= len(v) <= 128 for v in continuation.values()))):
        raise ValueError('Unsupported or incomplete API continuation')
    return names, mw, directions, continuation


def finish_profile(single, mw, aliases, tables, display, fallbacks, require_locales=False):
    normalized = aliases.get(display, display)
    if normalized not in fallbacks:
        raise ValueError('Display-language fallback coverage missing: ' + normalized)
    # LanguageFallback + LocalisationCache append implicit English for MESSAGES;
    # languageinfo exposes the original STRICT list. Order is significant.
    chain = list(fallbacks[normalized])
    if normalized != 'en' and (not chain or chain[-1] != 'en'):
        chain.append('en')
    if require_locales and any(locale not in tables for locale in (normalized, *chain)):
        raise ValueError('Explicit source profile lacks requested fallback locale')
    # Names::NAMES always defines this code. The captured DEFINED list omits
    # it exactly when UsePigLatinVariant is false (LanguageNameUtils:219-220).
    pig_latin_enabled = 'en-x-piglatin' in mw
    local = dict(tables.get(normalized, {}))
    if not pig_latin_enabled:
        # CLDR getNames suppresses only the directly loaded locale. Its later
        # FALLBACK_NORMAL merge uses unfiltered loadLanguage fallback tables.
        local.pop('en-x-piglatin', None)
    raw = {}
    for locale in reversed(chain):
        # Absence is proved by the complete pinned source catalog. CLDR's
        # loadLanguage explicitly returns [] for a locale with no source file.
        raw.update(tables.get(locale, {}))
    raw.update(local)
    # languageinfo enumerates English ALL, not the display locale's ALL.
    # English has no fallback, so a disabled Pig Latin variant stays omitted.
    expected_keys = set(tables['en']) | set(mw)
    if not pig_latin_enabled:
        expected_keys.discard('en-x-piglatin')
    if set(single) != expected_keys:
        raise ValueError('Complete API enumeration differs from source key universe')
    # API siteinfo gives raw MW keys/values, including configured extra names
    # and the special native-name overwrite for the display language itself.
    raw.update(mw)
    for language, observed in single.items():
        if raw.get(aliases.get(language, language), '') != observed:
            raise ValueError('API name differs from source/fallback derivation: ' + language)
    # Localized-only and fallback-only keys remain valid source-derived single
    # lookups even when absent from the API's English enumeration.
    lookup = {language: raw.get(aliases.get(language, language), '')
              for language in sorted(set(single) | set(raw))}
    for alias, target in aliases.items():
        lookup[alias] = raw.get(target, '')
    return {'all': raw, 'mw': dict(mw), 'single': lookup}


def render(profiles, directions, wiki, date, content_language):
    lines = ['# wikidict-language-names-v1', '# wiki\t' + wiki, '# dump-date\t' + date,
             '# content-language\t' + content_language]
    for display, scopes in sorted(profiles.items()):
        for scope in SCOPES:
            rows = scopes[scope]
            lines.append(f'C\t{display}\t{scope}\t{len(rows)}')
            lines.extend(f'N\t{display}\t{scope}\t{language}\t{escaped(name)}'
                         for language, name in sorted(rows.items()))
    lines.append(f'C\t-\tdir\t{len(directions)}')
    lines.extend(f'D\t{language}\t{direction}' for language, direction in sorted(directions.items()))
    return ('\n'.join(lines) + '\n').encode('utf-8')



SUPPORT_PROFILE = 'core-localization-positive-v1'
SUPPORT_CORE = '79b81ba96674efc8a803fc956bc501d347d440d2'
SUPPORT_SCOPE = 'immutable-primary-source-positive-only-not-deployed-observation'
SUPPORT_PREFIX = 'language-names.support-source-'
SUPPORT_SOURCES = {
    'LanguageNameUtils.php': ('includes/Language/LanguageNameUtils.php', '5f55c8ed75da5dfee8f708a3c620b5f17dbe33396e99882175cb92f4828ba8f8'),
    'nl.json': ('languages/i18n/nl.json', 'fca291d5bd2c1796a3a15dbd8bb72c67e74553cd6d8ac0e70015a4c54522003f'),
}


def supported_language_profile(root, profile, wiki, date, content_language, prefix=SUPPORT_PREFIX):
    """Prove only the reviewed positive branch; absence is not false support."""
    if (not isinstance(profile, dict) or set(profile) != {
            'id', 'core', 'codes', 'scope', 'namespace_registry_sha256', 'siteinfo_sha256'}
            or profile['id'] != SUPPORT_PROFILE or profile['core'] != SUPPORT_CORE
            or profile['codes'] != ['nl'] or profile['scope'] != SUPPORT_SCOPE):
        raise ValueError('Unreviewed language support source profile')
    root = Path(root)
    namespace = evidence.small(root / (prefix + 'namespace-registry.tsv'))
    site_raw = evidence.small(root / (prefix + 'namespace-siteinfo.raw.json'))
    if (evidence.digest(namespace) != profile['namespace_registry_sha256']
            or evidence.digest(site_raw) != profile['siteinfo_sha256']
            or namespace_identity(namespace, wiki, date) != content_language):
        raise ValueError('Language support selected namespace identity differs')
    site = evidence.decode(site_raw)
    if not isinstance(site, dict) or any(key in site for key in ('error', 'errors', 'warnings')):
        raise ValueError('Unsuccessful language support siteinfo')
    if (site.get('date') != date or site.get('content_language') != content_language
            or site.get('namespace_registry_sha256') != evidence.digest(namespace)):
        raise ValueError('Language support siteinfo namespace/date binding differs')
    general = site.get('query', {}).get('general', {})
    if (general.get('wikiid'), general.get('lang'), general.get('git-hash')) != (wiki, content_language, SUPPORT_CORE):
        raise ValueError('Language support core/wiki context differs')
    receipts = evidence.decode(evidence.small(root / (prefix + 'source-receipts01.json')))
    if (not isinstance(receipts, dict) or receipts.get('core') != SUPPORT_CORE
            or not isinstance(receipts.get('sources'), list)
            or len(receipts['sources']) != len(SUPPORT_SOURCES)):
        raise ValueError('Incomplete language support primary receipts')
    seen = set()
    for receipt in receipts['sources']:
        if not isinstance(receipt, dict) or receipt.get('file') not in SUPPORT_SOURCES or receipt['file'] in seen:
            raise ValueError('Unexpected or repeated language support source')
        name = receipt['file']; seen.add(name)
        source_path, expected = SUPPORT_SOURCES[name]
        raw = evidence.small(root / (prefix + name), MAX_SOURCE)
        url = f'https://raw.githubusercontent.com/wikimedia/mediawiki/{SUPPORT_CORE}/{source_path}'
        if (receipt.get('source_path') != source_path or receipt.get('url') != url
                or receipt.get('status') != 200 or receipt.get('bytes') != len(raw)
                or receipt.get('sha256') != expected or evidence.digest(raw) != expected):
            raise ValueError('Language support primary source identity differs')
        if name.endswith('.json') and not isinstance(evidence.decode(raw), dict):
            raise ValueError('Invalid localization JSON')
    # The reviewed LanguageNameUtils body excludes qqq and conditional Pig Latin,
    # then ORs PHP/JSON readability. The pinned nl JSON proves this positive arm.
    # It proves neither a negative for absent files nor a deployed config state.
    return {'nl': True}


def render_supported_languages(rows):
    if not isinstance(rows, dict) or any(not code(k) or type(v) is not bool for k, v in rows.items()):
        raise ValueError('Invalid explicit language support rows')
    if rows.get('qqq') is True:
        raise ValueError('qqq cannot be supported')
    return ''.join(f'S\t{k}\t{int(v)}\n' for k, v in sorted(rows.items())).encode('utf-8')

def producer():
    return {'generator_sha256': evidence.digest(evidence.small(Path(__file__))),
            'dependency_sha256': {name: evidence.digest(evidence.small(Path(evidence.__file__).with_name(name)))
                                  for name in ('prepare_file_metadata.py', 'download_wiktionaries.py')}}


def validate_provenance(record):
    dependencies = record.get('dependency_sha256')
    if not isinstance(dependencies, dict) or set(dependencies) != {
            'prepare_file_metadata.py', 'download_wiktionaries.py'}:
        raise ValueError('Invalid language-name producer dependency roles')
    for value in [record.get('generator_sha256'), *dependencies.values()]:
        if not isinstance(value, str) or not re.fullmatch('[0-9a-f]{64}', value):
            raise ValueError('Invalid language-name producer provenance')


def payload(root):
    result = {}
    for path in root.iterdir():
        if path.name in (COMPLETE, KIND + '.manifest.json'):
            continue
        if path.name.startswith(PREFIX) or path.name == KIND + '.tsv':
            identity = evidence.fingerprint(path)
            result[path.name] = {'size': identity['size'], 'sha256': identity['sha256']}
    return dict(sorted(result.items()))


OBSERVATION_SCHEMA = 'wikidict.language-names-offline-source-revalidation.v1'
OBSERVATION_PREFIX = PREFIX + 'observation.'
OBSERVATION_VALIDATION = PREFIX + 'offline-validation.json'
OBSERVATION_GENERATOR = PREFIX + 'observation-generator.py'
OBSERVATION_GENERATOR_PINS = frozenset((
    'ab712da858862fa4cb14c6b9f497475a9c35f671ad6cc8d734488d8d2f5614e5',
    '86c75413329ab8386593ff40aa3c5a1a5c3cb4ebf786418e93bdf8f0f8a46164',
))
CORE_MISMATCH = 'API edition/language/source contract mismatch'
CATALOG_MISMATCH = 'Complete API enumeration differs from source key universe'


def observation_contract(root, core, prefix=''):
    """Revalidate one complete retained core or exact FJ catalog refusal."""
    core = core_revision(core)
    original_config = evidence.decode(evidence.small(root / (prefix + PREFIX + 'requested.json'), MAX_MANIFEST))
    names = {PREFIX + suffix for suffix in (
        'namespace-registry.tsv', 'requested.json', 'failure.json',
        '0001.request.json', '0001-01.receipt.json', '0001-01.raw.json')}
    names |= {PREFIX + 'source-' + name for name in SOURCE_PINS}
    if original_config.get('core') in (CURRENT_CORE, ENGLISH_CORE, FJ_CORE):
        names.add(PREFIX + 'source-' + CORE_RECEIPTS)
    files = {}
    for name in sorted(names):
        path = root / (prefix + name)
        if path.is_symlink() or not path.is_file():
            raise ValueError('Unsafe or missing observation artifact')
        raw = evidence.small(path, MAX_SOURCE)
        files[name] = dict(size=len(raw), sha256=evidence.digest(raw))
    config = evidence.decode(evidence.small(root / (prefix + PREFIX + 'requested.json'), MAX_MANIFEST))
    expected = {'wiki', 'date', 'content_language', 'languages', 'namespace_registry_sha256', 'scope', 'core'}
    if (not isinstance(config, dict) or set(config) != expected
            or config['scope'] != 'explicit-display-mw-all-single-and-enumerated-directions'
            or not isinstance(config['languages'], list) or len(config['languages']) != 1
            or not code(config['languages'][0])
            or config['core'] == core and not (core == FJ_CORE and config['wiki'] == 'fjwiktionary'
                and config['content_language'] == 'fj' and config['languages'] == ['fj'])):
        raise ValueError('Observation is not a single original display profile')
    original_core = core_revision(config['core'])
    catalog_refusal = original_core == core == FJ_CORE
    expected_error = CATALOG_MISMATCH if catalog_refusal else CORE_MISMATCH
    # The original source is retained as data and checked, never executed.
    primary_contract(root, prefix + PREFIX + 'source-', original_core)
    namespace = evidence.small(root / (prefix + PREFIX + 'namespace-registry.tsv'))
    if (namespace_identity(namespace, config['wiki'], config['date']) != config['content_language']
            or evidence.digest(namespace) != config['namespace_registry_sha256']):
        raise ValueError('Original observation namespace differs')
    request = evidence.decode(evidence.small(root / (prefix + PREFIX + '0001.request.json'), MAX_MANIFEST))
    query = request_query(config['languages'][0], True, {})
    url = evidence.wiktionary_api(config['wiki']) + '?' + urllib.parse.urlencode(sorted(query.items()))
    if request != dict(query=query, url=url):
        raise ValueError('Original observation request differs')
    receipt = evidence.decode(evidence.small(root / (prefix + PREFIX + '0001-01.receipt.json'), MAX_MANIFEST))
    raw = evidence.small(root / (prefix + PREFIX + '0001-01.raw.json'), MAX_RESPONSE)
    failure = evidence.decode(evidence.small(root / (prefix + PREFIX + 'failure.json'), MAX_MANIFEST))
    if (not isinstance(receipt, dict) or receipt.get('accepted') is not catalog_refusal
            or receipt.get('status') != 200
            or receipt.get('error') != (None if catalog_refusal else expected_error)
            or receipt.get('request') != PREFIX + '0001.request.json'
            or receipt.get('response') != PREFIX + '0001-01.raw.json'
            or receipt.get('response_bytes') != len(raw) or receipt.get('response_sha256') != evidence.digest(raw)
            or not isinstance(failure, dict) or failure.get('error') != expected_error):
        raise ValueError('Observation is not the permitted retained source-mismatch response')
    for key in ('started_utc', 'ended_utc'):
        value = receipt.get(key)
        if not isinstance(value, str) or datetime.fromisoformat(value.replace('Z', '+00:00')).tzinfo is None:
            raise ValueError('Missing original observation timestamp')
    data = evidence.decode(raw)
    if parse_response(data, config['wiki'], config['content_language'], True, core)[3]:
        raise ValueError('Incomplete observation needs continuation; offline replay cannot fetch it')
    return config, query, data, receipt, namespace, files


def replayed_observation(root, manifest, config):
    if manifest.get('offline_validation') != OBSERVATION_VALIDATION:
        raise ValueError('Unreviewed offline observation record')
    record = evidence.decode(evidence.small(root / OBSERVATION_VALIDATION, MAX_MANIFEST))
    original, query, data, receipt, namespace, files = observation_contract(root, config['core'], OBSERVATION_PREFIX)
    generator = evidence.small(root / OBSERVATION_GENERATOR, MAX_SOURCE)
    digest = evidence.digest(generator)
    expected_keys = {'schema', 'original_core', 'selected_core', 'original_files',
                     'original_generator_sha256', 'validated_utc', 'transport_repeated'}
    if (not isinstance(record, dict) or set(record) != expected_keys
            or record['schema'] != OBSERVATION_SCHEMA or record['original_core'] != original['core']
            or record['selected_core'] != config['core'] or record['original_files'] != files
            or digest not in OBSERVATION_GENERATOR_PINS or record['original_generator_sha256'] != digest
            or record['transport_repeated'] is not False
            or config != select_name_source({**original, 'core': config['core']}, name_source_config(config))
            or evidence.small(root / (PREFIX + 'namespace-registry.tsv')) != namespace
            or manifest.get('started_utc') != receipt['started_utc']
            or manifest.get('retrieved_utc') != receipt['ended_utc']
            or manifest.get('requests') != [{'request': OBSERVATION_PREFIX + PREFIX + '0001.request.json',
                                           'offline_validation': OBSERVATION_VALIDATION}]):
        raise ValueError('Offline validation differs from preserved observation')
    validated = record['validated_utc']
    if (not isinstance(validated, str)
            or datetime.fromisoformat(validated.replace('Z', '+00:00')).tzinfo is None
            or datetime.fromisoformat(validated.replace('Z', '+00:00')) < datetime.fromisoformat(receipt['ended_utc'].replace('Z', '+00:00'))):
        raise ValueError('Invalid offline validation time')
    archived = {path.name[len(OBSERVATION_PREFIX):] for path in root.iterdir()
                if path.name.startswith(OBSERVATION_PREFIX)}
    if archived != set(files):
        raise ValueError('Extra or missing archived observation evidence')
    return [(query, data)]


def replay_observation(args):
    """Offline successor; the rejected HTTP receipt remains rejected verbatim."""
    origin = Path(args.observation)
    if origin.is_symlink() or not origin.is_dir():
        raise ValueError('Unsafe observation directory')
    core = core_revision(args.core)
    original, query, data, receipt, namespace, files = observation_contract(origin, core)
    if {path.name for path in origin.iterdir()} != set(files):
        raise ValueError('Unexpected original observation artifact')
    generator = evidence.small(args.observation_generator, MAX_SOURCE)
    generator_sha = evidence.digest(generator)
    if generator_sha not in OBSERVATION_GENERATOR_PINS:
        raise ValueError('Unreviewed original observation generator preimage')
    config = select_name_source({**original, 'core': core}, getattr(args, 'name_source_profile', None))
    sources, aliases, tables = primary_contract(args.primary_sources, core=core,
                                               name_source_profile=name_source_config(config))
    profiles, directions = reconstruct(config, [(query, data)], aliases, tables)
    output = render(profiles, directions, config['wiki'], config['date'], config['content_language'])
    producer_identity = producer()
    root = args.output
    root.mkdir(parents=True, exist_ok=False)
    try:
        for name, identity in files.items():
            raw = evidence.small(origin / name, MAX_SOURCE)
            if dict(size=len(raw), sha256=evidence.digest(raw)) != identity:
                raise ValueError('Original observation changed during replay')
            evidence.put(root / (OBSERVATION_PREFIX + name), raw)
        evidence.put(root / OBSERVATION_GENERATOR, generator)
        evidence.put(root / (PREFIX + 'namespace-registry.tsv'), namespace)
        evidence.document(root / (PREFIX + 'requested.json'), config)
        for name, raw in sources.items():
            evidence.put(root / (PREFIX + 'source-' + name), raw)
        evidence.document(root / OBSERVATION_VALIDATION, dict(schema=OBSERVATION_SCHEMA,
            original_core=original['core'], selected_core=core, original_files=files,
            original_generator_sha256=generator_sha, validated_utc=evidence.utc(), transport_repeated=False))
        evidence.put(root / (KIND + '.tsv'), output)
        counts = {language: {scope: len(rows) for scope, rows in scopes.items()} for language, scopes in profiles.items()}
        manifest = dict(schema=SCHEMA, kind=KIND, header_version=1, **config, **producer_identity,
            source_url=evidence.wiktionary_api(config['wiki']), dump_date=None,
            temporal_scope='current-api-observation', started_utc=receipt['started_utc'], retrieved_utc=receipt['ended_utc'],
            offline_validation=OBSERVATION_VALIDATION,
            requests=[dict(request=OBSERVATION_PREFIX + PREFIX + '0001.request.json', offline_validation=OBSERVATION_VALIDATION)],
            artifacts=payload(root), candidate_queries_complete=True, corpus_query_closure_proven=False,
            profiles=counts, direction_rows=len(directions), source_derived_directions={},
            direction_provenance='current-api', direction_source_profile_scope=None,
            rows=sum(sum(count.values()) for count in counts.values()) + len(directions),
            output_bytes=len(output), output_sha256=evidence.digest(output))
        if len(evidence.encoded(manifest)) > MAX_MANIFEST or producer() != producer_identity:
            raise ValueError('Replay manifest too large or producer changed')
        evidence.document(root / (KIND + '.manifest.json'), manifest)
        verify(root, require_complete=False)
        evidence.document(root / COMPLETE, dict(schema=SCHEMA,
            manifest_sha256=evidence.digest(evidence.small(root / (KIND + '.manifest.json'), MAX_MANIFEST))))
        return manifest
    except BaseException as error:
        for name in (COMPLETE, KIND + '.tsv', KIND + '.manifest.json'):
            path = root / name
            if path.exists():
                path.rename(root / (name + '.unverified'))
        evidence.document(root / (PREFIX + 'failure.json'), dict(ended_utc=evidence.utc(), error=str(error)))
        raise


def observe(root, number, query, transport, sleep, delay, deadline):
    if number > MAX_REQUESTS:
        raise ValueError('Capture request bound exceeded')
    config = evidence.decode(evidence.small(root / (PREFIX + 'requested.json')))
    request_name = f'{PREFIX}{number:04d}.request.json'
    url = evidence.wiktionary_api(config['wiki']) + '?' + urllib.parse.urlencode(sorted(query.items()))
    evidence.document(root / request_name, {'query': query, 'url': url})
    for attempt in range(1, 5):
        if time.monotonic() >= deadline:
            raise ValueError('Capture deadline reached')
        name = f'{PREFIX}{number:04d}-{attempt:02d}'
        receipt = {'request': request_name, 'started_utc': evidence.utc()}
        retry, headers = False, {}
        try:
            status, headers, raw = transport(url, min(30, deadline - time.monotonic()))
            receipt.update(status=status, response=name + '.raw.json', response_bytes=len(raw),
                           response_sha256=evidence.digest(raw), headers={k.lower(): v for k, v in headers.items()
                           if k.lower() in ('date', 'content-type', 'retry-after', 'etag')})
            evidence.put(root / receipt['response'], raw)
            if len(raw) > MAX_RESPONSE:
                raise ValueError('Oversized API response')
            if status != 200:
                retry = status in (429, 500, 502, 503, 504)
                raise ValueError('API HTTP status ' + str(status))
            data = evidence.decode(raw)
            if isinstance(data, dict) and isinstance(data.get('error'), dict):
                retry = data['error'].get('code') in ('maxlag', 'ratelimited', 'readonly')
            result = parse_response(data, config['wiki'], config['content_language'], 'dir' in query['liprop'].split('|'), config['core'], name_source_config(config))
            receipt.update(accepted=True, ended_utc=evidence.utc())
            evidence.document(root / (name + '.receipt.json'), receipt)
            return result, {'request': request_name, 'accepted_receipt': name + '.receipt.json'}
        except (OSError, ValueError) as error:
            receipt.update(accepted=False, error=str(error), ended_utc=evidence.utc())
            evidence.document(root / (name + '.receipt.json'), receipt)
            if not (retry or isinstance(error, OSError)) or attempt == 4:
                raise
            retry_after = next((str(v) for k, v in headers.items() if k.lower() == 'retry-after'), '')
            if retry_after and not retry_after.isdigit():
                raise ValueError('Unsupported Retry-After') from error
            wait = max(delay, 2**(attempt - 1), int(retry_after or 0))
            if wait > 60 or time.monotonic() + wait >= deadline:
                raise ValueError('Retry exceeds bounded deadline') from error
            sleep(wait)


def reconstruct(config, batches, aliases, tables):
    source_profile = name_source_config(config)
    profiles, directions, index, inventory = {}, {}, 0, None
    fallbacks = {}
    for display_index, display in enumerate(config['languages']):
        single, mw, continuation, seen = {}, None, {}, set()
        while True:
            if index >= len(batches):
                raise ValueError('Incomplete display-language profile')
            query, data = batches[index]
            expected = request_query(display, display_index == 0, continuation, source_profile)
            if query != expected:
                raise ValueError('Reordered or unrequested capture query')
            rows, part_mw, part_dir, continuation = parse_response(data, config['wiki'], config['content_language'], display_index == 0, config['core'], source_profile)
            if set(rows) & set(single) or len(single) + len(rows) > MAX_ROWS:
                raise ValueError('Duplicate or excessive continued name rows')
            if mw is not None and mw != part_mw:
                raise ValueError('MW language names changed during continuation')
            mw = part_mw
            single.update(rows)
            directions.update(part_dir)
            if display_index == 0:
                fallbacks.update({k: tuple(v['fallbacks']) for k, v in data['query']['languageinfo'].items()})
            index += 1
            if not continuation:
                break
            token = tuple(sorted(continuation.items()))
            if token in seen:
                raise ValueError('Repeated continuation token')
            seen.add(token)
        if inventory is not None and inventory != set(single):
            raise ValueError('API language universe changed between display profiles')
        inventory = set(single)
        profiles[display] = finish_profile(single, mw, aliases, tables, display, fallbacks,
                                          require_locales=source_profile is not None)
    if index != len(batches) or not directions or config['content_language'] not in directions:
        raise ValueError('Excess requests or incomplete direction inventory')
    for alias, target in aliases.items():
        if target in directions:
            directions[alias] = directions[target]
    return profiles, directions


def capture(args, transport=None, sleep=time.sleep):
    evidence.wiktionary_api(args.wiki)
    datetime.strptime(args.date, '%Y%m%d')
    if not re.fullmatch(r'\d{8}', args.date) or not 0 <= args.delay <= 60 or not 1 <= args.wall_seconds <= 86400:
        raise ValueError('Invalid date or capture bounds')
    core = core_revision(getattr(args, 'core', CORE))
    namespace = evidence.small(args.namespace_registry)
    content_language = namespace_identity(namespace, args.wiki, args.date)
    languages = sorted(set(args.languages or [content_language, 'en']))
    if not 1 <= len(languages) <= MAX_PROFILES or any(not code(v) for v in languages):
        raise ValueError('Invalid or excessive explicit display-language profiles')
    config = select_name_source({'wiki': args.wiki, 'date': args.date, 'content_language': content_language,
                  'languages': languages, 'namespace_registry_sha256': evidence.digest(namespace),
                  'scope': 'explicit-display-mw-all-single-and-enumerated-directions', 'core': core},
                  getattr(args, 'name_source_profile', None))
    sources, aliases, tables = primary_contract(args.primary_sources, core=core,
                                               name_source_profile=name_source_config(config))
    extra = sorted(set(getattr(args, 'extra_direction_codes', [])))
    direction_sources, derived = extra_direction_contract(
        getattr(args, 'direction_primary_sources', None), extra, aliases, core=core)
    root = args.output
    root.mkdir(parents=True, exist_ok=False)
    identity = producer()
    try:
        evidence.put(root / (PREFIX + 'namespace-registry.tsv'), namespace)
        for name, raw in sources.items():
            evidence.put(root / (PREFIX + 'source-' + name), raw)
        for name, raw in direction_sources.items():
            evidence.put(root / (PREFIX + 'direction-source-' + name), raw)
        if extra:
            config.update(extra_direction_codes=extra, direction_profile=DIRECTION_PROFILE)
        evidence.document(root / (PREFIX + 'requested.json'), config)
        started, deadline = evidence.utc(), time.monotonic() + args.wall_seconds
        batches, requests = [], []
        for index, display in enumerate(languages):
            continuation, seen = {}, set()
            while True:
                if requests:
                    if time.monotonic() + args.delay >= deadline:
                        raise ValueError('Capture deadline reached')
                    sleep(args.delay)
                query = request_query(display, index == 0, continuation, name_source_config(config))
                result, record = observe(root, len(requests) + 1, query, transport or evidence.get_response,
                                         sleep, args.delay, deadline)
                receipt = evidence.decode(evidence.small(root / record['accepted_receipt']))
                batches.append((query, evidence.decode(evidence.small(root / receipt['response'], MAX_RESPONSE))))
                requests.append(record)
                continuation = result[3]
                if not continuation:
                    break
                token = tuple(sorted(continuation.items()))
                if token in seen:
                    raise ValueError('Repeated continuation token')
                seen.add(token)
        profiles, directions = reconstruct(config, batches, aliases, tables)
        directions = merge_extra_directions(directions, derived)
        raw = render(profiles, directions, args.wiki, args.date, content_language)
        if producer() != identity or evidence.small(args.namespace_registry) != namespace:
            raise ValueError('Producer or namespace changed during capture')
        evidence.put(root / (KIND + '.tsv'), raw)
        manifest = {'schema': SCHEMA, 'kind': KIND, 'header_version': 1, **config, **identity,
                    'source_url': evidence.wiktionary_api(args.wiki), 'dump_date': None,
                    'temporal_scope': 'current-api-observation', 'started_utc': started,
                    'retrieved_utc': evidence.utc(), 'requests': requests, 'artifacts': payload(root),
                    'candidate_queries_complete': True, 'corpus_query_closure_proven': False,
                    'profiles': {language: {scope: len(rows) for scope, rows in scopes.items()}
                                 for language, scopes in profiles.items()},
                    'direction_rows': len(directions),
                    'source_derived_directions': derived,
                    'direction_provenance': direction_provenance(derived),
                    'direction_source_profile_scope': 'immutable-public-source-profile-not-deployment-observation' if derived else None,
                    'rows': sum(len(rows) for scopes in profiles.values() for rows in scopes.values()) + len(directions),
                    'output_bytes': len(raw), 'output_sha256': evidence.digest(raw)}
        if len(evidence.encoded(manifest)) > MAX_MANIFEST:
            raise ValueError('Manifest exceeds builder limit')
        evidence.document(root / (KIND + '.manifest.json'), manifest)
        verify(root, require_complete=False)
        evidence.document(root / COMPLETE, {'schema': SCHEMA,
            'manifest_sha256': evidence.digest(evidence.small(root / (KIND + '.manifest.json'), MAX_MANIFEST))})
        return manifest
    except BaseException as error:
        for name in (COMPLETE, KIND + '.tsv', KIND + '.manifest.json'):
            path = root / name
            if path.exists():
                path.rename(root / (name + '.unverified'))
        evidence.document(root / (PREFIX + 'failure.json'), {'ended_utc': evidence.utc(), 'error': str(error)})
        raise


def verify(root, require_complete=True):
    root = Path(root)
    if root.is_symlink() or not root.is_dir():
        raise ValueError('Unsafe capture directory')
    manifest_raw = evidence.small(root / (KIND + '.manifest.json'), MAX_MANIFEST)
    manifest = evidence.decode(manifest_raw)
    validate_provenance(manifest)
    if (manifest.get('schema') != SCHEMA or manifest.get('kind') != KIND or manifest.get('header_version') != 1
            or manifest.get('temporal_scope') != 'current-api-observation' or manifest.get('dump_date') is not None
            or manifest.get('candidate_queries_complete') is not True or manifest.get('corpus_query_closure_proven') is not False
            or manifest.get('source_url') != evidence.wiktionary_api(manifest.get('wiki', ''))):
        raise ValueError('Unreviewed capture manifest/producer/scope')
    if require_complete and evidence.decode(evidence.small(root / COMPLETE, MAX_MANIFEST)) != {
            'schema': SCHEMA, 'manifest_sha256': evidence.digest(manifest_raw)}:
        raise ValueError('Capture completion marker mismatch')
    config = evidence.decode(evidence.small(root / (PREFIX + 'requested.json'), MAX_MANIFEST))
    expected_keys = {'wiki', 'date', 'content_language', 'languages', 'namespace_registry_sha256', 'scope', 'core'}
    core = core_revision(config.get('core'))
    source_profile = name_source_config(config)
    if source_profile:
        expected_keys |= {'name_source_profile', 'name_source_profile_scope'}
    extra = direction_config(config)
    if extra:
        expected_keys |= {'extra_direction_codes', 'direction_profile'}
    if (set(config) != expected_keys
            or config['scope'] != 'explicit-display-mw-all-single-and-enumerated-directions'
            or not isinstance(config['languages'], list) or not config['languages']
            or config['languages'] != sorted(set(config['languages']))
            or len(config['languages']) > MAX_PROFILES
            or any(not code(v) for v in config['languages'])
            or any(manifest.get(k) != v for k, v in config.items())):
        raise ValueError('Unreviewed requested profile inventory')
    namespace = evidence.small(root / (PREFIX + 'namespace-registry.tsv'))
    if (namespace_identity(namespace, config['wiki'], config['date']) != config['content_language']
            or evidence.digest(namespace) != config['namespace_registry_sha256']):
        raise ValueError('Pinned namespace differs from capture')
    inventory = payload(root)
    if inventory != manifest['artifacts']:
        raise ValueError('Capture evidence inventory differs')
    _, aliases, tables = primary_contract(root, PREFIX + 'source-', core, source_profile)
    _, derived = extra_direction_contract(root, extra, aliases, PREFIX + 'direction-source-', core)
    if (manifest.get('source_derived_directions') != derived
            or manifest.get('direction_provenance') != direction_provenance(derived)
            or manifest.get('direction_source_profile_scope') != ('immutable-public-source-profile-not-deployment-observation' if derived else None)):
        raise ValueError('Direction provenance or source-derived rows differ')
    records = manifest.get('requests')
    if not isinstance(records, list) or not 1 <= len(records) <= MAX_REQUESTS:
        raise ValueError('Invalid request inventory')
    if 'offline_validation' in manifest:
        batches = replayed_observation(root, manifest, config)
        direct_records = []
    else:
        batches, direct_records = [], records
    for record in direct_records:
        if any(record.get(key) not in inventory for key in ('request', 'accepted_receipt')):
            raise ValueError('Missing request evidence')
        request = evidence.decode(evidence.small(root / record['request'], MAX_MANIFEST))
        receipt = evidence.decode(evidence.small(root / record['accepted_receipt'], MAX_MANIFEST))
        expected_url = evidence.wiktionary_api(config['wiki']) + '?' + urllib.parse.urlencode(sorted(request['query'].items()))
        if (request.get('url') != expected_url or receipt.get('accepted') is not True
                or receipt.get('status') != 200 or receipt.get('request') != record['request']
                or receipt.get('response') not in inventory):
            raise ValueError('Unaccepted or mismatched request evidence')
        raw = evidence.small(root / receipt['response'], MAX_RESPONSE)
        if receipt.get('response_bytes') != len(raw) or receipt.get('response_sha256') != evidence.digest(raw):
            raise ValueError('API response receipt differs')
        batches.append((request['query'], evidence.decode(raw)))
    profiles, directions = reconstruct(config, batches, aliases, tables)
    directions = merge_extra_directions(directions, derived)
    expected = render(profiles, directions, config['wiki'], config['date'], config['content_language'])
    counts = {language: {scope: len(rows) for scope, rows in scopes.items()} for language, scopes in profiles.items()}
    row_count = sum(len(rows) for scopes in profiles.values() for rows in scopes.values()) + len(directions)
    if (evidence.small(root / (KIND + '.tsv')) != expected or manifest.get('profiles') != counts
            or manifest.get('rows') != row_count
            or manifest.get('direction_rows') != len(directions) or manifest.get('output_bytes') != len(expected)
            or manifest.get('output_sha256') != evidence.digest(expected)):
        raise ValueError('Rendered rows differ from complete capture evidence')
    return manifest


def validate_snapshot(path, wiki=None, date=None):
    path = Path(path)
    if path.name != KIND + '.tsv':
        raise ValueError('Unexpected snapshot filename')
    manifest = verify(path.parent)
    if (wiki is not None and manifest['wiki'] != wiki) or (date is not None and manifest['date'] != date):
        raise ValueError('Capture edition/date mismatch')
    return manifest


def capture_artifacts(path, manifest=None):
    path = Path(path)
    validated = validate_snapshot(path)
    if manifest is not None and manifest != validated:
        raise ValueError('Capture changed during pinning')
    result = {name: row['sha256'] for name, row in validated['artifacts'].items()}
    for name in (COMPLETE, KIND + '.manifest.json'):
        result[name] = evidence.digest(evidence.small(path.parent / name, MAX_MANIFEST))
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='command', required=True)
    check = sub.add_parser('verify')
    check.add_argument('output', type=Path)
    replay = sub.add_parser('replay-observation', help='Offline revalidation of one preserved core-mismatch response')
    for name in ('observation', 'observation-generator', 'primary-sources', 'output'):
        replay.add_argument('--' + name, required=True, type=Path)
    replay.add_argument('--core', required=True, choices=sorted((*CORE_TREE_SHA256, CURRENT_CORE, ENGLISH_CORE, FJ_CORE)))
    replay.add_argument('--name-source-profile', choices=[ITALIAN_SOURCE_PROFILE, ENGLISH_SOURCE_PROFILE, FJ_SOURCE_PROFILE])
    collect = sub.add_parser('capture')
    for name in ('wiki', 'date'):
        collect.add_argument('--' + name, required=True)
    for name in ('namespace-registry', 'primary-sources', 'output'):
        collect.add_argument('--' + name, required=True, type=Path)
    collect.add_argument('--languages', nargs='+', default=[])
    collect.add_argument('--core', choices=sorted((*CORE_TREE_SHA256, CURRENT_CORE, ENGLISH_CORE, FJ_CORE, GD_CHR_CORE, GV_CORE, VEC_CORE, *TT_CORES)), default=CORE,
                         help='Exact reviewed API core revision for this complete capture')
    collect.add_argument('--name-source-profile', choices=[ITALIAN_SOURCE_PROFILE, ENGLISH_SOURCE_PROFILE, FJ_SOURCE_PROFILE, *DEPLOYED_EXTENSION_PROFILES, *TT_PROFILES])
    collect.add_argument('--extra-direction-codes', nargs='+', default=[])
    collect.add_argument('--direction-primary-sources', type=Path)
    collect.add_argument('--delay', type=float, default=1)
    collect.add_argument('--wall-seconds', type=int, default=600)
    args = parser.parse_args()
    if args.command == 'capture' and args.delay < 1:
        parser.error('Network captures require at least one second between requests')
    if args.command == 'capture':
        manifest = capture(args)
    elif args.command == 'replay-observation':
        manifest = replay_observation(args)
    else:
        manifest = verify(args.output)
    print(json.dumps({key: manifest[key] for key in ('wiki', 'date', 'profiles', 'direction_rows', 'output_sha256')}))


if __name__ == '__main__':
    main()
