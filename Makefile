SHELL := /bin/bash
.SHELLFLAGS := -eu -o pipefail -c
BUILD ?= $(CURDIR)/.build/xcode
ID ?= dev.voiceinbox.$(TEAM)
XCODE = xcodebuild -quiet -project VoiceInbox.xcodeproj -configuration Debug -derivedDataPath "$(BUILD)"
PAIR = $(BUILD)/Build/Products/Debug/Pair.app/Contents/MacOS/Pair

.PHONY: help project relay pair forget phone test
help:
	@echo 'make relay THREAD=… | make pair TEAM=… | make phone TEAM=… | make test'

project:
	@test -n "$(TEAM)" || { echo "Set TEAM to your Apple development team ID."; exit 1; }
	@printf 'DEVELOPMENT_TEAM = %s\nINBOX_ID = %s\n' "$(TEAM)" "$(ID)" > Local.xcconfig
	xcodegen generate

.build/route: Relay/Route.swift
	@mkdir -p .build
	swiftc -parse-as-library -target arm64-apple-macos15.0 $< -o $@

relay: .build/route
	@test -n "$(THREAD)" || { echo "Set THREAD to the ID of an existing Auto or Supervised T3 thread."; exit 1; }
	ROTATE="$(ROTATE)" /usr/bin/python3 -B Relay/start.py "$(THREAD)"

forget: project
	$(XCODE) -scheme Pair -destination 'platform=macOS,arch=arm64' build
	"$(PAIR)" forget

pair: project
	$(XCODE) -scheme Pair -destination 'platform=macOS,arch=arm64' build
ifdef PAIR_HOST
	ssh -T -- "$(PAIR_HOST)" '/usr/bin/python3 -B "$$HOME/Library/Application Support/VoiceInbox/invite.py"' | "$(PAIR)"
else
	/usr/bin/python3 -B Relay/invite.py | "$(PAIR)"
endif

phone: project
	$(XCODE) -scheme VoiceInbox -destination 'generic/platform=iOS' build

test: .build/route
	@mkdir -p .build
	say -o .build/fixture.aiff "An idea for my next bike ride"
	afconvert -f m4af -d aac@16000 -c 1 -b 32000 .build/fixture.aiff .build/fixture.m4a
	swiftc -parse-as-library Watch/ClipStore.swift Phone/Outbox.swift Shared/Pairing.swift Tests/Delivery.swift -o .build/delivery
	.build/delivery "$$(mktemp -d .build/test.XXXXXX)" .build/fixture.m4a
	VOICE_SAMPLE=.build/fixture.m4a /usr/bin/python3 -B Tests/server_test.py
