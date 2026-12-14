# AudioHub: build, install and package with the Command Line Tools only (no Xcode).
#
#   make                 build build/AudioHub.app (driver embedded)
#   make install         install the app in /Applications and the driver (asks for your password
#                        only when the driver changed)
#   make uninstall       remove both
#   make test            portable DSP and driver tests
#   make run             build a debug app and launch it from build/
#   make package         universal, signed zip in build/package/
#
# Variables:
#   CONFIG=debug|release (default release)
#   ARCHS="arm64 x86_64" (default: this Mac's architecture; `make package` builds both)
#   SIGN="Apple Development: ..." or SIGN=- for ad hoc (default: your Developer ID or Apple Development
#        identity if you have one, else ad hoc; with ad hoc, macOS asks for permissions again after each rebuild)
#   APPDIR=/Applications  where `make install` puts the app
#   VERSION=1.0.0
#   SWIFTFLAGS=...       extra `swift build` flags (Homebrew passes --disable-sandbox)

VERSION  ?= 1.0.1
SWIFTFLAGS ?=
BUILDNUM := $(shell date +%Y%m%d.%H%M)
CONFIG   ?= release
ARCHS    ?= $(shell uname -m)
APPDIR   ?= /Applications
MIN_OS   := 14.2
SIGN     ?= $(shell scripts/find_identity.sh)

BUILD    := build
APP      := $(BUILD)/AudioHub.app
space    := $(empty) $(empty)
# One driver build per architecture set, so switching ARCHS rebuilds it.
DRIVER   := $(BUILD)/driver-$(subst $(space),-,$(strip $(ARCHS)))/AudioHubLoopback.driver
HAL_DRIVER := /Library/Audio/Plug-Ins/HAL/AudioHubLoopback.driver
# The bundle is assembled and signed here, outside the source tree: iCloud Drive / File Provider keep
# adding Finder metadata to files under ~/Documents and ~/Desktop, and codesign refuses a bundle that has it.
TMPROOT  := $(shell getconf DARWIN_USER_TEMP_DIR)
STAGE    := $(if $(TMPROOT),$(TMPROOT),/tmp/)AudioHub-build
STAGED   := $(STAGE)/AudioHub.app

