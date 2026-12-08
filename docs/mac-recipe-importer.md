# Stocked Mac Recipe Importer

The Mac's main window is now Sites, Queue, and Imported. Submit one public HTTPS
site or listing URL per line, optionally with a name before `|`, or open a
UTF‑8 text/CSV list. The scanner uses the existing source registry, crawl limits and
cache. Opening a saved report is offline; scanning never queues or imports it.
Select the recipes to queue before choosing Start Import. The local queue persists
and can be reordered; the current session's failed imports can be retried. Portable
files and existing personal household sync are under Imported → Options.

Imports are private by default. If all recipes in the next single-site batch
and their images are covered by the same public rights reference, choose
Queue → Import options → Import & Share. Content with changed prior imports,
unverified provenance, or failed parsing stays local.
For an individual recipe you can legally share in full,
including its image, open the imported recipe and provide a public license URL or
other non-private rights reference. Approval persists before delivery. A changed
recipe or image needs fresh approval. The public writer sends only the approved
recipe and public attribution, license, and image URL. The local source files,
image bytes, and unrelated approved records do not go with it.

Delivery uses the existing HTTPS Worker base with the additive
`/harvest/approved-cache` route. It requires an operator-specific credential in the
Mac's unsynced Keychain (service `com.sowens.stockedmac.recipe-catalogue`, account
`operator-publisher`). The regular app key alone cannot authorize it; the Mac
won't ask for Keychain access on launch or follow redirects. Missing authorization,
transport errors and unconfirmed writes leave approvals pending. Pending shares can be canceled before delivery. Device support
depends on the compatible public feed being deployed and the client reading that
feed. Do not put the operator credential in builds, tests, logs, or Git.

Offline checks: `python3 scripts/test-importer-contract.py` from the repo root with
Xcode selected. Fixture dependencies are synthetic; the native build checks the
actual SwiftUI and service integration.
