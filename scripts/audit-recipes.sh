#!/bin/sh
# Read-only check that saved Stocked Mac imports meet the app's standards checklist
# (photo, title, ingredients with amounts, method, clean text, source). Options are
# documented in scripts/audit-recipe-quality.swift; --self-test checks the rules only.
set -e
cd "$(dirname "$0")/.."
bin="${TMPDIR:-/tmp}/stocked-audit-recipes"
swiftc -parse-as-library -o "$bin" \
    StockedMac/Harvest/HarvestTypes.swift StockedMac/Harvest/RecipeTitlePolicy.swift \
    scripts/audit-recipe-quality.swift
exec "$bin" "$@"
