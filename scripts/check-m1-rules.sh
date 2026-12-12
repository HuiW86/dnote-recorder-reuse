#!/usr/bin/env bash
# Static checks for CLAUDE.md hard rules 1 and 3 (test-spec.md §3.5 gate 1).
#   1. No irreversible device command literals (0x93 factory reset, 0x94 format,
#      0xB0/0xB1 firmware upgrade) in app, client or prototype sources. Test code is
#      exempt so it can assert the whitelist.
#   2. M1 modules in ReviveKit must not use networking APIs.
#   3. SyncEngine knows devices only through DeviceSource (ADR-010): it must not import
#      the D·NOTE modules, so a second device needs no change to the sync state machine.
# Exit status is non-zero on any violation.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
app="$root/app"
fail=0

# The Python client and the iOS prototype talk to real cards too: same rule, same exemption for tests.
# client/check_log.py only reads exported logs to assert these were never sent, so it is exempt too.
forbidden=$(grep -rniE '0x(93|94|b0|b1)\b' "$app" "$root/client" "$root/ios-prototype" \
  --include='*.swift' --include='*.py' --exclude-dir=Tests --exclude-dir=tests --exclude-dir=.build \
  --exclude-dir=.build-linux --exclude-dir=.venv --exclude=check_log.py || true)
if [[ -n "$forbidden" ]]; then
  echo "FAIL: irreversible device command literal found (CLAUDE.md rule 1):"
  echo "$forbidden"
  fail=1
fi

# LibraryTools and the revive tool (features.md X19) are offline too, though not part of M1.
m1_modules=(CardProtocol CardLink CardService DeviceSource Library SyncEngine Player Transcription AppModel LibraryTools Glossary revive)
for m in "${m1_modules[@]}"; do
  dir="$app/ReviveKit/Sources/$m"
  [[ -d "$dir" ]] || continue
  net=$(grep -rnE '\bimport (Network|FoundationNetworking)\b|URLSession|URLRequest|NWConnection|NSURLConnection|CFNetwork' \
    "$dir" --include='*.swift' || true)
  if [[ -n "$net" ]]; then
    echo "FAIL: networking API in M1 module $m (CLAUDE.md rule 3):"
    echo "$net"
    fail=1
  fi
done

# The Assistant module talks to AI services over the network, LinkImport downloads podcast
# links (features.md X12), and Account talks to our backend (features.md K1). Device and offline
# modules must not import any of them (CLAUDE.md rule 3): only the app shell and AppModel's AI,
# link-import and account screens may.
offline_modules=(CardProtocol CardLink CardService DeviceSource Library SyncEngine Player Transcription Diarization LibraryTools AIRoute Glossary LiveStatus WidgetFeed revive)
for m in "${offline_modules[@]}"; do
  dir="$app/ReviveKit/Sources/$m"
  [[ -d "$dir" ]] || continue
  uses=$(grep -rnE '^[[:space:]]*(@testable[[:space:]]+)?import[[:space:]]+(Assistant|LinkImport|Account)\b' "$dir" --include='*.swift' || true)
  if [[ -n "$uses" ]]; then
    echo "FAIL: offline module $m imports a networking module (CLAUDE.md rule 3):"
    echo "$uses"
    fail=1
  fi
done

# Diarization (X30, ADR-016) runs FluidAudio offline. Only SpeakerModelDownload.swift, called from
# an explicit user action, may turn FluidAudio's network use on or point it at a registry.
diar="$app/ReviveKit/Sources/Diarization"
if [[ -d "$diar" ]]; then
  net=$(grep -rnE 'offlineMode[[:space:]]*=[[:space:]]*false|ModelRegistry\.|ModelHub\.download|URLSession|URLRequest' \
    "$diar" --include='*.swift' | grep -v "^$diar/SpeakerModelDownload.swift:" || true)
  if [[ -n "$net" ]]; then
    echo "FAIL: Diarization may reach the network only in SpeakerModelDownload.swift (ADR-016):"
    echo "$net"
    fail=1
  fi
fi

