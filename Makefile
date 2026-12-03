APP        = Barttery
BRIDGE_INC = /opt/homebrew/include
BUNDLED_LIB_DIR = Sources/Resources/lib
BUNDLE     = Barttery.app
CONTENTS   = $(BUNDLE)/Contents
BIN_DIR    = .build/release
SIGN      ?= Apple Development: yura@yura.me (69Z678PHDM)
SIGN_FLAGS ?=
NOTARY_PROFILE ?=

.PHONY: all build run install clean clean-helpers dmg release test-watchlog check check-helpers widgets widgets-check widget-preview

all: build

# The committed helpers are what ship. Fail if a bridge source is newer than
# the binary, which would otherwise silently package stale behavior.
check-helpers:
	@stale=0; \
	for pair in "bridge/bartbeat.c:Sources/Resources/bartbeat" "bridge/mobilebeat.c:Sources/Resources/mobilebeat" "bridge/wifiwatch.c:Sources/Resources/wifiwatch"; do \
	  src=$${pair%%:*}; bin=$${pair##*:}; \
	  if [ ! -f "$$bin" ]; then echo "Missing helper: $$bin" >&2; stale=1; continue; fi; \
	  if [ "$$src" -nt "$$bin" ]; then echo "$$bin is older than $$src; run make $$(basename $$bin)" >&2; stale=1; fi; \
	done; \
	if [ $$stale -ne 0 ]; then echo "Refusing to package stale device helpers." >&2; exit 1; fi

build: check-helpers
	rm -rf $(BUNDLE)
	swift build -c release --arch arm64
	@mkdir -p $(CONTENTS)/MacOS $(CONTENTS)/Resources
	@cp $(BIN_DIR)/$(APP) $(CONTENTS)/MacOS/$(APP)
	@chmod +x $(CONTENTS)/MacOS/$(APP)
	@cp Info.plist $(CONTENTS)/
	@cp AppIcon.icns $(CONTENTS)/Resources/
	@cp Sources/Resources/idevice_id Sources/Resources/ideviceinfo Sources/Resources/comptest Sources/Resources/bartbeat Sources/Resources/mobilebeat Sources/Resources/wifiwatch $(CONTENTS)/Resources/
	@cp Sources/Resources/lib/*.dylib $(CONTENTS)/Resources/
	@chmod +x $(CONTENTS)/Resources/idevice_id $(CONTENTS)/Resources/ideviceinfo $(CONTENTS)/Resources/comptest $(CONTENTS)/Resources/bartbeat $(CONTENTS)/Resources/mobilebeat $(CONTENTS)/Resources/wifiwatch
	@python3 scripts/prepare-device-helpers.py "$(CONTENTS)/Resources"
	@set -e; for f in $(CONTENTS)/Resources/*.dylib $(CONTENTS)/Resources/idevice_id $(CONTENTS)/Resources/ideviceinfo $(CONTENTS)/Resources/comptest $(CONTENTS)/Resources/bartbeat $(CONTENTS)/Resources/mobilebeat $(CONTENTS)/Resources/wifiwatch; do \
	  [ -f "$$f" ] && codesign --force --sign "$(SIGN)" $(SIGN_FLAGS) "$$f"; \
	done; \
	codesign --force --sign "$(SIGN)" $(SIGN_FLAGS) --entitlements Barttery.entitlements $(BUNDLE)
	@echo "=> Built $(BUNDLE)"

run: build
	open $(BUNDLE)

install: build
	@if [ -d /Applications/$(BUNDLE)/Contents/PlugIns ]; then \
	  echo "An existing widget-enabled $(BUNDLE) is installed." >&2; \
	  echo "This SwiftPM build contains no widget and uses a different bundle id." >&2; \
	  echo "Set FORCE_INSTALL=1 to replace it anyway." >&2; \
	  [ "$${FORCE_INSTALL:-0}" = "1" ] || exit 1; \
	fi
	rm -rf /Applications/$(BUNDLE)
	ditto $(BUNDLE) /Applications/$(BUNDLE)
	xattr -dr com.apple.quarantine /Applications/$(BUNDLE) 2>/dev/null || true
	@echo "=> Installed to /Applications/$(BUNDLE)"

# Public, non-widget release. Never replace Developer ID signatures with ad-hoc ones.
dmg:
	@SIGN="$(SIGN)" NOTARY_PROFILE="$(NOTARY_PROFILE)" bash scripts/release.sh

release: dmg

bartbeat:
	clang -o Sources/Resources/bartbeat bridge/bartbeat.c \
		-I$(BRIDGE_INC) \
		-L$(BUNDLED_LIB_DIR) \
		-limobiledevice-1.0.6 \
		-lusbmuxd-2.0.6 \
		-lplist-2.0.4 \
		-limobiledevice-glue-1.0.0 \
		-arch arm64
	@echo "=> Built bartbeat"

mobilebeat:
	clang -o Sources/Resources/mobilebeat bridge/mobilebeat.c \
		-framework CoreFoundation \
		-F/Library/Apple/System/Library/PrivateFrameworks \
		-framework MobileDevice \
		-arch arm64
	@echo "=> Built mobilebeat"

wifiwatch:
	clang -o Sources/Resources/wifiwatch bridge/wifiwatch.c \
		-I$(BRIDGE_INC) \
		-L$(BUNDLED_LIB_DIR) \
		-lssl.3 \
		-lcrypto.3 \
		-lplist-2.0.4 \
		-lusbmuxd-2.0.6 \
		-limobiledevice-glue-1.0.0 \
		-arch arm64
	@echo "=> Built wifiwatch"

test-watchlog:
	@TEST_BIN=$$(mktemp -t barttery-watchlog); \
	trap 'rm -f "$$TEST_BIN"' EXIT; \
	clang -Wall -Wextra -Werror bridge/tests/watchlog_test.c -o "$$TEST_BIN" && "$$TEST_BIN"

check: check-helpers test-watchlog
	swift test
	python3 Tests/test_helper_packaging.py
	python3 Tests/test_release.py

# Separate Xcode build: never replaces the existing DMG bundle.
# Register the shared App Group for both targets before a signed build.
widgets: check-helpers
	@test -n "$(TEAM)" || (echo "Usage: make widgets TEAM=<Apple Developer Team ID>"; exit 1)
	xcodegen generate
	xcodebuild -quiet -project Barttery.xcodeproj -scheme Barttery -configuration Release \
		-derivedDataPath .build/xcode DEVELOPMENT_TEAM="$(TEAM)" ARCHS=arm64 build

widgets-check: check-helpers
	xcodegen generate
	xcodebuild -quiet -project Barttery.xcodeproj -scheme Barttery -configuration Debug \
		-derivedDataPath .build/xcode CODE_SIGNING_ALLOWED=NO build

widget-preview:
	@mkdir -p .build
	xcrun swiftc -parse-as-library -D WIDGET_RENDER -target arm64-apple-macos14.0 \
		Sources/WidgetSnapshot.swift Sources/WidgetConfiguration.swift Widgets/BartteryWidget.swift Tests/WidgetPreview.swift \
		-o .build/widget-preview
	.build/widget-preview

clean:
	rm -rf .build $(BUNDLE)

# These helpers are tracked in git; remove them only when intentionally rebuilding.
clean-helpers:
	rm -f Sources/Resources/bartbeat Sources/Resources/mobilebeat Sources/Resources/wifiwatch
	@echo "Removed tracked helpers. Restore with: git checkout -- Sources/Resources"
