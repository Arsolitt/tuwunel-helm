#!/usr/bin/env python3
"""Compare two versions by SemVer 2.0 precedence.

    hack/semver-compare.py <a> <b>

Exit 0 when a >= b, 1 when a < b, and 2 when either argument is not a SemVer
version (or the arguments are wrong).

Precedence, per https://semver.org/#spec-item-11:

- major, minor and patch compare numerically;
- a version with a prerelease sorts below the same version without one;
- prerelease identifiers are split on `.`; numeric identifiers compare
  numerically, alphanumeric identifiers compare in ASCII order, and a numeric
  identifier always sorts below an alphanumeric one;
- when all preceding identifiers match, the shorter list sorts lower;
- build metadata is ignored entirely.

`sort -V` is not this: it orders `2.2.4` above `2.2.4-rc.2` only by accident of
its own rules and has no notion of identifier precedence. A numeric identifier
with a leading zero (`rc.01`) is not SemVer and is refused, not compared.
"""

import re
import sys

# A numeric identifier: `0` or a non-zero decimal.
NUMERIC = r"(?:0|[1-9][0-9]*)"
# An alphanumeric identifier: non-empty, [0-9A-Za-z-], and it must contain a
# letter or a hyphen - otherwise `01` would slip through as "alphanumeric".
ALPHANUMERIC = r"(?:[0-9A-Za-z-]*[A-Za-z-][0-9A-Za-z-]*)"
IDENTIFIER = rf"(?:{NUMERIC}|{ALPHANUMERIC})"

VERSION_RE = re.compile(
    rf"^{NUMERIC}\.{NUMERIC}\.{NUMERIC}"
    rf"(?:-({IDENTIFIER}(?:\.{IDENTIFIER})*))?"
    rf"(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$"
)


def parse(version):
    """Return the comparable tuple, or raise ValueError if not SemVer."""
    match = VERSION_RE.match(version)
    if match is None:
        raise ValueError(version)
    core = tuple(int(part) for part in version.split("+", 1)[0].split("-", 1)[0].split("."))
    prerelease = match.group(1)
    identifiers = () if prerelease is None else tuple(prerelease.split("."))
    return core, identifiers


def compare_identifiers(a, b):
    """Negative when a < b, positive when a > b, 0 when equal."""
    for left, right in zip(a, b):
        left_numeric, right_numeric = left.isdigit(), right.isdigit()
        if left_numeric and right_numeric:
            left, right = int(left), int(right)
        elif left_numeric != right_numeric:
            # A numeric identifier always has lower precedence.
            return -1 if left_numeric else 1
        if left < right:
            return -1
        if left > right:
            return 1
    # All preceding identifiers matched: the shorter list sorts lower.
    return (len(a) > len(b)) - (len(a) < len(b))


def compare(a, b):
    """Negative when a < b, positive when a > b, 0 when equal."""
    (a_core, a_prerelease), (b_core, b_prerelease) = parse(a), parse(b)
    if a_core != b_core:
        return (a_core > b_core) - (a_core < b_core)
    if not a_prerelease and not b_prerelease:
        return 0
    if not a_prerelease:
        return 1  # a release sorts above any prerelease of it
    if not b_prerelease:
        return -1
    return compare_identifiers(a_prerelease, b_prerelease)


def main(argv):
    if len(argv) != 3:
        print(f"usage: {argv[0]} <a> <b>", file=sys.stderr)
        return 2
    try:
        result = compare(argv[1], argv[2])
    except ValueError as error:
        print(f"{argv[0]}: not a SemVer version: {error}", file=sys.stderr)
        return 2
    return 0 if result >= 0 else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