# Glossary (X23, ADR-015 item 6) and CloudLibrary (X31, ADR-017) are shared with mac-beanpod, which
# may not import 闻笺's modules: they import Foundation and nothing else.
for shared in Glossary CloudLibrary; do
glossary="$app/ReviveKit/Sources/$shared"
if [[ -d "$glossary" ]]; then
  # Any import: attributes with or without arguments (@testable, @_spi(X)), access levels (internal import) and kinds
  # (import struct X.Y) included; only a plain Foundation passes.
  uses=$(grep -rnE '^[[:space:]]*(@[A-Za-z_]+(\([^)]*\))?[[:space:]]*)*((public|package|internal|fileprivate|private)[[:space:]]+)?import[[:space:]]' \
    "$glossary" --include='*.swift' | grep -vE ':[[:space:]]*import[[:space:]]+Foundation[[:space:]]*$' || true)
  if [[ -n "$uses" ]]; then
    echo "FAIL: $shared imports something other than Foundation (ADR-015 item 6, ADR-017; keep it Foundation-only):"
    echo "$uses"
    fail=1
  fi
fi
done

# The widgets' snapshot (X35) is linked by the widget extension, which must never reach the network
# or the card: Foundation and nothing else.
wf="$app/ReviveKit/Sources/WidgetFeed"
if [[ -d "$wf" ]]; then
  uses=$(grep -rnE '^[[:space:]]*(@[A-Za-z_]+(\([^)]*\))?[[:space:]]*)*((public|package|internal|fileprivate|private)[[:space:]]+)?import[[:space:]]' \
    "$wf" --include='*.swift' | grep -vE ':[[:space:]]*import[[:space:]]+Foundation[[:space:]]*$' || true)
  if [[ -n "$uses" ]]; then
    echo "FAIL: WidgetFeed imports something other than Foundation (features.md X35; the widgets stay offline):"
    echo "$uses"
    fail=1
  fi
fi

# iCloud sync (X31, ADR-017 decision 7): pairing, recording, card sync, playback and export never
# depend on it. Device modules and the local library import neither the exchange records nor CloudKit.
for m in CardProtocol CardLink CardService DeviceSource SyncEngine Player Library Transcription Diarization LiveStatus WidgetFeed; do
  dir="$app/ReviveKit/Sources/$m"
  [[ -d "$dir" ]] || continue
  uses=$(grep -rnE '^[[:space:]]*(@testable[[:space:]]+)?import[[:space:]]+(CloudLibrary|LibraryCloud|CloudSync|CloudKit)\b' "$dir" --include='*.swift' || true)
  if [[ -n "$uses" ]]; then
    echo "FAIL: device or library module $m imports iCloud sync (CLAUDE.md rule 3, ADR-017):"
    echo "$uses"
    fail=1
  fi
done

# LibraryCloud decides what to send and how to apply what arrives; moving records is the CloudKit
# layer's job. It neither imports CloudKit nor uses the network (ADR-017), so it stays testable offline.
lc="$app/ReviveKit/Sources/LibraryCloud"
if [[ -d "$lc" ]]; then
  net=$(grep -rnE '\bimport (CloudKit|Network|FoundationNetworking)\b|URLSession|URLRequest|NWConnection' "$lc" --include='*.swift' || true)
  if [[ -n "$net" ]]; then
    echo "FAIL: LibraryCloud uses CloudKit or the network (ADR-017; that belongs to the CloudKit layer):"
    echo "$net"
    fail=1
  fi
fi

# SyncEngine and DeviceSource are device-neutral (ADR-010): no D·NOTE module behind them.
for m in SyncEngine DeviceSource; do
  dir="$app/ReviveKit/Sources/$m"
  [[ -d "$dir" ]] || continue
  uses=$(grep -rnE '^[[:space:]]*(@testable[[:space:]]+)?import[[:space:]]+(CardProtocol|CardLink|CardService)\b' \
    "$dir" --include='*.swift' || true)
  if [[ -n "$uses" ]]; then
    echo "FAIL: device-neutral module $m imports a D·NOTE module (ADR-010):"
    echo "$uses"
    fail=1
  fi
done

