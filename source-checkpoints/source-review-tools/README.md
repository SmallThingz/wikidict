# Source review helpers

Plain JavaScript helper definitions authored for Dict's RAM source review and exact string/pin joins. The SHA-256 variants and the encoder/decoder are separate fragments and may use the same function names. They are not a combined module or a qualification entry point.

The seeded encoder emits a gzip wrapper around raw DEFLATE; the Qt source proposal used its raw DEFLATE portion. The bounded decoder, strict base64 reader and unified-patch helper supported in-memory source verification. No binary transport, source package, evidence or fixture data is included. A final newline is added where a held definition lacked one.

These helpers do not change test, native, fit, build or device authorization. No tests or native qualifications were run for this code checkpoint.
