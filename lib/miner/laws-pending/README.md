# Drain pending laws (D20 / M17)

The scalar UTF-8 whitespace decision has an active law. These obligations
use String/Bytes, custom token and fit types, Options and Lists, domains
tracked by [M17 issue #41](https://github.com/snowdamiz/bind/issues/41).
They specify token identity, route identity, stable tie-break, fit selection,
monotonic pattern changes, trace projection, and the UTF-8 sample bound.
They are new obligations, not formerly passing laws. The exact verifier is
unavailable in the recovery workspace: the pending status reflects the
known domain gap, not a new observed checker result. Qualify these against
the recorded Mesh commit before moving supported ones into the active root.
A checker crash or falsification is not a reason to leave a law pending.

The compiled regressions in `tests/miner.test.mpl` exercise class masking,
fixed-width and variable-width fit, tie-breaks, eviction/routes, exact span
offsets and sample bounds. They remain necessary with or without proofs.
