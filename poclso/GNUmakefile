# GNUmakefile - poclso: pocls's language server, in Oberon-2 (D4).
#
# `make` builds the server, build/poclso, with poc under -OC.
# `make check` builds and runs the unit tests (test/*Test.Mod), compares
# PlsSha256 with Python's hashlib (test/sha256-compare.py), then runs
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

# The end-to-end tests poclso passes, added to as each phase of D4 is
# done (PLAN.md).  D4.4: diagnostics and the scratch directory; D4.5:
# the interface cache.
SERVER_TESTS := Scratch EndToEnd.test_only_what_changed EndToEnd.test_strict \
  EndToEnd.test_many_opens EndToEnd.test_no_watched_files \
  EndToEnd.test_restart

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
	@set -e; for t in $(TESTS); do echo "$$t:"; $(BUILD)/$$t; done
	mkdir -p $(TEST_TMP)
	$(PYTHON) test/sha256-compare.py $(BUILD)/Sha256Test $(TEST_TMP)/sha256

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
