# Stocked Mac Recipe Importer

The Mac's main window is Sites, Queue, and Imported. Submit one public HTTPS
site or listing URL per line, optionally with a name before `|`, or open a
UTF‑8 text/CSV list. The scanner uses the source registry, crawl limits and
cache. Opening a saved report is offline; scanning never queues or imports it.

Select recipes to queue, then use Import & Share. A mixed-site queue advances
one source at a time. Confirm a public license or rights reference for the
selected source batch, covering each recipe and its photo. An eligible, valid
public photo is mandatory. Missing, unsafe or unlicensed photos leave recipes in
Queue for review. No general private-import button is offered on Mac.
The queue is durable and can be reordered. Failed, ineligible or updated recipes
remain in Queue with reasons. Newly published recipes appear in Imported after
a confirmed write. Existing recipes are preserved without migration or automatic
publication; export and existing household sync are under Imported → Options.

The system saves approval before delivery. Changed text or a changed included
photo requires fresh approval. Cancel a pending share in Queue if permission
changes. The public writer sends only the approved recipe plus public
attribution, license, and an approved remote image URL. Neither
local source files nor local image bytes are sent.

Delivery uses the existing HTTPS Worker base with the additive
`/harvest/approved-cache` route. It requires an operator-specific credential in
the Mac's unsynced Keychain (service `com.sowens.stockedmac.recipe-catalogue`, account
`operator-publisher`). The regular app key alone cannot authorize it; the Mac
won't ask for Keychain access on launch or follow redirects. Missing authorization,
transport errors and unconfirmed writes leave approvals pending.
Mobile support depends on the compatible feed being deployed and the client
reading that feed. Do not put the operator credential in builds, tests, logs, or Git.

Offline checks: `python3 scripts/test-importer-contract.py` and
`python3 scripts/test-importer-outbox.py` with Xcode selected. Fixture dependencies
are synthetic. `scripts/test-importer-smoke.swift` is a separate offline native
view fixture for the temporary debug build.

### Python fallback for public sources

When a source's native scan is empty but its public recipe sitemaps are usable:
```sh
python3 scripts/harvest-recipes.py --sources SOURCE_ID --dry-run
python3 scripts/harvest-recipes.py --sources SOURCE_ID --limit 25 --output /tmp/stocked-verified-queue.txt
```
Use a listed, enabled source ID (`--list`). The fallback follows that publisher's
HTTPS sitemap tree only, observes robots and access limits, and writes candidate
URLs after finding page-level Recipe JSON-LD containing a name, ingredients,
directions, and a photo URL hint. A category or collection page is not a recipe.
It does not fetch the photo, approve rights, import into your data, or publish
anything. Add the resulting URLs to Stocked Mac's Queue and review each image
and redistribution rights before approving a share. Publisher or robots
refusals are not retried by changing identity or routes.

Each run is paced with a per-source request/time budget. Within a source the
script remembers robots rules and previously visited sitemap/recipe URLs; on
interruption or when the run budget expires it checkpoints completed sources.
The fallback deliberately may miss sources that require JavaScript, redirects,
cross-host sitemaps, or have incomplete metadata. Do not work around a
publisher's access restrictions. No external Python package is needed.
