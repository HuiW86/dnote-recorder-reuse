// swift-tools-version:6.2
// Module layout follows docs/prd.md §1. M1 modules must not depend on any
// networking library; scripts/check-m1-rules.sh enforces this in CI.

import PackageDescription

let package = Package(
    name: "ReviveKit",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "ReviveKit", targets: [
            "CardProtocol", "CardLink", "CardService", "DeviceSource", "Library", "SyncEngine", "Player",
            "Transcription", "AppModel", "MeetingDocuments", "Assistant", "LinkImport", "Account", "AIRoute",
            "Glossary", "LiveStatus", "Diarization", "CloudLibrary", "LibraryCloud", "CloudSync", "Spotlight", "AppLock", "WidgetFeed",
        ]),
        // The Live Activity's state, for the widget extension too (features.md X25).
        .library(name: "LiveStatus", targets: ["LiveStatus"]),
        // What the home-screen and lock-screen widgets show (features.md X35), for the extension too.
        .library(name: "WidgetFeed", targets: ["WidgetFeed"]),
        // The library on the command line and as an MCP server for AI assistants (features.md X19).
        .executable(name: "revive", targets: ["revive"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.12.0"),
        // On-device speaker diarization (features.md X30, ADR-016). Only the diarizer: no TTS and
        // no text-normalization binary (package traits, hence tools 6.2 and Xcode 26).
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.6", traits: ["Diarizer"]),
    ],
    targets: [
        // Frame codec, command whitelist, decryption, OGG muxing, firmware table.
        .target(name: "CardProtocol"),
        // CoreBluetooth transport: scan, connect, notify, pending reconnect.
        .target(name: "CardLink", dependencies: ["CardProtocol"]),
        // What SyncEngine needs from any recording device (ADR-010). Foundation only: no D·NOTE
        // frames, commands, encryption or file names.
        .target(name: "DeviceSource"),
        // Device operations, pairing, unsolicited events; `CardSyncSource` makes the card a DeviceSource.
        .target(name: "CardService", dependencies: ["CardProtocol", "CardLink", "DeviceSource"]),
        // Local database and audio files.
        .target(name: "MeetingDocuments"),
        .target(name: "Library", dependencies: ["MeetingDocuments", "Glossary", .product(name: "GRDB", package: "GRDB.swift")]),
        // Device files -> local library, per the sync state machine. Knows devices only through
        // DeviceSource, never the D·NOTE modules (ADR-010; scripts/check-m1-rules.sh).
        .target(name: "SyncEngine", dependencies: ["DeviceSource", "Library"]),
        // Playback and export of stored OGG files. Glossary for the 「听原声」 window of review items.
        .target(name: "Player", dependencies: ["Library", "Glossary"]),
        // On-device speech recognition of stored recordings (features.md X9). Offline: no
        // networking, enforced by scripts/check-m1-rules.sh like the M1 modules.
        .target(name: "Transcription", dependencies: ["Library", "Player", "Glossary"]),
        // Who spoke when, on the device (features.md X30, ADR-016). Offline: only
        // SpeakerModelDownload.swift may let FluidAudio fetch its models (scripts/check-m1-rules.sh).
        .target(name: "Diarization", dependencies: ["Library", "Player", "Transcription",
                                                    .product(name: "FluidAudio", package: "FluidAudio")]),
        // Screen state for the SwiftUI app (no views): one session over the device stack,
        // onboarding, pairing, home and recording detail (product-spec.md). Tested against the fake card.
        // What the Live Activity shows (features.md X25): Foundation only, linked by the widget
        // extension, offline like the M1 modules (scripts/check-m1-rules.sh).
        .target(name: "LiveStatus"),
        .target(name: "AppModel", dependencies: ["MeetingDocuments", "CardLink", "CardService", "Library", "SyncEngine", "Player", "Glossary",
                                                 "Transcription", "Assistant", "LinkImport", "Account", "AIRoute",
                                                 "Diarization", "Spotlight", "AppLock", "WidgetFeed"]),
        // Summaries through a service the user configures (features.md X11, G1; ADR-009). The one
        // module allowed to use the network: no device module may depend on it (CLAUDE.md rule 3).
        .target(name: "Assistant", dependencies: ["Library", "MeetingDocuments", "Player", "Transcription", "Glossary"]),
        // Podcast links -> audio files (features.md X12). Uses the network, only for the link the
        // user pasted and Apple's podcast lookup; Foundation only, no other module. Like
        // Assistant, no device or offline module may depend on it (scripts/check-m1-rules.sh).
        .target(name: "LinkImport"),
        // The optional 闻笺 account on our backend (features.md K1). Uses the network; Foundation only
        // (Security for the Keychain where it exists). No device or offline module may depend on it
        // (CLAUDE.md rule 3; scripts/check-m1-rules.sh): the card works without an account.
        .target(name: "Account"),
        // Which AI path (this phone, the user's service, the 闻笺 account) a transcription or a
        // summary takes, and what to confirm first (product-spec.md §7.3b). Rules only: Foundation,
        // offline like the M1 modules (scripts/check-m1-rules.sh).
        .target(name: "AIRoute"),
        // Term and name glossary of X23 (ADR-015, prd.md §5.15-5.17): model and rules, glossary
        // packs, pinyin and offline candidate recall. Foundation only and offline, importing no
        // other 闻笺 module, so mac-beanpod can share it (scripts/check-m1-rules.sh).
        .target(name: "Glossary"),
        // What iPhone and Mac exchange through the user's iCloud private database (features.md X31,
        // ADR-017): record names, content keys, stamped fields and their merge. Foundation only and no
        // other 闻笺 module, so mac-beanpod can share it; no device module may import it
        // (scripts/check-m1-rules.sh).
        .target(name: "CloudLibrary"),
        // Spotlight entries (features.md X36): Foundation, plus CoreSpotlight where there is one.
        .target(name: "Spotlight"),
        // 面容 ID 锁 (features.md X37): when pages lock, and the owner check.
        .target(name: "AppLock"),
        // The widgets' snapshot (features.md X35): Foundation only, offline, linked by the extension.
        .target(name: "WidgetFeed"),
        // The library's side of iCloud sync (features.md X31, ADR-017): local changes -> exchange
        // records, arrived records -> the library, two copies of one recording folded into one. No
        // CloudKit and no networking here; no device module may import it (scripts/check-m1-rules.sh).
        // CKSyncEngine between LibraryCloud and the user's iCloud private database (features.md X31,
        // ADR-017). Apple platforms only; off until the user turns it on.
        .target(name: "CloudSync", dependencies: ["CloudLibrary", "LibraryCloud"]),
        .target(name: "LibraryCloud", dependencies: ["CloudLibrary", "Library", "MeetingDocuments",
                                                     .product(name: "GRDB", package: "GRDB.swift")]),
        // Search, read, list todos and add to the library for an AI assistant (features.md X19).
        // Offline like the M1 modules: only Library, no networking (scripts/check-m1-rules.sh).
        .target(name: "LibraryTools", dependencies: ["Library", "MeetingDocuments"]),
        // `revive`: LibraryTools on the command line and over MCP stdio. Player converts added audio
        // on the Mac; elsewhere (Linux test runs) the tool has no audio command.
        .executableTarget(name: "revive", dependencies: [
            "Library", "LibraryTools", .target(name: "Player", condition: .when(platforms: [.macOS])),
        ]),

        // Fake card and evidence replay for integration tests (test-spec.md §2). Lives under
        // Tests/ and is not part of the product, so it never ships in the app.
        .target(name: "CardTestSupport", dependencies: ["CardProtocol", "CardLink"], path: "Tests/CardTestSupport"),

        .testTarget(
            name: "CardProtocolTests",
            dependencies: ["CardProtocol", "CardTestSupport"],
            resources: [.copy("Fixtures")]
        ),
        .testTarget(name: "CardLinkTests", dependencies: ["CardProtocol", "CardLink", "CardTestSupport"]),
        .testTarget(name: "CardServiceTests", dependencies: [
            "CardProtocol", "CardLink", "CardService", "CardTestSupport", "DeviceSource",
        ]),
        .testTarget(name: "LibraryTests", dependencies: ["Library", "Glossary", "MeetingDocuments"]),
        .testTarget(name: "TranscriptionTests", dependencies: ["Library", "Glossary", "Transcription"]),
        .testTarget(name: "DiarizationTests", dependencies: ["Diarization", "Library", "Transcription"]),
        .testTarget(
            name: "AssistantTests",
            dependencies: ["Library", "Glossary", "Assistant", "MeetingDocuments", "Transcription", "Player", "CardProtocol", "CardTestSupport"],
            // Read from the source tree by PromptFixtureTests; shared with the backend's tests.
            exclude: ["Fixtures"]
        ),
        .testTarget(name: "LinkImportTests", dependencies: ["LinkImport"]),
        .testTarget(name: "AccountTests", dependencies: ["Account"]),
        .testTarget(name: "AIRouteTests", dependencies: ["AIRoute"]),
        .testTarget(name: "LiveStatusTests", dependencies: ["LiveStatus"]),
        // Fixtures/recall.json is read from the source tree; client/glossary_recall.py writes it.
        .testTarget(name: "CloudLibraryTests", dependencies: ["CloudLibrary"]),
        .testTarget(name: "SpotlightTests", dependencies: ["Spotlight"]),
        .testTarget(name: "AppLockTests", dependencies: ["AppLock"]),
        .testTarget(name: "WidgetFeedTests", dependencies: ["WidgetFeed"]),
        .testTarget(name: "LibraryCloudTests", dependencies: ["CloudLibrary", "Library", "LibraryCloud"]),
        .testTarget(name: "GlossaryTests", dependencies: ["Glossary"], exclude: ["Fixtures"]),
        .testTarget(name: "LibraryToolsTests", dependencies: ["Library", "LibraryTools"]),
        .testTarget(name: "PlayerTests", dependencies: ["CardProtocol", "Library", "Player", "CardTestSupport"]),
        .testTarget(name: "SyncEngineTests", dependencies: [
            "CardProtocol", "CardLink", "CardService", "DeviceSource", "Library", "SyncEngine", "CardTestSupport",
        ]),
        .testTarget(name: "AppModelTests", dependencies: [
            "AppModel", "Glossary", "CardProtocol", "CardLink", "CardService", "Library", "SyncEngine", "Player", "CardTestSupport",
            "Assistant", "LinkImport", "Account", "AIRoute", "Spotlight", "AppLock", "WidgetFeed",
        ]),
        .testTarget(name: "ArchitectureTests", dependencies: [
            "CardProtocol", "CardLink", "CardService", "DeviceSource", "Library", "SyncEngine", "Player", "AppModel",
        ]),
    ]
)
