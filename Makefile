APP := build/RexChrome.app
PREFIX ?= $(HOME)/.local
APPDIR ?= $(HOME)/Applications
CMAKE_DIR := build/cmake
CEF_FRAMEWORK := third_party/cef/current/Release/Chromium Embedded Framework.framework
ARCH := $(shell uname -m)
NCPU := $(shell sysctl -n hw.ncpu)
CODESIGN_IDENTITY ?= -

SWIFT_SOURCES := \
	Sources/Core/Config.swift \
	Sources/Core/Rex.swift \
	Sources/Core/Geometry.swift \
	Sources/Core/OverlayWindow.swift \
	Sources/Core/PaneSurface.swift \
	Sources/Core/Tracker.swift \
	Sources/Browser/BrowserBackend.swift \
	Sources/Browser/BrowserJS.swift \
	Sources/Browser/BrowserPanel.swift \
	Sources/WebKit/WebKitBackend.swift \
	Sources/Chromium/ChromiumBackend.swift \
	Sources/API/Server.swift \
	Sources/API/App.swift \
	Sources/main.swift

.PHONY: fetch-cef build-cef build-poc build test install uninstall clean

fetch-cef:
	./scripts/fetch-cef.sh

$(CMAKE_DIR)/Makefile: CMakeLists.txt
	@test -d "$(CEF_FRAMEWORK)" || ./scripts/fetch-cef.sh
	cmake -B $(CMAKE_DIR) -DCMAKE_BUILD_TYPE=Release

build-cef: $(CMAKE_DIR)/Makefile
	cmake --build $(CMAKE_DIR) -j$(NCPU) --target cef_bridge libcef_dll_wrapper rexchrome_helpers

build-poc: $(CMAKE_DIR)/Makefile
	cmake --build $(CMAKE_DIR) -j$(NCPU) --target CefPoC

build: build-cef $(APP)

$(APP): $(SWIFT_SOURCES) Sources/RexChrome/Info.plist Sources/Chromium/CEFBridge.h $(CMAKE_DIR)/libcef_bridge.a bin/rexchrome-pane bin/rexchrome AGENTS.md THIRD_PARTY_LICENSES.txt
	mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources $(APP)/Contents/Frameworks
	swiftc -O -swift-version 5 -target $(ARCH)-apple-macos14 \
		-import-objc-header Sources/Chromium/CEFBridge.h \
		$(SWIFT_SOURCES) \
		-L $(CMAKE_DIR) -L $(CMAKE_DIR)/libcef_dll_wrapper \
		-lcef_bridge -lcef_dll_wrapper -lc++ \
		-framework AppKit -framework Cocoa -framework WebKit -framework IOSurface \
		-framework Network -framework Security -framework CoreGraphics \
		-o $(APP)/Contents/MacOS/RexChrome
	cp Sources/RexChrome/Info.plist $(APP)/Contents/Info.plist
	cp bin/rexchrome-pane bin/rexchrome AGENTS.md THIRD_PARTY_LICENSES.txt $(APP)/Contents/Resources/
	chmod +x $(APP)/Contents/Resources/rexchrome-pane $(APP)/Contents/Resources/rexchrome
	@if [ ! -e "$(APP)/Contents/Frameworks/Chromium Embedded Framework.framework/Chromium Embedded Framework" ]; then \
		mkdir -p "$(APP)/Contents/Frameworks/Chromium Embedded Framework.framework/Versions"; \
		cp -R "$(CEF_FRAMEWORK)" "$(APP)/Contents/Frameworks/Chromium Embedded Framework.framework/Versions/A"; \
		cd "$(APP)/Contents/Frameworks/Chromium Embedded Framework.framework" && \
			ln -sf "Versions/A/Chromium Embedded Framework" "Chromium Embedded Framework" && \
			ln -sf "Versions/A/Libraries" "Libraries" && \
			ln -sf "Versions/A/Resources" "Resources" && \
			cd Versions && ln -sf "A" "Current"; \
	fi
	rm -rf "$(APP)/Contents/Frameworks/RexChrome Helper"*.app
	cp -R $(CMAKE_DIR)/rexchrome_helpers/RexChrome\ Helper*.app "$(APP)/Contents/Frameworks/"
	codesign --force --sign "$(CODESIGN_IDENTITY)" --deep "$(APP)"
	touch $(APP)
	@echo "Built $(APP)"

test:
	mkdir -p build/tests
	swiftc -swift-version 5 -target $(ARCH)-apple-macos14 \
		Sources/Core/Config.swift Sources/Core/Rex.swift Sources/Core/Geometry.swift \
		Tests/Geometry/GeometryTests.swift \
		-framework CoreGraphics -framework Foundation -framework Security \
		-o build/tests/geometry-tests
	./build/tests/geometry-tests

REX_CONFIG_DIR ?= $(HOME)/.config/rex

install: build
	mkdir -p "$(APPDIR)" "$(PREFIX)/bin" "$(REX_CONFIG_DIR)/rexchrome"
	rm -rf "$(APPDIR)/.RexChrome.app.new" && cp -R "$(APP)" "$(APPDIR)/.RexChrome.app.new"
	-pkill -x RexChrome
	rm -rf "$(APPDIR)/RexChrome.app" && mv "$(APPDIR)/.RexChrome.app.new" "$(APPDIR)/RexChrome.app"
	ln -sf "$(APPDIR)/RexChrome.app/Contents/Resources/rexchrome" "$(PREFIX)/bin/rexchrome"
	sed "s|@APPDIR@|$(APPDIR)|g" lua/init.lua > "$(REX_CONFIG_DIR)/rexchrome/init.lua"
	@echo "Installed $(APPDIR)/RexChrome.app, $(PREFIX)/bin/rexchrome, and $(REX_CONFIG_DIR)/rexchrome/init.lua"
	@echo "Add 'require(\"rexchrome\").setup{}' to ~/.config/rex/init.lua to enable Ctrl-Shift-Cmd-B and palette actions."

uninstall:
	-pkill -x RexChrome
	rm -rf "$(APPDIR)/RexChrome.app" "$(PREFIX)/bin/rexchrome" "$(REX_CONFIG_DIR)/rexchrome"

clean:
	rm -rf build
