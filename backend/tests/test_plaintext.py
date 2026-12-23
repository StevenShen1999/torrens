import unittest

from torrens_realtime.plaintext import to_plain_text


class PlainTextTests(unittest.TestCase):
    def test_text_without_markup_passes_through_unchanged(self):
        for text in (
            "Detour - South Road and West Thebarton Road - From Tuesday 10 March",
            "Routes 170, 171 & 172 go to Stop I1",
            "AT&T; 5 < 6 and 7 > 6",
            "two  spaces and a\nline break stay",
            "Stop closure – Adelaide CBD",
        ):
            with self.subTest(text=text):
                self.assertEqual(to_plain_text(text), text)

    def test_the_result_is_trimmed(self):
        self.assertEqual(to_plain_text("  New Years Eve  \n"), "New Years Eve")
        self.assertEqual(to_plain_text("\n<p> Buses turn left. </p>\n"), "Buses turn left.")

    def test_nothing_left_is_none(self):
        for text in (None, "", "   ", "\n", "<p></p>", "<div><div> </div></div>", "&nbsp;", "<br>", "<img src='x.png'>"):
            with self.subTest(text=text):
                self.assertIsNone(to_plain_text(text))

    def test_paragraphs_and_headings_are_separated_by_one_blank_line(self):
        self.assertEqual(to_plain_text("<p>One.</p><p>Two.</p>"), "One.\n\nTwo.")
        self.assertEqual(to_plain_text("<h2>Impacts</h2><p>To city:</p>"), "Impacts\n\nTo city:")
        self.assertEqual(to_plain_text("<p>One.</p>\n\n\n<p></p><p> </p><div></div><p>Two.</p>"), "One.\n\nTwo.")

    def test_divs_and_line_breaks_start_a_new_line(self):
        self.assertEqual(to_plain_text("<div>One</div><div>Two</div>"), "One\nTwo")
        self.assertEqual(to_plain_text("One<br>Two<br/>Three<BR />Four"), "One\nTwo\nThree\nFour")

    def test_at_most_one_blank_line_in_a_row(self):
        self.assertEqual(to_plain_text("a<br><br>b<br><br><br><br>c"), "a\n\nb\n\nc")
        self.assertEqual(to_plain_text("<div><div><div><p>a</p></div></div></div><div><p>b</p></div>"), "a\n\nb")

    def test_list_items_start_with_a_dash_and_stay_together(self):
        html = "<p>Closed stops:</p><ul><li>Stop 19</li><li><p>Stop 20</p></li><li>Stop&nbsp;22</li></ul><p>Thanks.</p>"

        self.assertEqual(to_plain_text(html), "Closed stops:\n\n- Stop 19\n- Stop 20\n- Stop 22\n\nThanks.")

    def test_list_items_without_closing_tags_and_nested_lists(self):
        self.assertEqual(to_plain_text("<ol><li>One<li>Two</ol><p>After</p><p>End</p>"), "- One\n- Two\n\nAfter\n\nEnd")
        self.assertEqual(to_plain_text("<ul><li>Fruit<ul><li>Apple</li></ul></li><li>Veg</li></ul>"), "- Fruit\n- Apple\n- Veg")

    def test_every_other_tag_is_dropped_and_its_text_kept(self):
        self.assertEqual(
            to_plain_text('See <a href="https://example.org/x">the <strong>detour</strong> map</a><span data-x="1">.</span>'),
            "See the detour map.",
        )
        self.assertEqual(to_plain_text("<b>bold</b>text"), "boldtext")
        self.assertEqual(to_plain_text("before<!-- a comment -->after <img src=x> end"), "beforeafter end")

    def test_table_rows_become_lines_and_cells_are_spaced(self):
        html = "<table><tbody><tr><td>Stop 87</td><td>Stop 86</td></tr><tr><td>Stop 88</td><td>Stop 90</td></tr></tbody></table>"

        self.assertEqual(to_plain_text(html), "Stop 87 Stop 86\nStop 88 Stop 90")

    def test_scripts_and_styles_are_dropped_with_their_content(self):
        self.assertEqual(to_plain_text("<style>p{color:red}</style><p>Text</p><script>alert('x')</script>"), "Text")

    def test_entities_are_unescaped(self):
        self.assertEqual(to_plain_text("Fish &amp; chips &lt;here&gt; &quot;now&quot; &#8211; &#x2013; caf&eacute;"), 'Fish & chips <here> "now" – – café')

    def test_a_non_breaking_space_becomes_a_normal_space(self):
        self.assertEqual(to_plain_text("Tuesday 10 March&nbsp;until further notice"), "Tuesday 10 March until further notice")
        self.assertEqual(to_plain_text("<p>a\u00a0b</p>"), "a b")

    def test_runs_of_spaces_collapse(self):
        self.assertEqual(to_plain_text("<p>a   b \n\t c&nbsp;&nbsp; d</p>"), "a b c d")
        self.assertEqual(to_plain_text("<p>  lead</p>  <p>trail  </p>"), "lead\n\ntrail")
        self.assertEqual(to_plain_text("<span>one</span> <span>two</span>\n<span>three</span>"), "one two three")

    def test_the_publishers_own_markup(self):
        html = (
            '<div id="component_1591246"><div id="component_1591246"><p data-start="0" data-end="280">'
            '<span data-teams="true">From the first bus service Tuesday 10 March&nbsp;until further notice, '
            "bus services 286, 287 and 288 will be unable to turn right.</span></p>"
            '<p data-start="282">Buses will instead turn left onto Ashwin Parade.</p>'
            '<p data-is-last-node="">No bus stops will be missed; however a temporary bus stop has been located.</p>'
            "<p>Further information: <a href=\"https://example.org\">Service disruptions</a></p></div></div>"
        )

        self.assertEqual(
            to_plain_text(html),
            "From the first bus service Tuesday 10 March until further notice, bus services 286, 287 and 288 "
            "will be unable to turn right.\n\n"
            "Buses will instead turn left onto Ashwin Parade.\n\n"
            "No bus stops will be missed; however a temporary bus stop has been located.\n\n"
            "Further information: Service disruptions",
        )

    def test_broken_markup_never_raises(self):
        cases = {
            "<p>unclosed": "unclosed",
            "</p>stray close</div>": "stray close",
            "<p <p>>nested open": ">nested open",
            "text <": "text <",
            "<a href='x>quote never closes": None,
            "&#99999999999; &notanentity; &amp": None,
            "<![CDATA[ raw ]]> after": None,
            "<?php echo 1 ?>php": None,
            "<<<>>>": None,
            "<p>" * 2000 + "deep" + "</p>" * 2000: "deep",
            "\x00<p>\ud800</p>": None,
        }
        for html, expected in cases.items():
            with self.subTest(html=html[:30]):
                result = to_plain_text(html)  # must not raise
                self.assertTrue(result is None or isinstance(result, str))
                if expected is not None:
                    self.assertEqual(result, expected)

    def test_falls_back_to_crude_stripping_when_the_parser_fails(self):
        import torrens_realtime.plaintext as plaintext

        class Exploding(plaintext._Parser):
            def feed(self, data):
                raise RuntimeError("the parser gave up")

        original = plaintext._Parser
        plaintext._Parser = Exploding
        try:
            self.assertEqual(to_plain_text("<p>Fish &amp; chips</p><p>now&nbsp;open</p>"), "Fish & chips now open")
        finally:
            plaintext._Parser = original


