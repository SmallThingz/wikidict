                (if (@import("builtin").is_test)
                    TiBoldFieldQualification.invocation(codes, title, raw_source, source_missing)
                else unsectionedTigrinyaSingleTranslationLanguage(codes, title, raw_source, source_missing)) orelse
