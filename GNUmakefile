# pocls: a language server for Oberon-2 that uses poc.

PYTHON ?= python3
PREFIX ?= $(HOME)/.local
BINDIR = $(PREFIX)/bin
LIBDIR = $(PREFIX)/lib/pocls

# The tests' temporary files go here, on disk, not in /tmp.
TEST_TMP = $(CURDIR)/build/tmp

.PHONY: all check check-server install uninstall clean

all:
	@echo "make check | make check-server [SERVER=command] | make install [PREFIX=$(PREFIX)] | make uninstall | make clean"

check:
	mkdir -p $(TEST_TMP)
	POCLS_TEST_TMP=$(TEST_TMP) $(PYTHON) -m unittest discover -s tests -t . ; \
	  status=$$? ; rm -rf $(TEST_TMP) ; exit $$status

# Only the end-to-end tests, against SERVER if given (poclso, D4.1a),
# else this pocls.
check-server:
	mkdir -p $(TEST_TMP)
	POCLS_TEST_TMP=$(TEST_TMP) POCLS_TEST_SERVER='$(SERVER)' \
	  $(PYTHON) -m unittest tests.test_server ; \
	  status=$$? ; rm -rf $(TEST_TMP) ; exit $$status

install:
	install -d $(DESTDIR)$(LIBDIR)/pocls $(DESTDIR)$(BINDIR)
	install -m 644 pocls/*.py $(DESTDIR)$(LIBDIR)/pocls/
	printf '#!/bin/sh\nPYTHONPATH=%s exec %s -m pocls "$$@"\n' \
	  '$(LIBDIR)' '$(PYTHON)' > $(DESTDIR)$(BINDIR)/pocls
	chmod 755 $(DESTDIR)$(BINDIR)/pocls

uninstall:
	rm -rf $(DESTDIR)$(LIBDIR) $(DESTDIR)$(BINDIR)/pocls

clean:
	rm -rf build
	find . -name __pycache__ -type d -prune -exec rm -rf {} +
