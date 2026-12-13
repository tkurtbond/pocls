# GNUmakefile - poclso: pocls's language server, in Oberon-2 (D4).
#
# `make` builds the server, build/poclso, with poc under -OC.
# `make check` builds and runs the unit tests (test/*Test.Mod), NoTrapTest
# on every module of Peaseblossom's src ($(PEASEBLOSSOM)), compares
# PlsSha256 with Python's hashlib (test/sha256-compare.py) and PlsPoc's
# reading of poc -show-module with pocls's (test/interface-compare.py),
# then runs
# against build/poclso those of pocls's end-to-end tests
# (../tests/test_server.py) that the phases done so far should pass
# (SERVER_TESTS).  `make check-all` runs all of them, as `make -C ..
# check-server` does.
# `make install` installs build/poclso in $(PREFIX)/bin; `make
# uninstall` removes it.
#
# It needs the libraries ropes (Ropes, RopeTables), pounix (UnixFiles,
# UnixProcesses, StopRequests, Clocks, Platform), ArgParser and pojson
# (Json) installed under -OC in $(POCLIBDIR).

POC ?= poc
PYTHON ?= python3
PREFIX ?= $(HOME)/.local
BINDIR = $(PREFIX)/bin
POCLIBDIR ?= $(PREFIX)/lib/poc
BUILD := build

# The installed libraries are found through -library-path only.
unexport POC_LIBRARY_PATH
POCFLAGS := -OC -library-path $(abspath $(POCLIBDIR)) -import-path src \
  -output-dir $(BUILD)

SRCS := $(wildcard src/*.Mod)
TESTS := $(patsubst test/%.Mod,%,$(wildcard test/*Test.Mod))
TEST_SRCS := $(filter-out $(TESTS:%=test/%.Mod),$(wildcard test/*.Mod))

# The tests' temporary files go here, on disk, not in /tmp.
TEST_TMP := $(CURDIR)/$(BUILD)/tmp

# NoTrapTest (D4.6b) feeds the scanner Peaseblossom's modules, listed in
# SCAN_FILES; without Peaseblossom's src here it is skipped.
# POCLSO_SCAN_SAMPLES (default 40) sets how many texts it tries a module.
PEASEBLOSSOM ?= $(HOME)/Repos/Oberon/Peaseblossom
SCAN_FILES := $(if $(wildcard $(PEASEBLOSSOM)/src),$(TEST_TMP)/scan-files)

# interface-compare.py compares PlsPoc's reading of these modules'
# interfaces (poc -show-module) with pocls's; one poc does not find is
# left out.
INTERFACE_MODULES := Files Out In Strings Math SYSTEM Texts DVIDEF \
  GarbageCollectedHeap Ropes RopeTables Json UnixFiles ArgParser Platform Fl

# The end-to-end tests poclso passes, added to as each phase of D4 is
# done (PLAN.md).  D4.4: diagnostics and the scratch directory; D4.5:
# the interface cache; D4.6: hover, definition, outline, completion and
# signature help by the scanner (and D4.5a's, which waited for them);
# D4.7: the name index and what it serves (and D4.7a's).  Left for
# D4.8a: test_everything and test_killed_and_stale.
SERVER_TESTS := Scratch EndToEnd.test_only_what_changed EndToEnd.test_strict \
  EndToEnd.test_many_opens EndToEnd.test_no_watched_files \
  EndToEnd.test_restart \
  EndToEnd.test_outline_fields EndToEnd.test_signature_help \
  EndToEnd.test_signature_help_predeclared EndToEnd.test_across_lines \
  EndToEnd.test_completion EndToEnd.test_completion_import \
  EndToEnd.test_completion_filtered EndToEnd.test_library_interface \
  EndToEnd.test_stray_interface EndToEnd.test_hover_tries_again \
  EndToEnd.test_library_module \
  EndToEnd.test_project EndToEnd.test_hover_record EndToEnd.test_members \
  EndToEnd.test_index EndToEnd.test_definition_member_indexed \
  EndToEnd.test_hover_external_indexed EndToEnd.test_background_index \
  EndToEnd.test_background_index_open EndToEnd.test_no_background_index \
  EndToEnd.test_watched_files EndToEnd.test_workspace_symbols \
  EndToEnd.test_workspace_symbols_kept EndToEnd.test_rename_imported_base \
  EndToEnd.test_rename_extended_elsewhere EndToEnd.test_rename_across_project

.PHONY: all check check-unit check-all install uninstall clean

all: $(BUILD)/poclso

$(BUILD)/poclso: $(SRCS)
	@mkdir -p $(BUILD)
	$(POC) $(POCFLAGS) -o $@ src/Poclso.Mod

$(BUILD)/%Test: test/%Test.Mod $(SRCS) $(TEST_SRCS)
	@mkdir -p $(BUILD)
	$(POC) $(POCFLAGS) -import-path test -o $@ $<

check: check-unit $(BUILD)/poclso
	mkdir -p $(TEST_TMP)
	cd .. && POCLS_TEST_TMP=$(TEST_TMP) POCLS_TEST_SERVER='$(abspath $(BUILD)/poclso)' \
	  $(PYTHON) -m unittest $(SERVER_TESTS:%=tests.test_server.%) ; \
	  status=$$? ; rm -rf $(TEST_TMP) ; exit $$status

check-unit: $(TESTS:%=$(BUILD)/%)
	mkdir -p $(TEST_TMP)
	$(if $(SCAN_FILES),find '$(PEASEBLOSSOM)/src' -name '*.Mod' | sort > $(SCAN_FILES))
	@set -e; for t in $(TESTS); do echo "$$t:"; \
	  POCLSO_SCAN_FILES='$(SCAN_FILES)' $(BUILD)/$$t; done
	$(PYTHON) test/sha256-compare.py $(BUILD)/Sha256Test $(TEST_TMP)/sha256
	$(PYTHON) test/interface-compare.py $(BUILD)/InterfaceTest $(TEST_TMP)/interfaces \
	  '$(POC) -library-path $(abspath $(POCLIBDIR))' $(INTERFACE_MODULES)

check-all: check-unit $(BUILD)/poclso
	$(MAKE) -C .. check-server SERVER='$(abspath $(BUILD)/poclso)'
	rm -rf $(TEST_TMP)

install: $(BUILD)/poclso
	install -d $(DESTDIR)$(BINDIR)
	install -m 755 $(BUILD)/poclso $(DESTDIR)$(BINDIR)/poclso

uninstall:
	rm -f $(DESTDIR)$(BINDIR)/poclso

clean:
	rm -rf $(BUILD)
