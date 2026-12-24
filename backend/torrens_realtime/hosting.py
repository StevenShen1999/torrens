"""Where the timetable is published, and the names that say so.

The builder (builder.py) writes the timetable into one S3 bucket. The bucket is
private; a CloudFront distribution in front of it is the only way in. The app
and the poller read the manifest over HTTPS from that distribution and resolve
the bundle's address against the manifest's own, so the manifest names its
bundle by a relative path and nothing in the bucket names a host.

    manifest.json                                         the newest timetable
    bundles/feed-<version>-v<schema>/torrens-<version>.sqlite.xz

A bundle's key carries its feed version and its format, so one key only ever
holds one sequence of bytes and may be cached for good. The manifest's key
never changes, so it is cached for a minute.

Everything here is a plain value or a pure function: the builder, the poller,
the deploy template's tests and the docs all take these names from this file.
"""

# Environment variables.
ENV_MANIFEST_URL = "TORRENS_MANIFEST_URL"  # the poller: where the published manifest is read, over HTTPS
ENV_BUCKET = "TORRENS_BUCKET"  # the builder: the bucket it publishes into
ENV_TABLE = "TORRENS_TABLE"  # the feed table, which also holds the builder's two leases

# Objects in the bucket.
MANIFEST_KEY = "manifest.json"
# What the pipeline is given as --bundle-url-base. It is relative, so the
# manifest's bundle.url is the bundle's key, and resolves beside the manifest.
BUNDLE_URL_BASE = "bundles/feed-{version}-v{schema}"
MANIFEST_TYPE = "application/json"
BUNDLE_TYPE = "application/x-xz"
MANIFEST_CACHE = "public, max-age=60"
BUNDLE_CACHE = "public, max-age=31536000, immutable"

# The builder holds two leases in the feed table (Store.take_lease).
#
# One build at a time. The account's concurrency quota is too small to reserve
# a single copy for the builder, so a build holds the build lease. It outlasts
# the builder's 240 s timeout and has run out by the time the schedule comes
# round again, five minutes on.
BUILD_LEASE_KEY = "build.lease"
BUILD_LEASE_SECONDS = 270
# One build from the schedule every half hour. A scheduled run that has to
# build takes the retry lease first, and leaves the build lease alone when it
# does not get it. So whatever a build ends in (published, refused, the feed
# not newer, a failure), the schedule waits before it downloads the feed again.
# A run by hand neither takes this lease nor waits for it.
BUILD_RETRY_KEY = "build.retry"
# A little under the half hour: the schedule's sixth run after an attempt
# starts 1,800 s after that attempt's run did, give or take a second, and it
# must find the lease run out.
BUILD_RETRY_SECONDS = 1770

# What a run of the builder reports under "build": one of these, or
# "failed: <one word>". Fixed words, like every outcome the backend logs.
BUILD_PUBLISHED = "published"  # a new bundle and manifest are in the bucket
BUILD_NOTHING_NEW = "nothing new"  # what is published is already built from the publisher's feed
BUILD_WAITING = "waiting"  # there is something to build, but the schedule tried in the last half hour
BUILD_BUSY = "busy"  # another build holds the build lease
BUILD_REFUSED = "refused"  # the new feed failed the pipeline's checks: nothing was published


def bundle_key(manifest: dict) -> str:
    """The key of the bundle a manifest names: its bundle.url, which must be a
    plain relative path. Raises ValueError for anything else, so that nothing
    is ever written outside the layout above or under a name a URL could
    not reach."""
    try:
        url = manifest["bundle"]["url"]
    except (KeyError, TypeError):
        raise ValueError("the manifest names no bundle") from None
    if not isinstance(url, str) or not url:
        raise ValueError("the manifest names no bundle")
    if "://" in url or url.startswith("/") or any(mark in url for mark in "?#\\%") or url != url.strip():
        raise ValueError("the bundle's address is not a relative path")
    parts = url.split("/")
    if any(part in ("", ".", "..") for part in parts):
        raise ValueError("the bundle's address is not a relative path")
    if url == MANIFEST_KEY:
        raise ValueError("the bundle's address is the manifest's")
    return url
