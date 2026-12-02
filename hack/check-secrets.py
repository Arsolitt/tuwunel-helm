#!/usr/bin/env python3
"""Fail when a tracked YAML file carries an unencrypted Kubernetes Secret.

A Secret committed as YAML is readable by anyone who can read the repository,
and `.gitignore` is not a control: `git add -f`, a backup/sync tool or a tree
copy all bypass it. This repository had exactly that shape in `.tmp/` (a
`kind: Secret` with plaintext `stringData` under a `.sops.yaml` name, without
`sops:` metadata), so the gate looks for the pattern rather than the directory.

The default invocation asks git for the tracked files and checks every
`.yaml`/`.yml` one:

  * a document with `kind: Secret`, a non-empty `stringData` and no top-level
    `sops:` mapping is a finding - `stringData` is what Kubernetes writes in
    clear; `data:` is the base64 form users may intentionally commit, so it is
    not this gate's signal.
  * a tracked `*.sops.yaml`/`*.sops.yml` file whose documents carry no
    top-level `sops:` mapping is a finding: the suffix claims encryption that
    is not there.
  * every document is parsed with `safe_load_all`, because a Secret can be the
    second document of a multi-document file. A file that cannot be parsed is
    a finding, not a skip: a gate that cannot read a file must not pass it.
    Helm chart templates are Go templates, so their `{{ ... }}` actions are
    removed before the parse: the surrounding YAML (and a literal Secret in it)
    stays visible, and the remainder still has to parse.

`--path DIR` scans a directory tree instead of the tracked list, for local use
and for the self-test. `.git`, `node_modules` and `.tmp` are skipped during
the walk (point `--path` directly at one to scan it); the same Secret and
suffix rules apply. Only YAML files are opened.

usage: hack/check-secrets.py [--path DIR]
       hack/check-secrets.py --self-test

Exits 0 when every scanned file is clean, 1 on findings (or a failed
self-test), and 2 on a usage error or an unusable repository/argument. The
`lint` job in .github/workflows/ci.yaml runs the default mode; the self-test
writes its fixtures to a temporary directory and never touches the repository.
Findings print the path and the field only, never the secret value.
"""

import argparse
import os
import re
import subprocess
import sys
import tempfile

try:
    import yaml
except ImportError:  # the lint job's Python already imports yaml elsewhere
    sys.stderr.write("check-secrets: PyYAML is required (pip install pyyaml)\n")
    sys.exit(2)

YAML_SUFFIXES = (".yaml", ".yml")
SOPS_SUFFIXES = (".sops.yaml", ".sops.yml")
SKIP_DIRS = {".git", "node_modules", ".tmp"}

PLAINTEXT = "plaintext Secret stringData without sops metadata"
NO_SOPS = "sops-suffixed file carries no sops metadata"

# Helm chart templates are Go templates, not YAML documents: an action such as
# `{{- if .Values.x }}` makes the raw file unparseable, yet the file can still
# carry a literal Secret. Removing the actions exposes the surrounding YAML
# document structure; a template whose remaining text is not valid YAML is
# still a finding. Non-template YAML is parsed untouched.
TEMPLATE_ACTION = re.compile(r"\{\{.*?\}\}", re.S)
TEMPLATE_DIR = "/templates/"


def is_template(path):
    return TEMPLATE_DIR in path.replace(os.sep, "/")


def is_secret(doc):
    return isinstance(doc, dict) and doc.get("kind") == "Secret"


def has_sops(doc):
    return isinstance(doc, dict) and isinstance(doc.get("sops"), dict)


def scan_file(path):
    """Return [(path, message)] for one YAML file; never include values."""
    try:
        with open(path, "r", encoding="utf-8") as handle:
            text = handle.read()
    except UnicodeDecodeError:
        return [(path, "not UTF-8 text")]
    except OSError as exc:
        return [(path, "cannot read file: %s" % (exc.strerror or exc))]

    if is_template(path):
        text = TEMPLATE_ACTION.sub("", text)

    try:
        docs = [doc for doc in yaml.safe_load_all(text) if doc is not None]
    except yaml.YAMLError as exc:
        mark = getattr(exc, "problem_mark", None)
        where = ""
        if mark is not None:
            where = " at line %d, column %d" % (mark.line + 1, mark.column + 1)
        return [(path, "YAML parse error" + where)]

    findings = []
    if any(
        is_secret(doc) and doc.get("stringData") and not has_sops(doc) for doc in docs
    ):
        findings.append((path, PLAINTEXT))
    if path.endswith(SOPS_SUFFIXES) and not any(has_sops(doc) for doc in docs):
        findings.append((path, NO_SOPS))
    return findings


def tracked_files():
    """Tracked *.yaml/*.yml files, sorted; raises RuntimeError outside git."""
    result = subprocess.run(
        ["git", "ls-files", "-z"],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=False,
    )
    if result.returncode != 0:
        message = result.stderr.decode("utf-8", "replace").strip()
        raise RuntimeError(message or "git ls-files failed")
    names = result.stdout.decode("utf-8", "surrogateescape").split("\0")
    return sorted(name for name in names if name.endswith(YAML_SUFFIXES))


