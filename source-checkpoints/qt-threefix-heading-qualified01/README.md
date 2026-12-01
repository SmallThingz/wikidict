# Qt three-fix heading qualification

The retained heading driver now compiles and passes 179 assertions against the exact reviewed heading helper and MainWindow source region. Real Qt text layout confirms that removing the structural closing newline changes the font-family fixture from two lines to one, while authored whitespace, styles, destination ownership and source objects remain intact.

Three control corrections were required: explicitly include `CompiledInlineAction.hpp`, split a declaration whose two `auto` variables have different types, and mutate the malformed-newline fixture through indexed QJsonArray access. `last()` returns a value; the original assignment did not change its array. The successor asserts that the fixture changed before checking rejection. The product region is byte-identical to the original reviewed 20,367-byte region. The original checkpoint, failed compile and failed runtime remain preserved.

`qualification.json` records the exact commands, source pins, actual child exits, observed results, mapped-file identities and package checks. `dependencies.post.json` records hashes of the compiler-emitted dependency paths after execution; it is not a precompile closure claim. CMake 3.31.6 started successfully, its 47 declared library pins matched, and the recovered FFI archive yielded the expected ELF/header bytes. The old provisioning `prepare()` was not invoked.

This qualifies the focused heading driver only. The complete MainWindow tests, paint controls, FFI ABI, full-client rendering and whole publications remain separate. No canonical Qt product file changed. Historical profiles and the frozen Bridge14 attempt were not rearmed.
