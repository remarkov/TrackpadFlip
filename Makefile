BINARY  := trackpadflip
APPNAME := TrackpadFlip
SOURCE  := Sources/trackpadflip.swift
APP     := $(APPNAME).app
ICONSET := $(APPNAME).iconset

APPDIR  ?= $(HOME)/Applications
PREFIX  ?= $(HOME)/.local/bin
LABEL   := com.remarkov.$(APPNAME)
AGENT   := $(HOME)/Library/LaunchAgents/$(LABEL).plist
EXEC    := $(APPDIR)/$(APP)/Contents/MacOS/$(APPNAME)

VERSION := 0.1.0
DIST    := $(APPNAME)-$(VERSION).zip

.PHONY: all build app dist install install-agent uninstall-agent uninstall clean

all: app

build: $(BINARY)

$(BINARY): $(SOURCE)
	swiftc -O -o $(BINARY) $(SOURCE)

# The .icns is generated from icon.svg rather than committed, so the SVG stays
# the single source of truth. qlmanage/sips/iconutil all ship with macOS.
AppIcon.icns: icon.svg
	rm -rf $(ICONSET) icon.svg.png
	mkdir -p $(ICONSET)
	qlmanage -t -s 1024 -o . icon.svg >/dev/null 2>&1
	sips -z 16 16     icon.svg.png --out $(ICONSET)/icon_16x16.png      >/dev/null
	sips -z 32 32     icon.svg.png --out $(ICONSET)/icon_16x16@2x.png   >/dev/null
	sips -z 32 32     icon.svg.png --out $(ICONSET)/icon_32x32.png      >/dev/null
	sips -z 64 64     icon.svg.png --out $(ICONSET)/icon_32x32@2x.png   >/dev/null
	sips -z 128 128   icon.svg.png --out $(ICONSET)/icon_128x128.png    >/dev/null
	sips -z 256 256   icon.svg.png --out $(ICONSET)/icon_128x128@2x.png >/dev/null
	sips -z 256 256   icon.svg.png --out $(ICONSET)/icon_256x256.png    >/dev/null
	sips -z 512 512   icon.svg.png --out $(ICONSET)/icon_256x256@2x.png >/dev/null
	sips -z 512 512   icon.svg.png --out $(ICONSET)/icon_512x512.png    >/dev/null
	sips -z 1024 1024 icon.svg.png --out $(ICONSET)/icon_512x512@2x.png >/dev/null
	iconutil -c icns $(ICONSET) -o AppIcon.icns
	rm -rf $(ICONSET) icon.svg.png

# A minimal bundle so the login item shows up as "TrackpadFlip" with an icon
# instead of a nameless exec box: macOS names background items after the
# executable, not after the launchd label.
app: $(BINARY) AppIcon.icns
	rm -rf $(APP)
	mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources
	cp Info.plist $(APP)/Contents/Info.plist
	cp AppIcon.icns $(APP)/Contents/Resources/AppIcon.icns
	cp $(BINARY) $(APP)/Contents/MacOS/$(APPNAME)
	codesign --force --sign - $(APP)

# Release artifact for the Homebrew cask. ditto rather than zip, so the code
# signature survives the round trip.
dist: app
	rm -f $(DIST)
	ditto -c -k --keepParent $(APP) $(DIST)
	@shasum -a 256 $(DIST)

install: app
	mkdir -p $(APPDIR) $(PREFIX)
	rm -rf $(APPDIR)/$(APP)
	cp -R $(APP) $(APPDIR)/
	ln -sf $(EXEC) $(PREFIX)/$(BINARY)
	@echo "installed $(APPDIR)/$(APP) with $(PREFIX)/$(BINARY) pointing into it"

# Optional: runs `watch` at login so resets are repaired in the background.
#
# Registers the app itself as a login item rather than dropping a plist into
# ~/Library/LaunchAgents. A plist there is filed as a "legacy agent" under
# "Unknown Developer" and drawn as an anonymous exec box; an app-type record is
# what carries the name and icon. It also means no plist to install at all.
install-agent: install
	@launchctl bootout gui/$(shell id -u)/$(LABEL) 2>/dev/null || true
	@rm -f $(AGENT)
	$(EXEC) register
	@open -a $(APPDIR)/$(APP)
	@echo "TrackpadFlip.app registered and started"

uninstall-agent:
	-@pkill -f "$(APP)/Contents/MacOS/$(APPNAME)" 2>/dev/null || true
	-@$(EXEC) unregister 2>/dev/null || true
	@launchctl bootout gui/$(shell id -u)/$(LABEL) 2>/dev/null || true
	@rm -f $(AGENT)
	@echo "login item removed"

# Restores normal orientation before removing everything.
uninstall: uninstall-agent
	-$(PREFIX)/$(BINARY) off
	rm -f $(PREFIX)/$(BINARY)
	rm -rf $(APPDIR)/$(APP)
	@echo "uninstalled — the Login Items entry clears on next logout"

clean:
	rm -rf $(BINARY) $(APP) $(ICONSET) AppIcon.icns icon.svg.png
