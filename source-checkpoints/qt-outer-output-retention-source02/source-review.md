**SOURCE_REVIEW_ACCEPTED_UNRUN — no concrete blockers.**

Verified stable reads and exact pins:

- Worker: `40889/77fcbfb7557fd92dddff356d3b8ce245804e657135f7e3e8d6a3fc4a3d243fb0`
- Tail controls: `16396/0c3fe5a4a155006eaa73aa0e097d4e4cf563ce719e4e7d8a8de883432f7cb94f`

The correction records truncation and sticky refusal **before** retaining the available log prefix. Earlier failures remain primary; incomplete retention cannot return command success.

The new control reaches actual `command()` with mocked providers. Its three map charges cover full, partial and zero remaining log capacity, checking retained bytes/pins, refusal identity, accounting, observer completion and descriptor cleanup.

Source01 is unchanged. No target execution, controls execution or writes performed. Historical profiles remain inactive; this review adds no qualification claim.