class LimitTests(unittest.TestCase):
    def test_text_within_the_limit_is_untouched(self):
        self.assertEqual(to_plain_text("abc def", 7), "abc def")
        self.assertEqual(to_plain_text("<p>abc def</p>", 7), "abc def")

    def test_longer_text_is_cut_at_a_word_boundary_and_ends_with_an_ellipsis(self):
        self.assertEqual(to_plain_text("abcd efgh ijkl", 10), "abcd efgh…")
        self.assertEqual(to_plain_text("abcd efgh ijkl", 9), "abcd…")
        self.assertEqual(to_plain_text("word " * 10, 23), "word word word word…")

    def test_the_result_never_exceeds_the_limit(self):
        text = "Passengers are advised to go to the alternative stops. " * 200
        for limit in (50, 51, 52, 53, 54, 55, 4000):
            with self.subTest(limit=limit):
                cut = to_plain_text(text, limit)
                self.assertLessEqual(len(cut), limit)
                self.assertTrue(cut.endswith("…"))
                self.assertFalse(cut[-2].isspace())
                self.assertTrue(text.startswith(cut[:-1]))
                self.assertIn(text[len(cut) - 1], " ")  # the cut fell between two words

    def test_one_word_longer_than_the_limit_is_cut_inside(self):
        self.assertEqual(to_plain_text("x" * 50, 10), "x" * 9 + "…")

    def test_the_limit_counts_the_text_not_the_markup(self):
        html = "<div><p>" + "word " * 700 + "</p></div>" + "<p></p>" * 500  # 3,499 characters of text

        self.assertEqual(to_plain_text(html, 4000), ("word " * 700).strip())

    def test_a_cut_may_fall_on_a_line_break(self):
        self.assertEqual(to_plain_text("<p>abcd</p><p>efgh ijkl</p>", 8), "abcd…")


if __name__ == "__main__":
    unittest.main()
