#!/usr/bin/env python3
"""Check the documentation the chart ships and links to.

Three defects a Markdown renderer hides from CI are checked here:

  * a relative link whose target does not exist - it renders as text and only
    a reader discovers it;
  * a link to a heading that has been renamed - the anchor silently stops
    scrolling to anything;
  * a values example that no longer renders - `server_name:` is required, the
    schema rejects a stale key, and a snippet that fails `helm template` is
    documentation for an install that cannot exist.

The scan covers README.md, docs/*.md, charts/tuwunel/README.md and AGENTS.md.
External `http(s)://` links are skipped (they are flaky from CI) unless
`--check-external` is passed. Anchors are compared with GitHub's slug rules:
lowercase, spaces to hyphens, punctuation stripped, duplicates suffixed -1,
-2, ....

A fenced `yaml` block is rendered through the chart when it holds a top-level
`server_name:` and no `apiVersion:` (a rendered manifest is not a values file;
a comment or a nested key is not a values file either); a line
`<!-- no-docs-check -->` directly above the fence opts the block out.

usage: hack/docs-check.py [--check-external] [--root <repository root>]

Exits 0 when every link, anchor and snippet checks out, and 1 with every
finding printed as a `::error::` line otherwise.
"""

import argparse
import pathlib
import re
import subprocess
import sys
import tempfile
import urllib.parse
import urllib.request

TARGETS = ("README.md", "AGENTS.md", "docs/*.md", "charts/tuwunel/README.md")
CHART = "charts/tuwunel"

FENCE = re.compile(r"^\s*(?P<fence>`{3,}|~{3,})\s*(?P<info>[A-Za-z0-9_+.-]*)\s*$")
LINK = re.compile(
    r"!?\[(?P<text>[^\]]*)\]\(\s*(?P<target><[^>]*>|[^)\s]+)"
    r"(?:\s+(?:\"[^\"]*\"|'[^']*'))?\s*\)"
)
ATX_HEADING = re.compile(r"^\s{0,3}(#{1,6})\s+(?P<text>.*?)\s*#*\s*$")
SCHEME = re.compile(r"^[A-Za-z][A-Za-z0-9+.-]*:")


def slugify(text):
    """GitHub's heading anchor for one heading's text."""
    text = re.sub(r"<[^>]*>", "", text)
    text = re.sub(r"!\[([^\]]*)\]\([^)]*\)", r"\1", text)
    text = re.sub(r"\[([^\]]*)\]\([^)]*\)", r"\1", text)
    text = text.replace("`", "").replace("\\", "")
    text = text.strip().lower()
    return "".join(ch if (ch.isalnum() or ch in "-_") else "-" if ch == " " else ""
                   for ch in text)


class Document:
    """One scanned file: its text, headings, slugs and fenced blocks."""

    def __init__(self, path, display):
        self.path = path
        self.display = display
        self.lines = path.read_text(encoding="utf-8").splitlines()
        self.slugs = {}
        self.fences = []
        self._parse()

    def _parse(self):
        seen = {}
        fence = None
        info = ""
        start = 0
        block = []
        for index, line in enumerate(self.lines):
            match = FENCE.match(line)
            if fence is None:
                if match:
                    fence, info, start, block = match.group("fence"), match.group("info"), index, []
                    continue
                heading = ATX_HEADING.match(line)
                if heading:
                    slug = slugify(heading.group("text"))
                    count = seen.get(slug, 0)
                    seen[slug] = count + 1
                    self.slugs[slug if count == 0 else f"{slug}-{count}"] = index + 1
            else:
                if match and match.group("fence")[0] == fence[0] and len(match.group("fence")) >= len(fence):
                    self.fences.append({
                        "info": info,
                        "start": start + 1,
                        "body": "\n".join(block) + ("\n" if block else ""),
                        "preceding": self.lines[start - 1] if start else "",
                    })
                    fence = None
                    continue
                block.append(line)

    def links(self):
        """Inline link targets on the lines outside fenced code."""
        found = []
        fence = None
        for index, line in enumerate(self.lines, start=1):
            match = FENCE.match(line)
            if fence is None:
                if match:
                    fence = match.group("fence")
                    continue
                # A link inside an inline code span is an example, not a link:
                # schema patterns and error strings carry `[...](...)` shapes.
                for link in LINK.finditer(re.sub(r"`[^`\n]*`", "", line)):
                    target = link.group("target")
                    if target.startswith("<") and target.endswith(">"):
                        target = target[1:-1]
                    found.append((index, target))
            elif match and match.group("fence")[0] == fence[0] and len(match.group("fence")) >= len(fence):
                fence = None
        return found


