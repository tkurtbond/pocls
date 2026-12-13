"""Tests of pocls's Python that test_server.py once held: tables and
functions of pocls.server and pocls.index that no LSP message shows
whole. They test pocls only, whatever $POCLS_TEST_SERVER names; poclso's
versions are tested in Oberon (D4.6 to D4.8)."""

import os
import unittest
from pathlib import Path

from pocls.index import Decl, Index, Span
from pocls.server import (
    PREDECLARED_HEADINGS, SYSTEM_HEADINGS, SYSTEM_PROCEDURES,
    UNIVERSE_PROCEDURES, _inner_declarations, file_watchers)

from .helpers import temporary_directory


class Headings(unittest.TestCase):
    def test_every_predeclared_procedure(self):
        """Signature help has a heading for each predeclared procedure,
        and none for anything else."""
        self.assertEqual(set(PREDECLARED_HEADINGS), UNIVERSE_PROCEDURES)
        self.assertEqual(set(SYSTEM_HEADINGS), SYSTEM_PROCEDURES)


class Watchers(unittest.TestCase):
    def test_file_watchers(self):
        with temporary_directory() as tmp:
            root, outside = os.path.join(tmp, "root"), os.path.join(tmp, "outside")
            for d in (root, os.path.join(root, "sub"), outside, root + "x"):
                os.mkdir(d)
            dirs = [os.path.join(root, "sub"), root, outside, os.path.join(tmp, "missing")]
            mine = [{"globPattern": "**/*.{Mod,mod}"}]
            self.assertEqual(file_watchers(dirs, [root], False), mine)
            self.assertEqual(file_watchers(dirs, [root], True), mine + [
                {"globPattern": {"baseUri": Path(outside).as_uri(), "pattern": "*.{Mod,mod}"}}])
            self.assertEqual(len(file_watchers(dirs, [], True)), 4)
            self.assertEqual(len(file_watchers([root + "x"], [root], True)), 2)   # not under root
            self.assertEqual(file_watchers(dirs, [root, outside], True), mine)   # two folders (E4)


class InnerDeclarations(unittest.TestCase):
    def test_no_span(self):
        """A declaration whose name the scanner did not find is left out."""
        index = Index("", "M", {(1, 1): Decl((1, 1), "field", "f", ".", None, record="T",
                                             span=Span(0, 5, 6)),
                                (1, 9): Decl((1, 9), "field", "g", ".", None, record="T")})
        self.assertEqual([(d.name, kind, container) for d, kind, container in _inner_declarations(index, "M")],
                         [("f", 8, "M")])
