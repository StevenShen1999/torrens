"""Turns the HTML the publisher puts in alert text into plain text.

    <p>Buses turn left.</p><ul><li>Stop 4</li><li>Stop&nbsp;5</li></ul>

becomes

    Buses turn left.

    - Stop 4
    - Stop 5

Standard library only. It never raises: markup the parser cannot read is
stripped crudely instead.
"""

import html
import re
from html.parser import HTMLParser

ELLIPSIS = "…"

# A paragraph break (one blank line) before and after these.
_PARAGRAPHS = {"p", "h1", "h2", "h3", "h4", "h5", "h6", "blockquote", "table", "ul", "ol"}
# A line break before and after these.
_BLOCKS = {"div", "li", "tr", "section", "article", "header", "footer", "pre", "hr"}
_LISTS = {"ul", "ol"}
# A space between table cells.
_CELLS = {"td", "th"}
# Their content is code, not text.
_HIDDEN = {"script", "style"}

_MARKUP = re.compile(r"<[A-Za-z/!?]|&(?:#[0-9]+|#[xX][0-9A-Fa-f]+|[A-Za-z][A-Za-z0-9]*);")
_SPACES = re.compile(r"[ \t\r\n\f\v\u00a0]+")
_TAG = re.compile(r"<[^>]*>")


def to_plain_text(text: str | None, limit: int | None = None) -> str | None:
    """Plain text for `text`, or None when nothing is left.

    Text with no tag and no entity passes through unchanged. With `limit`, a
    longer result is cut at a word boundary and ends with "…", within the limit.
    """
    if text is None:
        return None
    if _MARKUP.search(text):
        try:
            parser = _Parser()
            parser.feed(text)
            parser.close()
            text = parser.result()
        except Exception:  # odd markup must never fail a request
            text = _crude(text)
    text = text.strip()
    if limit is not None and len(text) > limit:
        text = _cut(text, limit)
    return text or None


class _Parser(HTMLParser):
    def __init__(self):
        super().__init__(convert_charrefs=True)
        self._out: list[str] = []
        self._breaks = 0  # line breaks owed before the next text: 0, 1 or 2
        self._bullet = False  # the next text starts a list item
        self._space = False  # a space is owed before the next text on this line
        self._hidden = 0
        self._lists = 0  # how many lists we are inside
        self._items = 0  # how many list items we are inside

    def handle_starttag(self, tag, attrs):
        if tag in _HIDDEN:
            self._hidden += 1
        elif tag == "br":
            self._breaks = min(self._breaks + 1, 2)
        elif tag in _PARAGRAPHS:
            self._paragraph()
        elif tag in _BLOCKS:
            self._breaks = max(self._breaks, 1)
        elif tag in _CELLS:
            self._space = True
        if tag in _LISTS:
            self._lists += 1
        elif tag == "li":
            # HTML lets </li> be left out: a new item closes the one before it.
            self._items = min(self._items, max(self._lists - 1, 0)) + 1
            self._bullet = True

    def handle_endtag(self, tag):
        if tag in _LISTS:
            self._lists = max(self._lists - 1, 0)
            self._items = min(self._items, self._lists)
        elif tag == "li":
            self._items = max(self._items - 1, 0)
        if tag in _HIDDEN:
            self._hidden = max(self._hidden - 1, 0)
        elif tag in _PARAGRAPHS:
            self._paragraph()
        elif tag in _BLOCKS:
            self._breaks = max(self._breaks, 1)

    def _paragraph(self):
        # Inside a list item a paragraph is only a new line, so items stay together.
        self._breaks = max(self._breaks, 1) if self._items else 2

    def handle_data(self, data):
        if self._hidden:
            return
        words = _SPACES.sub(" ", data)
        if not words.strip():
            self._space = self._space or bool(words)
            return
        if self._out and self._breaks:
            self._out.append("\n" * self._breaks)
        elif self._out and (self._space or words[0] == " "):
            self._out.append(" ")
        if self._bullet:
            self._out.append("- ")
        self._out.append(words.strip())
        self._breaks = 0
        self._bullet = False
        self._space = words[-1] == " "

    def result(self) -> str:
        return "".join(self._out)


def _crude(text: str) -> str:
    return _SPACES.sub(" ", html.unescape(_TAG.sub(" ", text)))


def _cut(text: str, limit: int) -> str:
    """The longest whole-word start of `text` that fits in `limit` with the "…"."""
    room = limit - len(ELLIPSIS)
    head = text[:room]
    if not text[room].isspace():  # the cut falls inside a word: drop that word
        words = head.rsplit(None, 1)
        if len(words) == 2:
            head = words[0]
    return head.rstrip() + ELLIPSIS
