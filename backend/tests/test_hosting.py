"""The names the builder, the poller and the deploy template share."""

import unittest

from torrens_realtime import hosting
from torrens_realtime.hosting import bundle_key


def manifest(url) -> dict:
    return {"feed_version": 1735, "schema_version": 2, "bundle": {"url": url}}


class LayoutTests(unittest.TestCase):
    def test_a_bundles_key_carries_its_feed_and_its_format(self):
        base = hosting.BUNDLE_URL_BASE.replace("{version}", "1735").replace("{schema}", "2")

        self.assertEqual(base, "bundles/feed-1735-v2")
        self.assertEqual(bundle_key(manifest(base + "/torrens-1735.sqlite.xz")), "bundles/feed-1735-v2/torrens-1735.sqlite.xz")

    def test_the_base_is_relative_so_the_manifest_names_no_host(self):
        self.assertNotIn("://", hosting.BUNDLE_URL_BASE)
        self.assertFalse(hosting.BUNDLE_URL_BASE.startswith("/"))

    def test_the_manifest_is_cached_briefly_and_a_bundle_for_good(self):
        self.assertEqual(hosting.MANIFEST_CACHE, "public, max-age=60")
        self.assertEqual(hosting.BUNDLE_CACHE, "public, max-age=31536000, immutable")

    def test_the_lease_outlasts_a_build_and_ends_before_the_next_run(self):
        self.assertGreater(hosting.BUILD_LEASE_SECONDS, 240)  # the builder's timeout
        self.assertLess(hosting.BUILD_LEASE_SECONDS, 300)  # its schedule

    def test_the_schedule_tries_a_build_again_after_half_an_hour(self):
        # The run six ticks after an attempt (1,800 s on) must find it run out; the one before must not.
        self.assertLess(hosting.BUILD_RETRY_SECONDS, 6 * 300)
        self.assertGreater(hosting.BUILD_RETRY_SECONDS, 5 * 300 + 240)
        self.assertGreater(hosting.BUILD_RETRY_SECONDS, hosting.BUILD_LEASE_SECONDS)

    def test_the_two_leases_are_two_items(self):
        self.assertEqual((hosting.BUILD_LEASE_KEY, hosting.BUILD_RETRY_KEY), ("build.lease", "build.retry"))

    def test_the_outcomes_are_fixed_words(self):
        outcomes = [hosting.BUILD_PUBLISHED, hosting.BUILD_NOTHING_NEW, hosting.BUILD_WAITING, hosting.BUILD_BUSY, hosting.BUILD_REFUSED]
        self.assertEqual(outcomes, ["published", "nothing new", "waiting", "busy", "refused"])


class BundleKeyTests(unittest.TestCase):
    def test_a_bare_file_name_is_a_key(self):
        self.assertEqual(bundle_key(manifest("torrens-1735.sqlite.xz")), "torrens-1735.sqlite.xz")

    def test_an_address_with_a_host_is_refused(self):
        for url in ("https://example.com/torrens-1735.sqlite.xz", "//example.com/b.xz", "file:///tmp/b.xz"):
            with self.subTest(url=url), self.assertRaises(ValueError):
                bundle_key(manifest(url))

    def test_a_path_that_leaves_the_layout_is_refused(self):
        for url in ("/bundles/b.xz", "../b.xz", "bundles/../../b.xz", "bundles//b.xz", "./b.xz", "bundles/b.xz/", "a\\b.xz"):
            with self.subTest(url=url), self.assertRaises(ValueError):
                bundle_key(manifest(url))

    def test_a_query_or_an_escape_is_refused(self):
        for url in ("b.xz?x=1", "b.xz#top", "bundles/%2e%2e/b.xz", " b.xz", "b.xz\n"):
            with self.subTest(url=url), self.assertRaises(ValueError):
                bundle_key(manifest(url))

    def test_the_manifests_own_key_is_refused(self):
        with self.assertRaises(ValueError):
            bundle_key(manifest(hosting.MANIFEST_KEY))

    def test_a_manifest_without_a_bundle_is_refused(self):
        for broken in ({}, {"bundle": None}, {"bundle": {}}, {"bundle": {"url": ""}}, {"bundle": {"url": 7}}, None):
            with self.subTest(manifest=broken), self.assertRaises(ValueError):
                bundle_key(broken)


if __name__ == "__main__":
    unittest.main()
