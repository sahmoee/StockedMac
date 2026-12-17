# Stocked Mac Recipe Importer

The Mac's main window is Sites, Search, Queue, and Shared Catalogue. Submit one public HTTPS
site or listing URL per line, optionally with a name before `|`, or open a
UTF‑8 text/CSV list. The scanner uses the source registry, crawl limits and
cache. Opening a saved report is offline; scanning never queues or imports it.

Select recipes to queue, then use Import & Share. A mixed-site queue advances
one source at a time. Confirm a public license or rights reference for the
selected source batch, covering each recipe and its photo. An eligible, valid
public photo is mandatory. Missing, unsafe or unlicensed photos leave recipes in
Queue for review. No general private-import button is offered on Mac.
The queue is durable and can be reordered. Failed, ineligible or updated recipes
remain in Queue with reasons. Imported recipes are listed in Shared Catalogue,
first and marked Imported, with one combined count; a recipe the catalogue feed
already returns is shown once. Existing recipes are preserved without migration or
automatic publication; export is under Shared Catalogue → Options.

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

### Recipe quality

Every import is checked against the Stocked standards checklist
(`RecipeDraft.standards`): a title that reads like a recipe, two or more
ingredients, amounts on most ingredients (lines like "salt to taste" are exempt),
a method, no leftover HTML, a usable photo on disk and a source link. A recipe that
fails stays out of the shared catalogue and Queue lists what it needs. Publisher
HTML entities are decoded when a page is imported.

To check saved imports with the same rules (read-only):
```sh
scripts/audit-recipes.sh                         # this Mac's saved imports
scripts/audit-recipes.sh --urls /tmp/fix.txt     # also list links to import again
```
Paste the written links into Queue to import those recipes again. The script exits
1 when any recipe needs fixes, so it can run on a schedule or in CI.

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

### Recipe drop folder and Oaklyn Recipe Scout

Importer → Recipe drop folder watches one folder while Stocked is running: at launch, whenever
the app becomes active, and every 30 seconds. A file is queued after two matching observations
at least 2 seconds apart, so every check runs twice a few seconds apart. Queued files whose file
has disappeared are dropped from the queue. Nothing is imported, published or shared until you
review a file.

On the iMac, Oaklyn Recipe Scout (`com.sowens.oaklyn.recipe-scout`, every 6 hours) supplies this
folder. It reads this repo's `default-sources.json` (sitemap sources only), honours robots.txt,
each source's delay and daily request limit, and identifies as `StockedHarvester/1.0`. It keeps
only schema.org recipes that pass the same rules as the Recipe quality checks above, verifies
each photo (decodable, over 4,096 bytes, shortest side at least 120 px) and embeds it as JPEG
`photo_data`. A SQLite record stops repeat deliveries. Batches of up to 40 recipes are written
atomically as `oaklyn-recipes-<timestamp>.json` to
`~/Library/Application Support/Oaklyn/Stocked Recipe Inbox`. The service stops producing while
6 batches are waiting and deletes its own batches after 14 days.

Connect it once with **Connect Oaklyn inbox…** in the Recipe drop folder card. Status:
`/usr/bin/python3 ~/Library/Application\ Support/Oaklyn/Core/oaklyn_recipe_scout.py --status`.
Trial without delivering: `--dry-run`. Tests: `test_oaklyn_recipe_scout.py` beside the script.
Stop: `launchctl bootout gui/$(id -u)/com.sowens.oaklyn.recipe-scout`.
