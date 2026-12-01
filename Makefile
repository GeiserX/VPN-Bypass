.PHONY: build build-helper bundle clean run install install-helper release dmg

APP_NAME = VPN Bypass
BUNDLE_ID = com.geiserx.vpn-bypass
HELPER_ID = com.geiserx.vpnbypass.helper
# Per-app routing's system extension, inside the app at Contents/Library/SystemExtensions.
PROXY_ID = com.geiserx.vpn-bypass.proxy
PROXY_BUNDLE = $(APP_BUNDLE)/Contents/Library/SystemExtensions/$(PROXY_ID).systemextension
# Where `make build` puts the universal binaries. SwiftPM picks the folder
# (.build/apple/Products/Release before Swift 6.4, .build/out/Products/Release
# since), so ask it rather than name one. Asked once, when a recipe first uses it.
BUILD_DIR = $(eval BUILD_DIR := $(shell swift build -c release --arch arm64 --arch x86_64 --show-bin-path))$(or $(BUILD_DIR),$(error swift build --show-bin-path returned no path))
APP_BUNDLE = $(APP_NAME).app
HELPER_BUILD_DIR = .build/helper
VERSION = $(shell git describe --tags --abbrev=0 2>/dev/null | sed 's/^v//' || echo "0.0.0")

# Main app build (universal binary)
build:
	swift build -c release --arch arm64 --arch x86_64

# Helper tool build (universal binary)
build-helper:
	@echo "Building privileged helper..."
	@mkdir -p $(HELPER_BUILD_DIR)
	@swiftc -O \
		-import-objc-header Helper/NSXPCConnection+AuditToken.h \
		-target arm64-apple-macos13.0 \
		-Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker Helper/Info.plist \
		-o $(HELPER_BUILD_DIR)/$(HELPER_ID)-arm64 \
		Sources/VPNBypassCore/HelperProtocol.swift \
		Sources/VPNBypassCore/RouteKernel.swift \
		Sources/VPNBypassCore/TunnelOwnership.swift \
		Sources/VPNBypassCore/DNSQueryLine.swift \
		Sources/VPNBypassCore/WildcardDNS.swift \
		Sources/VPNBypassCore/ScopedDefaultRoute.swift \
		Sources/VPNBypassCore/HostsBlockSection.swift \
		Helper/DNSCapture.swift \
		Helper/WildcardForwarder.swift \
		Helper/ScopedDefaultKeeper.swift \
		Helper/HelperTool.swift \
		Helper/main.swift
	@swiftc -O \
		-import-objc-header Helper/NSXPCConnection+AuditToken.h \
		-target x86_64-apple-macos13.0 \
		-Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker Helper/Info.plist \
		-o $(HELPER_BUILD_DIR)/$(HELPER_ID)-x86_64 \
		Sources/VPNBypassCore/HelperProtocol.swift \
		Sources/VPNBypassCore/RouteKernel.swift \
		Sources/VPNBypassCore/TunnelOwnership.swift \
		Sources/VPNBypassCore/DNSQueryLine.swift \
		Sources/VPNBypassCore/WildcardDNS.swift \
		Sources/VPNBypassCore/ScopedDefaultRoute.swift \
		Sources/VPNBypassCore/HostsBlockSection.swift \
		Helper/DNSCapture.swift \
		Helper/WildcardForwarder.swift \
		Helper/ScopedDefaultKeeper.swift \
		Helper/HelperTool.swift \
		Helper/main.swift
	@lipo -create \
		$(HELPER_BUILD_DIR)/$(HELPER_ID)-arm64 \
		$(HELPER_BUILD_DIR)/$(HELPER_ID)-x86_64 \
		-output $(HELPER_BUILD_DIR)/$(HELPER_ID)
	@rm $(HELPER_BUILD_DIR)/$(HELPER_ID)-arm64 $(HELPER_BUILD_DIR)/$(HELPER_ID)-x86_64
	@echo "Helper built (universal): $(HELPER_BUILD_DIR)/$(HELPER_ID)"

