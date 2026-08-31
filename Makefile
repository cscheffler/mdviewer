# Build/run driver for a SwiftPM-based macOS app. There is no .xcodeproj —
# adding a source file means creating the file, nothing else.
#
# Override any variable on the command line, e.g.
#   make run CONFIG=release
#   make bundle VERSION=1.2.0 BUILD_NUMBER=47

APP_NAME     ?= MDViewer
BUNDLE_ID    ?= com.carlscheffler.mdviewer
VERSION      ?= 0.1.0
BUILD_NUMBER ?= 1
CONFIG       ?= debug
ICON_LETTER  ?= M

export APP_NAME BUNDLE_ID VERSION BUILD_NUMBER CONFIG

APP := build/$(APP_NAME).app

.DEFAULT_GOAL := help
.PHONY: help build bundle run test check bench icon clean release install dmg shot

help: ## Show this help
	@grep -hE '^[a-z-]+:.*?## ' $(MAKEFILE_LIST) | sort | awk 'BEGIN{FS=":.*?## "}{printf "  \033[36m%-9s\033[0m %s\n", $$1, $$2}'

build: ## Compile the Swift package
	swift build -c $(CONFIG)

test: ## Run the AppCore test suite
	swift test

bundle: build ## Assemble build/<App>.app (Info.plist, icon, ad-hoc signature)
	@Scripts/bundle.sh

run: bundle ## Build, bundle, and launch the app
	@pkill -f "$(APP)/Contents/MacOS/$(APP_NAME)" 2>/dev/null || true
	open "$(APP)"

shot: bundle ## Launch and screenshot the main window to build/screenshot.png
	@Scripts/screenshot.sh

# `set -o pipefail` because make takes the status of the *last* command in a
# pipeline: without it the target reported success off `grep` while the output
# it printed said a §12 budget had been blown. Verified by tightening the render
# budget to 1 ms — the suite failed, the ✘ lines printed, and `make bench` still
# exited 0.
bench: ## Measure §12's performance targets (release build)
	set -o pipefail; swift test -c release --filter PerformanceTests 2>&1 | grep -E '§12|Test run|✘'

icon: ## Regenerate App/AppIcon.icns
	@mkdir -p build
	swift Scripts/make-icon.swift build/AppIcon.iconset
	iconutil -c icns build/AppIcon.iconset -o App/AppIcon.icns
	@echo "Wrote App/AppIcon.icns"

release: ## Build an optimised bundle
	@$(MAKE) --no-print-directory CONFIG=release bundle

install: release ## Copy the release build into /Applications
	@rm -rf "/Applications/$(APP_NAME).app"
	cp -R "$(APP)" /Applications/
	@echo "Installed /Applications/$(APP_NAME).app"

dmg: release ## Package the release build as a distributable .dmg
	@rm -f "build/$(APP_NAME)-$(VERSION).dmg"
	hdiutil create -volname "$(APP_NAME)" -srcfolder "$(APP)" -ov -format UDZO "build/$(APP_NAME)-$(VERSION).dmg"

check: ## Clean rebuild + tests — the only build that shows every warning
	@echo "Rebuilding from scratch: an incremental build recompiles nothing, so"
	@echo "warnings in untouched files stay hidden and 'build is clean' misleads."
	rm -rf .build
	swift build
	swift test

clean: ## Remove all build products
	@rm -rf .build build