def directory_files(root):
    """Every *.yaml/*.yml below root, sorted, skipping SKIP_DIRS."""
    found = []
    for current, dirs, names in os.walk(root):
        dirs[:] = sorted(name for name in dirs if name not in SKIP_DIRS)
        for name in sorted(names):
            if name.endswith(YAML_SUFFIXES):
                found.append(os.path.join(current, name))
    return found


def audit(files):
    findings = []
    for path in files:
        findings.extend(scan_file(path))
    return findings


def report(findings):
    for path, message in findings:
        print("::error file=%s::%s" % (path, message))


def self_test():
    """Synthetic fixtures for the cases the tracked tree cannot exercise."""
    with tempfile.TemporaryDirectory(prefix="check-secrets-") as root:
        def write(name, content):
            path = os.path.join(root, name)
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path, "w", encoding="utf-8") as handle:
                handle.write(content)
            return path

        write(
            "plaintext/secret.yaml",
            "apiVersion: v1\nkind: Secret\nmetadata:\n  name: plain\n"
            "stringData:\n  password: hunter2\n",
        )
        write(
            "encrypted/secret.sops.yaml",
            "apiVersion: v1\nkind: Secret\nmetadata:\n  name: encrypted\n"
            "stringData:\n  password: ENC[AES256_GCM,data:x,iv:y,tag:z,type:str]\n"
            "sops:\n  version: 3.9.0\n",
        )
        write(
            "config/config.yaml",
            "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: plain\n"
            "data:\n  key: value\n",
        )
        write(
            "multi/doc.yaml",
            "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: first\ndata: {}\n"
            "---\napiVersion: v1\nkind: Secret\nmetadata:\n  name: second\n"
            "stringData:\n  token: hunter2\n",
        )
        write(
            "suffix/leak.sops.yaml",
            "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: suffix\ndata: {}\n",
        )
        write(
            "ignored/.tmp/secret.yaml",
            "apiVersion: v1\nkind: Secret\nmetadata:\n  name: ignored\n"
            "stringData:\n  password: hunter2\n",
        )
        write(
            "chart/templates/secret.yaml",
            "{{- if .Values.enabled }}\napiVersion: v1\nkind: Secret\n"
            "metadata:\n  name: templated\nstringData:\n  password: hunter2\n"
            "{{- end }}\n",
        )
        write(
            "chart/templates/config.yaml",
            "{{- if .Values.enabled }}\napiVersion: v1\nkind: ConfigMap\n"
            "metadata:\n  name: templated\ndata:\n  key: value\n{{- end }}\n",
        )
        write("broken/bad.yaml", "a: [1\n")

        def expect(label, files, code, message=None):
            findings = audit(files)
            actual = 1 if findings else 0
            if actual != code:
                raise AssertionError(
                    "%s: expected exit %d, got %d (%r)" % (label, code, actual, findings)
                )
            if message is not None:
                if not findings or findings[0][1] != message:
                    raise AssertionError(
                        "%s: expected finding %r, got %r" % (label, message, findings)
                    )

        try:
            expect(
                "plaintext Secret",
                directory_files(os.path.join(root, "plaintext")),
                1,
                PLAINTEXT,
            )
            expect("encrypted Secret", directory_files(os.path.join(root, "encrypted")), 0)
            expect("non-Secret YAML", directory_files(os.path.join(root, "config")), 0)
            expect("Secret in second document", directory_files(os.path.join(root, "multi")), 1)
            expect(
                "sops suffix without metadata",
                directory_files(os.path.join(root, "suffix")),
                1,
                NO_SOPS,
            )
            # The walk over a tree must skip .tmp, but an explicit path to it
            # must still be scanned - the user needs both behaviours.
            expect("ignored .tmp dir", directory_files(os.path.join(root, "ignored")), 0)
            expect(
                "explicit .tmp path",
                directory_files(os.path.join(root, "ignored", ".tmp")),
                1,
                PLAINTEXT,
            )
            expect(
                "Secret in a Helm template",
                directory_files(os.path.join(root, "chart")),
                1,
                PLAINTEXT,
            )
            expect("unparseable YAML", directory_files(os.path.join(root, "broken")), 1)
        except AssertionError as exc:
            print("::error::check-secrets self-test failed: %s" % exc)
            return 1

    print("check-secrets self-test passed")
    return 0


def main(argv):
    parser = argparse.ArgumentParser(
        description="Reject tracked YAML Kubernetes Secrets without sops metadata."
    )
    parser.add_argument(
        "--path",
        metavar="DIR",
        help="scan DIR instead of the tracked files",
    )
    parser.add_argument(
        "--self-test",
        action="store_true",
        help="run the synthetic fixtures and exit",
    )
    args = parser.parse_args(argv[1:])

    if args.self_test and args.path:
        parser.error("--path and --self-test are mutually exclusive")
    if args.self_test:
        return self_test()

    if args.path:
        if not os.path.isdir(args.path):
            parser.error("--path is not a directory: %s" % args.path)
        files = directory_files(args.path)
    else:
        try:
            files = tracked_files()
        except (OSError, RuntimeError) as exc:
            sys.stderr.write("check-secrets: %s\n" % exc)
            return 2

    findings = audit(files)
    report(findings)
    if findings:
        print("check-secrets: %d finding(s) in %d YAML file(s)" % (len(findings), len(files)))
        return 1
    print("check-secrets: %d YAML file(s) clean" % len(files))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
