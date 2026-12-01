# Full-content heading browser qualification

The renderer now preserves every inline run belonging to a validated full-content heading destination, including leading, trailing and whitespace-only text. The structural closing newline is still removed once; ordinary span compaction is unchanged.

The guarded Chromium baseline reproduced the lost whitespace. The exact product candidate passed six derived owner cases (whitespace-only, leading, trailing, both edges, split runs and a linked run), with full text, run boundaries, one authored ID, link actions and input immutability checked. The original authenticated ZA heading/navigation controls also passed at 390px and 1000px.

The first run exposed an overly strict control assumption about empty DOM trail nodes. That failed result remains retained. The final test filters only zero-length strings, preserving every whitespace run; the product candidate did not change.

`qualification.json` retains both attempts, exact source bindings, resource reports and observed process/lock closure. This is focused compiled-data browser qualification. The added whitespace cases are derived format capabilities, not observed corpus failures; compiler, other-client and whole-publication qualification remain separate.