def external_ok(url):
    request = urllib.request.Request(url, method="HEAD", headers={"User-Agent": "tuwunel-docs-check"})
    try:
        with urllib.request.urlopen(request, timeout=10) as response:
            return 200 <= response.status < 400
    except Exception:
        return False


def check_links(document, docs, root, errors, check_external):
    for line, target in document.links():
        original = target
        if target.startswith("#"):
            anchor = urllib.parse.unquote(target[1:])
            if anchor and anchor not in document.slugs:
                errors.append(
                    f"{document.display}:{line}: no heading has the anchor #{anchor} ({original})")
            continue
        if SCHEME.match(target):
            if check_external and target.startswith(("http://", "https://")) and not external_ok(target):
                errors.append(f"{document.display}:{line}: external link does not resolve ({original})")
            continue
        path_part, _, fragment = target.partition("#")
        path_part = path_part.partition("?")[0]
        if not path_part:
            continue
        path_part = urllib.parse.unquote(path_part)
        candidate = (document.path.parent / path_part if not path_part.startswith("/")
                     else root / path_part.lstrip("/"))
        try:
            resolved = candidate.resolve()
        except OSError:
            resolved = candidate
        target_document = docs.get(resolved)
        if target_document is None and resolved.suffix == ".md":
            # A link may point at a Markdown file outside the scanned set
            # (CHANGELOG.md, for instance); its heading anchors are still
            # checkable, so load it on demand.
            try:
                target_document = Document(resolved, str(resolved.relative_to(root)))
            except (OSError, ValueError):
                target_document = None
            if target_document is not None:
                docs[resolved] = target_document
        if not resolved.exists():
            errors.append(
                f"{document.display}:{line}: relative link target does not exist ({original})")
            continue
        if fragment and target_document is not None:
            anchor = urllib.parse.unquote(fragment)
            if anchor and anchor not in target_document.slugs:
                errors.append(
                    f"{document.display}:{line}: {path_part} has no heading with the anchor #{anchor} ({original})")


def check_snippets(document, root, errors):
    for fence in document.fences:
        if fence["info"] not in ("yaml", "yml"):
            continue
        if "<!-- no-docs-check -->" in fence["preceding"]:
            continue
        body = fence["body"]
        if not re.search(r"(?m)^server_name\s*:", body):
            continue
        if re.search(r"(?m)^\s*apiVersion\s*:", body):
            continue
        with tempfile.NamedTemporaryFile("w", suffix=".yaml", delete=False, encoding="utf-8") as handle:
            handle.write(body)
            values = handle.name
        try:
            result = subprocess.run(
                ["helm", "template", "docs-check", str(root / CHART), "-f", values],
                cwd=str(root), text=True, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        except FileNotFoundError:
            errors.append(
                f"{document.display}:{fence['start']}: helm is not on PATH, so the values snippet cannot be checked")
            return
        finally:
            pathlib.Path(values).unlink(missing_ok=True)
        if result.returncode != 0:
            detail = (result.stderr or "").strip().splitlines()
            reason = detail[-1] if detail else f"helm template exited {result.returncode}"
            errors.append(
                f"{document.display}:{fence['start']}: the values snippet does not render ({reason})")


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--check-external", action="store_true",
                        help="also request every http(s) link (slow and flaky)")
    parser.add_argument("--root", default=str(pathlib.Path(__file__).resolve().parents[1]),
                        help="repository root to scan from")
    args = parser.parse_args(argv[1:])
    root = pathlib.Path(args.root).resolve()

    paths = []
    for pattern in TARGETS:
        paths.extend(sorted(root.glob(pattern)))
    documents = []
    for path in dict.fromkeys(paths):
        documents.append(Document(path, str(path.relative_to(root))))
    if not documents:
        print(f"::error::no documentation matched {', '.join(TARGETS)} under {root}")
        return 1

    docs = {document.path.resolve(): document for document in documents}
    errors = []
    for document in documents:
        check_links(document, docs, root, errors, args.check_external)
        check_snippets(document, root, errors)

    for error in errors:
        print(f"::error::{error}")
    if errors:
        return 1
    print(f"docs check passed: {len(documents)} files, {sum(len(d.slugs) for d in documents)} "
          "headings, links and values snippets")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
