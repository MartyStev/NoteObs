# NoteObs — menu bar notes for macOS.
SWIFT ?= swift
SWIFTC ?= swiftc
DIST ?= dist
UI_SOURCES := $(filter-out NoteObs/NoteObsApp.swift,$(wildcard NoteObs/*.swift)) $(wildcard Tests/NoteObsUITests/*.swift)

.PHONY: build verify verify-ui release-app icon clean

build:
	$(SWIFT) build

verify: build
	"$$($(SWIFT) build --show-bin-path)/NoteObs" --verify

# Same views, separate executable and temporary storage. Requires a macOS GUI session.
verify-ui: .build/NoteObsUITests
	.build/NoteObsUITests

.build/NoteObsUITests: $(UI_SOURCES) Makefile
	mkdir -p .build
	$(SWIFTC) -D NOTEOBS_UI_TESTS -swift-version 6 -target $$(uname -m)-apple-macosx13.0 \
		-whole-module-optimization -parse-as-library -o "$@" $(UI_SOURCES)

# Both architectures are built from the same sources. Run the signed app's checks before packing.
release-app:
	SWIFT="$(SWIFT)" bash Tools/release.sh "$(DIST)"

icon:
	rm -rf .build/AppIcon.iconset
	$(SWIFT) Tools/make-icon.swift .build/AppIcon.iconset
	iconutil -c icns .build/AppIcon.iconset -o Assets/AppIcon.icns

clean:
	rm -rf .build
