#!/usr/bin/env python3
"""Network-free fixture tests for the optional Stocked fallback."""
import importlib.util
import json
from pathlib import Path
import unittest
from unittest import mock

SPEC = importlib.util.spec_from_file_location("harvest_recipes", Path(__file__).with_name("harvest-recipes.py"))
h = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(h)
ROOT = "https://publisher.example/"
CAKE = ROOT + "birthday-cake"
COOKOUT = ROOT + "cookouts"
RECIPE = {"@type":"Recipe", "name":"Birthday Cake", "recipeIngredient":["1 cup flour"],
          "recipeInstructions":[{"@type":"HowToStep", "text":"Mix the ingredients."}],
          "image":"https://images.publisher.example/cake.jpg"}


def html(*nodes, canonical=None):
    link = f'<link rel="canonical" href="{canonical}">' if canonical else ""
    return ("<html>"+link+"".join('<script type="application/ld+json">'+json.dumps(n)+"</script>"
                                  for n in nodes)+"</html>").encode()


class RecipeFallback(unittest.TestCase):
    def test_page_recipe_and_exact_type(self):
        self.assertTrue(h.page_is_recipe(html(RECIPE), CAKE))
        self.assertTrue(h.page_is_recipe(html(dict(RECIPE, **{"@type":["https://schema.org/Recipe", "HowTo"]})), CAKE))
        self.assertFalse(h.page_is_recipe(html(dict(RECIPE, **{"@type":"NotARecipe"})), CAKE))
        self.assertFalse(h.page_is_recipe(html(dict(RECIPE, recipeInstructions=[])), CAKE))
        self.assertFalse(h.page_is_recipe(html(dict(RECIPE, image=None)), CAKE))

    def test_hubs_related_and_external_canonical(self):
        self.assertFalse(h.page_is_recipe(html({"@type":"ItemList", "itemListElement":[RECIPE]}), COOKOUT))
        self.assertFalse(h.page_is_recipe(html({"@type":"CollectionPage"}, RECIPE), COOKOUT))
        self.assertFalse(h.page_is_recipe(html({"@graph":[RECIPE]}), COOKOUT))
        self.assertFalse(h.page_is_recipe(html(RECIPE,canonical=COOKOUT), CAKE))
        self.assertFalse(h.page_is_recipe(html(dict(RECIPE,url=CAKE)), COOKOUT))

    def test_webpage_entity_and_structured_steps(self):
        r = dict(RECIPE, **{"@id":CAKE+"#recipe"})
        self.assertTrue(h.page_is_recipe(html({"@graph":[{"@type":"WebPage","mainEntity":{"@id":r["@id"]}},r]}), CAKE))
        self.assertTrue(h.page_is_recipe(html({"@type":"WebPage","mainEntity":RECIPE}), CAKE))
        self.assertFalse(h.page_is_recipe(html({"@type":"WebPage","relatedLink":RECIPE}), CAKE))

    def test_only_public_https_source_hosts(self):
        allowed = {"publisher.example"}
        self.assertEqual(h._url_on_hosts(CAKE, allowed), CAKE)
        for bad in ["http://publisher.example/birthday-cake", "https://other.example/a",
                    "https://user@publisher.example/a", ROOT+"birthday-cake?secret=a",
                    ROOT+"birthday-cake#card", "https://publisher.example:444/a", ROOT+"abc\\def"]:
            self.assertIsNone(h._url_on_hosts(bad, allowed))
        with mock.patch.object(h.socket, "getaddrinfo", return_value=[(0, 0, 0, "", ("10.0.0.1",443))]):
            with self.assertRaises(ValueError): h._public_address("publisher.example")

    def test_sitemap_rejects_collection_deduplicates_and_never_follows_other_host(self):
        reader = h.SourceReader({"baseURL":ROOT, "dailyRequestLimit":12})
        root_map = ROOT+"sitemap.xml"
        pages = {root_map:(("<urlset>"+"".join(f"<url><loc>{u}</loc></url>"
                           for u in [COOKOUT, CAKE, CAKE, "https://other.example/else"])+"</urlset>").encode(),"text/xml"),
                 CAKE:(html(RECIPE), "text/html"), COOKOUT:(html({"@type":"CollectionPage"},RECIPE),"text/html")}
        with mock.patch.object(reader, "fetch", side_effect=lambda url:pages[url]) as request:
            self.assertEqual(h.harvest_sitemap(reader,root_map,[],[],10,False),[CAKE])
            self.assertEqual(request.call_count,3)
            self.assertEqual(h.harvest_sitemap(reader,root_map,[],[],10,False),[])
            self.assertEqual(request.call_count,3)

    def test_robots_reused_and_restrictions_stay_in_force(self):
        reader = h.SourceReader({"baseURL":ROOT})
        with mock.patch.object(reader,"_request",return_value=(b"User-agent: *\nDisallow: /cookouts\n","text/plain")) as req:
            self.assertFalse(reader.allowed(COOKOUT))
            self.assertTrue(reader.allowed(CAKE))
            self.assertEqual(req.call_count,1)
        with mock.patch.object(reader, "_request", side_effect=h.SourceAccessLimited(CAKE,429)):
            with self.assertRaises(h.SourceAccessLimited): reader.fetch(CAKE)

    def test_access_limit_keeps_already_verified_candidates(self):
        sitemap = ROOT + "sitemap.xml"
        urls = "<urlset><url><loc>"+CAKE+"</loc></url><url><loc>"+COOKOUT+"</loc></url></urlset>"
        def fetch(reader, url):
            if url == sitemap: return urls.encode(), "text/xml"
            if url == CAKE: return html(RECIPE), "text/html"
            raise h.SourceAccessLimited(url, 429)
        source = {"id":"fake", "baseURL":ROOT, "sitemapURLs":[sitemap]}
        with mock.patch.object(h.SourceReader,"fetch",fetch):
            self.assertEqual(h.harvest_source(source,10,False,False),[CAKE])
            self.assertEqual(source["health"],"paused")
            self.assertFalse(source["discoveryEnabled"])

    def test_expired_budget_and_dry_run_no_network(self):
        src={"id":"fake","baseURL":ROOT,"sitemapURLs":[ROOT+"sitemap.xml"]}
        with mock.patch.object(h.SourceReader,"fetch",side_effect=AssertionError("unexpected network")):
            self.assertEqual(h.harvest_source(src,10,False,True),[])
            self.assertEqual(h.harvest_source(src,10,False,False,run_deadline=0),[])

    def test_redirect_refusal_and_bounded_gzip(self):
        reader = h.SourceReader({"baseURL":ROOT})
        resp = mock.MagicMock()
        resp.__enter__.return_value = resp
        response = mock.MagicMock()
        response.deadline = float("inf")
        response.getresponse.return_value = resp
        with mock.patch.object(h,"_public_address",return_value="8.8.8.8"), mock.patch.object(h,"PublicHTTPS",return_value=response), mock.patch.object(h.time,"sleep"):
            resp.status=302
            with self.assertRaises(h.urllib.error.HTTPError): reader._request(CAKE,128)
            resp.status=200
            resp.getheader.side_effect=lambda n,default: "gzip" if n=="Content-Encoding" else default
            resp.read1.side_effect=[h.gzip.compress(b"A"*512),b""]
            with self.assertRaises(ValueError): reader._request(CAKE,128)


if __name__ == "__main__":
    unittest.main()
