PREFIX ?= $(HOME)/.local
SIGN_IDENTITY ?= $(shell scripts/signing-identity.sh)

.PHONY: build test test-narrow-pool dead-code sweep-test-temp sweep-swift-temp app dmg release-dmg install clean icon

build: sweep-swift-temp
	swift build -c release --product directa
	swift build -c release --product ddirecta
	swift build -c release --product DirectaApp

dead-code: sweep-swift-temp
	scripts/dead-code.sh

sweep-test-temp:
	@find "$$(getconf DARWIN_USER_TEMP_DIR)" -mindepth 1 -maxdepth 1 \( -name 'directa-run.*' -o -name 'directa-test-*' \) -type d -mtime +0 -exec rm -rf {} + 2>/dev/null || true

sweep-swift-temp:
	@scripts/sweep-swift-temp.sh

export TEST_PARALLEL_WIDTH := 16

test: sweep-test-temp sweep-swift-temp
	@scripts/run-tests.sh

test-narrow-pool: sweep-test-temp sweep-swift-temp
	@scripts/test-narrow-pool.sh $(ARGS)

app: build
	scripts/make-app-bundle.sh "$(SIGN_IDENTITY)"

dmg: app
	scripts/make-dmg.sh "$(SIGN_IDENTITY)"

release-dmg:
	DIRECTA_REQUIRE_SIGNING=1 DIRECTA_NOTARIZE=1 $(MAKE) dmg

install: build app
	mkdir -p $(PREFIX)/bin
	install .build/release/directa $(PREFIX)/bin/directa
	install .build/release/ddirecta $(PREFIX)/bin/ddirecta
	ditto directa.app /Applications/directa.app
	$(PREFIX)/bin/directa daemon install

icon:
	scripts/make-app-icon.sh

clean:
	swift package clean
	rm -rf directa.app dist