DRIVER_SOURCES := Driver/Driver.cpp $(wildcard ThirdParty/libASPL/src/*.cpp)
DRIVER_DEPS    := $(DRIVER_SOURCES) Driver/LoopbackRing.hpp Driver/Info.plist \
                  $(wildcard ThirdParty/libASPL/include/aspl/*.hpp ThirdParty/libASPL/src/*.hpp)

ifeq ($(SIGN),-)
  SIGN_FLAGS := --sign - --options runtime
else
  SIGN_FLAGS := --sign "$(SIGN)" --options runtime --timestamp
endif

.DEFAULT_GOAL := all
FORCE:

.PHONY: all app driver install install-app install-driver uninstall run test package clean

all: app

# ---- driver (Audio Server plug-in) ----------------------------------------------------------

driver: $(DRIVER)

$(DRIVER): $(DRIVER_DEPS)
	@echo "== driver ($(ARCHS))"
	@rm -rf $@ && mkdir -p $@/Contents/MacOS
	clang++ -std=c++17 -O2 -bundle $(foreach a,$(ARCHS),-arch $a) -mmacosx-version-min=$(MIN_OS) \
	    -Wno-c99-designator -Wno-reorder-init-list -Wno-invalid-offsetof \
	    -IThirdParty/libASPL/include -IThirdParty/libASPL/src -IDriver \
	    -framework CoreAudio -framework CoreFoundation \
	    -o $@/Contents/MacOS/AudioHubLoopback $(DRIVER_SOURCES)
	sed -e 's/@VERSION@/$(VERSION)/g' -e 's/@BUILD@/$(VERSION)/g' Driver/Info.plist > $@/Contents/Info.plist

# ---- app --------------------------------------------------------------------------------------

app: $(APP)

$(BUILD)/AppIcon.icns: scripts/icon/AppIcon-1024.png
	@mkdir -p $(BUILD)/AppIcon.iconset
	@for size in 16 32 128 256 512; do \
	    sips -z $$size $$size $< --out $(BUILD)/AppIcon.iconset/icon_$${size}x$${size}.png >/dev/null; \
	    sips -z $$((size*2)) $$((size*2)) $< --out $(BUILD)/AppIcon.iconset/icon_$${size}x$${size}@2x.png >/dev/null; \
	done
	iconutil -c icns $(BUILD)/AppIcon.iconset -o $@

# SwiftPM decides what to recompile, so always ask it (CONFIG or ARCHS may have changed too).
$(BUILD)/AudioHub-bin: FORCE
	@echo "== app ($(CONFIG), $(ARCHS))"
	@mkdir -p $(BUILD)
	@bins=""; for a in $(ARCHS); do \
	    swift build $(SWIFTFLAGS) -c $(CONFIG) --triple $$a-apple-macosx$(MIN_OS) || exit 1; \
	    cp "$$(swift build $(SWIFTFLAGS) -c $(CONFIG) --triple $$a-apple-macosx$(MIN_OS) --show-bin-path)/AudioHub" $(BUILD)/AudioHub-$$a || exit 1; \
	    bins="$$bins $(BUILD)/AudioHub-$$a"; \
	done; \
	lipo -create $$bins -output $@

$(APP): $(BUILD)/AudioHub-bin $(DRIVER) $(BUILD)/AppIcon.icns App/Resources/Info.plist App/Resources/AudioHub.entitlements
	@echo "== bundle"
	@rm -rf "$(STAGED)" && mkdir -p "$(STAGED)/Contents/MacOS" "$(STAGED)/Contents/Resources"
	ditto --noextattr $(BUILD)/AudioHub-bin "$(STAGED)/Contents/MacOS/AudioHub"
	sed -e 's/@VERSION@/$(VERSION)/g' -e 's/@BUILD@/$(BUILDNUM)/g' App/Resources/Info.plist > "$(STAGED)/Contents/Info.plist"
	ditto --noextattr $(BUILD)/AppIcon.icns "$(STAGED)/Contents/Resources/AppIcon.icns"
	ditto --noextattr $(DRIVER) "$(STAGED)/Contents/Resources/AudioHubLoopback.driver"
	@echo "== signing ($(SIGN))"
	xattr -cr "$(STAGED)"
	codesign --force $(SIGN_FLAGS) "$(STAGED)/Contents/Resources/AudioHubLoopback.driver"
	codesign --force $(SIGN_FLAGS) --entitlements App/Resources/AudioHub.entitlements "$(STAGED)"
	codesign --verify --deep --strict "$(STAGED)"
	@rm -rf $@ && ditto "$(STAGED)" $@
	@echo "== built $@"

# ---- install ----------------------------------------------------------------------------------

install: install-app install-driver
	@echo "== installed. Open $(APPDIR)/AudioHub.app and allow Microphone and System Audio Recording."

install-app: $(APP)
	@pkill -x AudioHub && sleep 1 || true
	rm -rf "$(APPDIR)/AudioHub.app"
	ditto --noextattr "$(STAGED)" "$(APPDIR)/AudioHub.app"

# Reinstalling the driver restarts the macOS audio service (a short dropout everywhere), so skip it
# when the installed copy is already this exact build.
install-driver: $(APP)
	@new=$$(codesign -dvvv "$(STAGED)/Contents/Resources/AudioHubLoopback.driver" 2>&1 | grep '^CDHash='); \
	old=$$(codesign -dvvv $(HAL_DRIVER) 2>&1 | grep '^CDHash=' || true); \
	if [ -n "$$old" ] && [ "$$new" = "$$old" ]; then \
	    echo "== driver already up to date"; \
	else \
	    echo "== installing driver (needs your password; restarts the audio service)"; \
	    sudo scripts/install_driver.sh "$(STAGED)/Contents/Resources/AudioHubLoopback.driver"; \
	fi

uninstall:
	@pkill -x AudioHub || true
	rm -rf "$(APPDIR)/AudioHub.app"
	sudo scripts/uninstall_driver.sh
	@echo "== removed. Settings remain in ~/Library/Application Support/AudioHub."

# ---- development ------------------------------------------------------------------------------

run:
	$(MAKE) CONFIG=debug app
	@pkill -x AudioHub && sleep 1 || true
	open "$(STAGED)"

test:
	scripts/test_dsp.sh
	scripts/test_driver_ring.sh
	scripts/check_driver_syntax.sh

package:
	scripts/package.sh

clean:
	rm -rf $(BUILD) .build "$(STAGE)"

# `make -s print-STAGED` prints a variable (used by scripts/package.sh).
print-%:
	@echo $($*)
