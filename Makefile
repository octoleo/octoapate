SHELL := /bin/bash
PREFIX := $(DESTDIR)/usr

.PHONY: check test deb install

check:
	@set -e; for file in src/octoapate completions/octoapate scripts/*.sh tests/*.sh lib/octoapate/*.{bash,py}; do \
		[[ -f $$file ]] || continue; \
		case $$file in \
			*.py) python3 -c 'import sys; compile(open(sys.argv[1], "rb").read(), sys.argv[1], "exec")' "$$file" ;; \
			*) bash -n "$$file" ;; \
		esac; \
	done
	@test -s man/man1/octoapate.1
	@if command -v man >/dev/null; then MANPAGER=cat man -l man/man1/octoapate.1 >/dev/null; fi

test:
	bash tests/run.sh

deb:
	bash scripts/build-deb.sh

install:
	install -Dm755 src/octoapate "$(PREFIX)/bin/octoapate"
	install -Dm644 VERSION "$(PREFIX)/lib/octoapate/VERSION"
	install -m644 lib/octoapate/*.bash "$(PREFIX)/lib/octoapate/"
	install -m755 lib/octoapate/*.py "$(PREFIX)/lib/octoapate/"
	install -Dm644 completions/octoapate "$(PREFIX)/share/bash-completion/completions/octoapate"
	install -dm755 "$(PREFIX)/share/man/man1" "$(PREFIX)/share/doc/octoapate"
	gzip -9nc man/man1/octoapate.1 > "$(PREFIX)/share/man/man1/octoapate.1.gz"
	install -m644 README.md "$(PREFIX)/share/doc/octoapate/"
	cat packaging/debian/NOTICE LICENSE > "$(PREFIX)/share/doc/octoapate/copyright"
