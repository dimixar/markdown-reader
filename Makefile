SHELL := /bin/bash
BUILD := $(CURDIR)/.artifacts
PRODUCTS := $(BUILD)/DerivedData/Build/Products/Release
APP := $(PRODUCTS)/Markdown Reader.app
FONTS := Contents/Resources/SwiftMath_SwiftMath.bundle/Contents/Resources/mathFonts.bundle
PROJECT := Markdown Reader.xcodeproj

.PHONY: build run test check package
build:
	xcodebuild -quiet -project "$(PROJECT)" -scheme "Markdown Reader" -configuration Release -destination 'platform=macOS' -derivedDataPath "$(BUILD)/DerivedData" build
	@echo "Built $(APP)"

run: build
	open "$(APP)"

package: check
	bash Scripts/package.sh

# Reuse Xcode's pinned SwiftPM products. SwiftMath resolves its font resources
# beside the executable for standalone tests, and in Resources for each host.
test: build
	xcrun swiftc -O -parse-as-library -module-cache-path "$(BUILD)/ModuleCache" -I "$(PRODUCTS)" \
		Shared/*.swift Preview/*.swift Tests/*.swift "$(PRODUCTS)/MermaidDiagrams.o" "$(PRODUCTS)/SwiftMath.o" \
		-o "$(PRODUCTS)/ReaderTests"
	"$(PRODUCTS)/ReaderTests" "$(BUILD)"

check: build test
	plutil -lint App/Info.plist Preview/Info.plist Preview/Preview.entitlements
	codesign --verify --deep --strict --verbose=2 "$(APP)"
	@test -x "$(APP)/Contents/PlugIns/MarkdownPreview.appex/Contents/MacOS/MarkdownPreview"
	@for host in "$(APP)" "$(APP)/Contents/PlugIns/MarkdownPreview.appex"; do \
		test -r "$$host/$(FONTS)/latinmodern-math.otf" && test -r "$$host/$(FONTS)/latinmodern-math.plist" || exit 1; \
	done