# The beanpod-based Mac app (mac-beanpod, docs/adr/014) reaches D·NOTE cards only through App/DNote,
# and only to copy (CardCopyModel): no other file there may import 闻笺's card modules, and that
# folder may not delete from, pair with or record on a card, nor use the network (rules 1-3).
pod="$root/mac-beanpod"
if [[ -d "$pod" ]]; then
  # App/Cloud (iCloud sync, X31, ADR-017) keeps a ReviveKit library as its mirror, so it may import
  # Library, and nothing that reaches a card.
  outside=$(grep -rnE '^[[:space:]]*import[[:space:]]+(CardProtocol|CardLink|CardService|SyncEngine|AppModel|Library|DeviceSource)\b' \
    "$pod/App" "$pod/Shared" "$pod/Sources" --include='*.swift' | grep -v "^$pod/App/DNote/" \
    | grep -vE "^$pod/App/Cloud/[^:]+:[0-9]+:[[:space:]]*import[[:space:]]+Library\b" || true)
  if [[ -n "$outside" ]]; then
    echo "FAIL: mac-beanpod imports a 闻笺 card module outside App/DNote (docs/adr/014):"
    echo "$outside"
    fail=1
  fi
  # Only App/Cloud talks to iCloud; App/DNote, the card copy, never does (rule 3).
  icloud=$(grep -rnE '^[[:space:]]*import[[:space:]]+(CloudKit|CloudSync|LibraryCloud|CloudLibrary)\b' \
    "$pod/App" "$pod/Shared" "$pod/Sources" --include='*.swift' | grep -v "^$pod/App/Cloud/" || true)
  if [[ -n "$icloud" ]]; then
    echo "FAIL: mac-beanpod imports the iCloud modules outside App/Cloud (ADR-017):"
    echo "$icloud"
    fail=1
  fi
  # New local recording ids come only from BeanStore.newRecordingID (Shared/Trash.swift), which
  # also skips ids held in 最近删除; restoring one of those would replace the new recording (#181).
  ids=$(grep -rnE 'while[[:space:]]+recordings\.contains\(where:[[:space:]]*\{[[:space:]]*\$0\.id[[:space:]]*==' \
    "$pod/App" "$pod/Shared" --include='*.swift' | grep -v "^$pod/Shared/Trash.swift:" || true)
  if [[ -n "$ids" ]]; then
    echo "FAIL: mac-beanpod picks a new recording id by hand; use newRecordingID(near:) (Shared/Trash.swift):"
    echo "$ids"
    fail=1
  fi
  # Calendar events (X28, #237) are never written by the app: the user edits a CalendarDraft and
  # confirms it in the system's Calendar app, so no calendar permission is declared either.
  events=$(grep -rnE '\bEKEvent\b|AccessToEvents|defaultCalendarForNewEvents|requestAccess\(to:[[:space:]]*\.event\b|NSCalendars[A-Za-z]*UsageDescription' \
    "$pod/App" "$pod/Shared" "$pod/Sources" "$pod/project.yml" --include='*.swift' --include='*.plist' --include='*.yml' || true)
  if [[ -n "$events" ]]; then
    echo "FAIL: mac-beanpod writes calendar events itself; hand a CalendarDraft to CalendarHandoff.open (App/CalendarHandoff.swift):"
    echo "$events"
    fail=1
  fi
  bridge="$pod/App/DNote"
  if [[ -d "$bridge" ]]; then
    bad=$(grep -rnE '0x(93|94|b0|b1|91|a0|a2)\b|\.delete\(|\bpair\(|unpair|startRecording|stopRecording|deleteAfterSync[[:space:]]*=[[:space:]]*true|CardService\(|URLSession|URLRequest|NWConnection|\bprocess\(|processAllPending|upgradeRoughNotes|import[[:space:]]+(Network|Assistant|LinkImport|Account)\b' \
      "$bridge" --include='*.swift' -i || true)
    if [[ -n "$bad" ]]; then
      echo "FAIL: mac-beanpod/App/DNote must only copy, through CardCopyModel, offline, and never start transcribing (docs/adr/014; rules 1-3):"
      echo "$bad"
      fail=1
    fi
  fi
fi

if [[ $fail -eq 0 ]]; then
  echo "OK: M1 static rules pass"
fi
exit $fail
