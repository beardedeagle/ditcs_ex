"""Validate local links and anchors in the generated ExDoc site, offline."""
from html.parser import HTMLParser
from pathlib import Path
from urllib.parse import unquote, urlsplit


class Page(HTMLParser):
    def __init__(self, path):
        super().__init__()
        self.ids = set()
        self.links = []
        self.feed(path.read_text(encoding="utf-8"))
        self.close()

    def handle_starttag(self, tag, attrs):
        fields = dict(attrs)
        if "id" in fields:
            self.ids.add(fields["id"])
        # ExDoc reserves this optional script for the docs host.
        if tag == "script" and fields.get("src") == "docs_config.js":
            return
        for field in ("href", "src"):
            if fields.get(field):
                self.links.append(fields[field])


root = Path("doc").resolve()
pages = {path: Page(path) for path in root.glob("*.html")}
if root / "readme.html" not in pages or root / "DITCSet.html" not in pages:
    raise SystemExit("Missing guide or API pages. Run mix docs first.")

errors = []
for path, page in pages.items():
    for href in page.links:
        url = urlsplit(href)
        if url.scheme or url.netloc:
            continue
        target = (root / unquote(url.path)).resolve() if url.path else path
        if not target.is_relative_to(root) or not target.is_file():
            errors.append(f"{path.name} links to missing file {href}")
        elif target in pages and url.fragment and unquote(url.fragment) not in pages[target].ids:
            errors.append(f"{path.name} links to missing anchor {href}")

if errors:
    raise SystemExit("\n".join(errors))
print(f"Checked local links in {len(pages)} generated pages")
