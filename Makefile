APP := build/RexChrome.app
CMAKE_DIR := build/cmake
CEF_FRAMEWORK := third_party/cef/current/Release/Chromium Embedded Framework.framework
ARCH := $(shell uname -m)
NCPU := $(shell sysctl -n hw.ncpu)

.PHONY: fetch-cef build-cef build-poc build clean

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

$(APP): Sources/RexChrome/RexChrome.swift Sources/RexChrome/Info.plist Sources/Chromium/CEFBridge.h $(CMAKE_DIR)/libcef_bridge.a bin/rexchrome-pane bin/rexchrome
	mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources $(APP)/Contents/Frameworks
	swiftc -O -swift-version 5 -target $(ARCH)-apple-macos14 \
		-import-objc-header Sources/Chromium/CEFBridge.h \
		Sources/RexChrome/RexChrome.swift \
		-L $(CMAKE_DIR) -L $(CMAKE_DIR)/libcef_dll_wrapper \
		-lcef_bridge -lcef_dll_wrapper -lc++ \
		-framework AppKit -framework Cocoa -framework IOSurface \
		-framework Network -framework Security -framework CoreGraphics \
		-o $(APP)/Contents/MacOS/RexChrome
	cp Sources/RexChrome/Info.plist $(APP)/Contents/Info.plist
	cp bin/rexchrome-pane bin/rexchrome $(APP)/Contents/Resources/
	chmod +x $(APP)/Contents/Resources/rexchrome-pane $(APP)/Contents/Resources/rexchrome
	# Bundle Chromium Embedded Framework once (incremental builds stay fast)
	@if [ ! -e "$(APP)/Contents/Frameworks/Chromium Embedded Framework.framework/Chromium Embedded Framework" ]; then \
		mkdir -p "$(APP)/Contents/Frameworks/Chromium Embedded Framework.framework/Versions"; \
		cp -R "$(CEF_FRAMEWORK)" "$(APP)/Contents/Frameworks/Chromium Embedded Framework.framework/Versions/A"; \
		cd "$(APP)/Contents/Frameworks/Chromium Embedded Framework.framework" && \
			ln -sf "Versions/A/Chromium Embedded Framework" "Chromium Embedded Framework" && \
			ln -sf "Versions/A/Libraries" "Libraries" && \
			ln -sf "Versions/A/Resources" "Resources" && \
			cd Versions && ln -sf "A" "Current"; \
	fi
	# Bundle the 5 sandboxed CEF helper apps
	rm -rf "$(APP)/Contents/Frameworks/RexChrome Helper"*.app
	cp -R $(CMAKE_DIR)/rexchrome_helpers/RexChrome\ Helper*.app "$(APP)/Contents/Frameworks/"
	codesign --force --sign - --deep "$(APP)"
	touch $(APP)
	@echo "Built $(APP)"

clean:
	rm -rf build