# Create app bundle with helper embedded
bundle: build build-helper
	@echo "Creating app bundle..."
	@rm -rf "$(APP_BUNDLE)"
	@mkdir -p "$(APP_BUNDLE)/Contents/MacOS"
	@mkdir -p "$(APP_BUNDLE)/Contents/Resources"
	@mkdir -p "$(APP_BUNDLE)/Contents/Library/LaunchDaemons"
	@# The executable is named "VPN Bypass" because macOS's extension approval alert names the
	@# app by that file name. VPNBypass, the old name, stays as a link: an older running copy
	@# watches it to notice the update, and a login item written by an older version starts it.
	@cp $(BUILD_DIR)/VPNBypass "$(APP_BUNDLE)/Contents/MacOS/VPN Bypass"
	@ln -s "VPN Bypass" "$(APP_BUNDLE)/Contents/MacOS/VPNBypass"
	@# Bundle the vpnb control CLI alongside the app binary. It's a SwiftPM
	@# executable target, so the universal `swift build` above already produced
	@# it at $(BUILD_DIR)/vpnb (same arm64+x86_64 treatment as VPNBypass). The
	@# Homebrew cask's `binary` stanza symlinks it onto PATH.
	@cp $(BUILD_DIR)/vpnb "$(APP_BUNDLE)/Contents/MacOS/"
	@cp Info.plist "$(APP_BUNDLE)/Contents/"
	@/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $(VERSION)" "$(APP_BUNDLE)/Contents/Info.plist"
	@/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $(VERSION)" "$(APP_BUNDLE)/Contents/Info.plist"
	@echo "Version stamped: $(VERSION)"
	@cp $(HELPER_BUILD_DIR)/$(HELPER_ID) "$(APP_BUNDLE)/Contents/MacOS/"
	@cp Helper/Launchd.plist "$(APP_BUNDLE)/Contents/Library/LaunchDaemons/$(HELPER_ID).plist"
	@echo "APPL????" > "$(APP_BUNDLE)/Contents/PkgInfo"
	@# Copy assets
	@cp assets/AppIcon.icns "$(APP_BUNDLE)/Contents/Resources/"
	@cp assets/VPNBypass.png "$(APP_BUNDLE)/Contents/Resources/"
	@cp assets/author-avatar.png "$(APP_BUNDLE)/Contents/Resources/"
	@cp assets/menubar-icon.png "$(APP_BUNDLE)/Contents/Resources/"
	@cp assets/menubar-icon@2x.png "$(APP_BUNDLE)/Contents/Resources/"
	@cp assets/menubar-icon-active.png "$(APP_BUNDLE)/Contents/Resources/"
	@cp assets/menubar-icon-active@2x.png "$(APP_BUNDLE)/Contents/Resources/"
	@cp assets/menubar-icon-error.png "$(APP_BUNDLE)/Contents/Resources/"
	@cp assets/menubar-icon-error@2x.png "$(APP_BUNDLE)/Contents/Resources/"
	@# Copy localizations and language manifest
	@cp -R Sources/VPNBypassCore/Resources/*.lproj "$(APP_BUNDLE)/Contents/Resources/"
	@cp Sources/VPNBypassCore/Resources/languages.json "$(APP_BUNDLE)/Contents/Resources/"
	@# Copy the service catalogue; an empty copy fails here instead of shipping no services
	@mkdir -p "$(APP_BUNDLE)/Contents/Resources/catalogue"
	@cp Sources/VPNBypassCore/Resources/catalogue/*.json "$(APP_BUNDLE)/Contents/Resources/catalogue/"
	@ls "$(APP_BUNDLE)"/Contents/Resources/catalogue/*.json >/dev/null
	@# The Shortcuts actions: Shortcuts finds them only through Metadata.appintents
	@scripts/appintents-metadata.sh "$(APP_BUNDLE)"
	@# Per-app routing's system extension. macOS replaces an installed extension only when its
	@# version changes, so it carries the app's version.
	@mkdir -p "$(PROXY_BUNDLE)/Contents/MacOS" "$(PROXY_BUNDLE)/Contents/Resources"
	@cp "$(BUILD_DIR)/$(PROXY_ID)" "$(PROXY_BUNDLE)/Contents/MacOS/"
	@cp Proxy/Info.plist "$(PROXY_BUNDLE)/Contents/"
	@/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $(VERSION)" "$(PROXY_BUNDLE)/Contents/Info.plist"
	@/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $(VERSION)" "$(PROXY_BUNDLE)/Contents/Info.plist"
	@cp assets/AppIcon.icns "$(PROXY_BUNDLE)/Contents/Resources/"
	@cp -R Proxy/*.lproj "$(PROXY_BUNDLE)/Contents/Resources/"
	@scripts/check-extension-bundle.sh "$(APP_BUNDLE)"
	@echo "App bundle created: $(APP_BUNDLE)"

clean:
	swift package clean
	rm -rf "$(APP_BUNDLE)"
	rm -rf $(HELPER_BUILD_DIR)

run: bundle
	@open "$(APP_BUNDLE)"

# Install app to /Applications
install: bundle
	@echo "Installing to /Applications..."
	@rm -rf "/Applications/$(APP_BUNDLE)"
	@cp -R "$(APP_BUNDLE)" /Applications/
	@echo "Installed to /Applications/$(APP_BUNDLE)"

# Install helper (requires admin)
# This copies the helper to /Library/PrivilegedHelperTools and loads the launchd plist
install-helper: build-helper
	@echo "Installing privileged helper (requires admin)..."
	@sudo mkdir -p /Library/PrivilegedHelperTools
	@sudo cp $(HELPER_BUILD_DIR)/$(HELPER_ID) /Library/PrivilegedHelperTools/
	@sudo chmod 544 /Library/PrivilegedHelperTools/$(HELPER_ID)
	@sudo chown root:wheel /Library/PrivilegedHelperTools/$(HELPER_ID)
	@sudo cp Helper/Launchd.plist /Library/LaunchDaemons/$(HELPER_ID).plist
	@sudo chmod 644 /Library/LaunchDaemons/$(HELPER_ID).plist
	@sudo chown root:wheel /Library/LaunchDaemons/$(HELPER_ID).plist
	@sudo launchctl bootout system/$(HELPER_ID) 2>/dev/null || true
	@sudo launchctl bootstrap system /Library/LaunchDaemons/$(HELPER_ID).plist
	@echo "Helper installed and loaded"

# Uninstall helper
uninstall-helper:
	@echo "Uninstalling privileged helper..."
	@sudo launchctl bootout system/$(HELPER_ID) 2>/dev/null || true
	@sudo rm -f /Library/PrivilegedHelperTools/$(HELPER_ID)
	@sudo rm -f /Library/LaunchDaemons/$(HELPER_ID).plist
	@echo "Helper uninstalled"

# Create the signed, notarized release DMG for distribution. Needs SIGN_IDENTITY, notary
# credentials and the two provisioning profiles (see scripts/sign-and-notarize.sh); there is
# no ad-hoc fallback, since the helper only accepts an app signed by our Developer ID team.
release: bundle
	@echo "Creating release v$(VERSION)..."
	@scripts/sign-and-notarize.sh app --entitlements entitlements/app.entitlements "$(APP_BUNDLE)"
	@mkdir -p dist
	@$(MAKE) dmg
	@scripts/sign-and-notarize.sh dmg "dist/VPN-Bypass-$(VERSION).dmg"
	@echo ""
	@echo "✅ Release created!"
	@echo "   DMG: dist/VPN-Bypass-$(VERSION).dmg"
	@echo "   SHA256: $$(shasum -a 256 dist/VPN-Bypass-$(VERSION).dmg | awk '{print $$1}')"

# Create DMG
dmg:
	@echo "Creating DMG..."
	@mkdir -p dist
	@rm -f dist/VPN-Bypass-$(VERSION).dmg
	@DMG_DIR=$$(mktemp -d) && \
		cp -R "$(APP_BUNDLE)" "$$DMG_DIR/" && \
		ln -s /Applications "$$DMG_DIR/Applications" && \
		hdiutil create -volname "VPN Bypass" -srcfolder "$$DMG_DIR" -ov -format UDZO "dist/VPN-Bypass-$(VERSION).dmg" && \
		rm -rf "$$DMG_DIR"
	@echo "DMG created: dist/VPN-Bypass-$(VERSION).dmg"

# Update Homebrew cask SHA
update-cask:
	@SHA256=$$(shasum -a 256 dist/VPN-Bypass-$(VERSION).dmg | awk '{print $$1}') && \
		sed -i '' "s/sha256 \".*\"/sha256 \"$$SHA256\"/" Casks/vpn-bypass.rb && \
		sed -i '' "s/version \".*\"/version \"$(VERSION)\"/" Casks/vpn-bypass.rb
	@echo "Updated Casks/vpn-bypass.rb with SHA256 and version"

# Install via local cask (for testing)
brew-install: release
	@brew install --cask --no-quarantine ./Casks/vpn-bypass.rb

# Full release workflow
full-release: release update-cask
	@echo ""
	@echo "🎉 Full release complete!"
	@echo "Next steps:"
	@echo "  1. Upload dist/VPN-Bypass-$(VERSION).dmg to GitHub releases"
	@echo "  2. Create git tag: git tag v$(VERSION)"
	@echo "  3. Push to GitHub: git push origin v$(VERSION)"
