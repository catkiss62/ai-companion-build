# +457 reviewed: candidate callback and private recall snapshot inside fenced reply commit.
# +432 reviewed: final image alone creates the reply job; QQ images reuse album/media ownership.
# No schema/export/restore changes. Multi-image atomicity and QQ retry regressions added.
#!/usr/bin/env python3
"""Guard the removal boundary: retired transport absent, shared restore core unchanged."""
# +370 reviewed: additive, rebuildable chat catalog; export includes metadata/version,
# import validates before mutation and rebuilds in the existing restore transaction.
# No source text deletion or restore ownership change; new ZIP/legacy/stale-read tests apply.
from pathlib import Path
import hashlib
APP = Path(__file__).resolve().parents[1]
# +359 reviewed DB delta: import and invoke the one-time natural-chat worldbook migration;
# no schema, restore, transaction ownership or transfer changes.
# Reviewed +323 restore core. +328 adds only reminder import and two message-commit guards
# in app_database.dart. +332 only extends PortableCompanionState field bounds with
# rightEarX/rightEarY/rightEarRotation; transactional restore/ownership is unchanged.
# Android restore/rollback tests cover the three added fields.
# +335 passes the isolated DB to media storage, excludes the media file lease
# from backups, and serializes restore with media ownership changes. Existing
# process-recovery tests plus shared-sticker backup tests cover this reviewed delta.
# +338 changes Thought text/evidence continuity only; restore methods are unchanged.
# SQLite regressions cover revision, idempotency, legacy repair and transfer lock.
# +339 adds CreativeContract.normalizeImport before any restore mutation; it
# validates source hashes/metadata and pauses imported jobs. Creative archive
# regressions cover invalid rows, old archives, private turns and stale players.
# +342 adds an optional bounded work snapshot to the existing user/job transaction;
# identity/session checks and stale-session rollback have SQLite regressions.
# +343 staged: private-work visibility guard and optional share publication in
# the existing proactive message transaction. Restore/export implementations
# are unchanged. New archive/atomic-share behavioral tests are CI PENDING.
# +345 reviewed: snapshot_service shares unchanged archive capacity defaults between
# export/import and rejects oversized complete bundles before delivery. Cleanup and
# source preservation are covered by capacity-overflow plus restore regressions.
# +345 DB delta: only extraction/inference/history lexical candidate selection
# now filters by cue before the existing caps. No writes, schema, backup or
# ownership methods changed; beyond-cap regressions cover all three readers.
# No restore ownership/schema/transfer behavior is changed.
# +346 reviewed DB delta against beaf9ea: two additive read-only candidate
# queries and dependency-aware creative snapshot retention inside the existing
# user/job transaction. Export/import, schema and ownership are unchanged.
# prompt_candidate_capacity and creative_snapshot_retention regressions plus
# the full 1691 Flutter suite passed before this packaging-only version bump.
# +347 reviewed: additive form/revision columns; immutable generation snapshots,
# version-bound memory revisions and source pairs; retention CAS and fenced
# proactive lease renewal. Restore ownership/protocol remains unchanged.
# New SQLite export/import, stale-write and cancellation regressions are CI PENDING.
# +348: source versions/lifecycle and indexed derived links, media ownership,
# captured sources and atomic delivery. Targeted restore/lease regressions retained.
# +349 changes only the read-only browser SELECT to preserve its stored origin;
# backup/restore ownership code is unchanged, with actual SQLite provenance regression.
# +351: memory merge excludes withdrawn sources; no restore/schema/ownership
# delta. review_recovery and existing source/backup regressions validate this.
# +352: only import/call the exact-old-default spoken-dialogue migration.
# Database diff against +351 is exactly those two lines; restore/export,
# schema and ownership methods are unchanged. SQLite migration regressions
# cover preserved custom bodies/controls and one-shot behavior (392 focused tests passed).
# +354: optional source-identity isolation for exact memory duplicates, enabled
# only by the source-bound game-arrangement writer. The reviewed DB diff is
# one default-false argument, scoped duplicate selection and one stored marker.
# Restore/export/schema/ownership code is unchanged. Cross-save, ordinary
# reinforcement and actual export/import regressions passed in the 468-test suite.
# +355: read-only chat Thought candidates and topic/text writes exclude MCP/web
# evidence identities. Notebook uses existing settings; schema/export/restore
# ownership methods remain unchanged. SQLite source and archive regressions added.
# +358 reviewed: optional read-only memory retrieval bypasses recall counters only
# when explicitly requested; one new archive lease is reset by existing import
# and snapshot normalization. Schema/transfer ownership/rollback are unchanged.
# Actual archive restore/stale-write tests and the original restore suite apply.
# +360 reviewed: one startup call to the approved one-shot natural-chat revision.
# No schema, transfer, restore or ownership behavior changes; SQLite rollback
# and idempotency regressions cover the migration transaction.
# +362 reviewed: ordinary proactive feedback and thought action share the message
# transaction; same public-web helper reused. Restore/schema/ownership unchanged.
# New commit/rollback regressions and existing restore CI remain required.
# +364 reviewed: twelve additive DB lines import/call the exact spoken migration,
# validate passive recall sources before existing ordinary/proactive commits, and
# consume those references inside the winning message transactions. No schema,
# transfer, import/export or recovery method changed. 671 focused tests passed,
# including ordinary/proactive commit, cancelled ownership, source edits/deletion
# and actual backup restore invalidation. Final full restore CI remains required.
# +367 reviewed: one job-scoped manual final-provider setting and a winning
# message transaction fence reject second-channel text after the user's choice.
# No schema, restore/export, transfer or tool-authorization change. Production
# runner takeover/stop/late-response regressions and full restore suite apply.
# +371 reviewed: only import and call for the approved exact-clause prompt
# migration. Schema, snapshots, transfer and transaction ownership unchanged.
# +372: reviewed additive raw-history commit guards and persistent room-background
# media ownership exclusions; snapshot validates image/config binding. No schema,
# crypto, transfer ownership or restore-journal changes. Real ZIP/GC/stale-save
# regressions added; current CI is pending, not claimed passed.
# +374 reviewed: atomic failed-reply DS selection and question/presence lifecycle only.
# No schema, export/import, restore journal, encryption or transfer-owner changes.
# New real SQLite/runner recovery tests and the unchanged archive suite apply.
# +376 reviewed: running recovery checks the current exclusive chat lease;
# retry timing follows lease liveness and explicit DS selection clears retry wait.
# Schema/transfer/restore and tool receipts remain unchanged; real SQLite
# orphan/live/replaced/Stop and runner regressions plus full restore CI apply.
# +378 reviewed: cancellation fences inside user/job commit, per-job final effort,
# approved one-shot worldbook refresh, speech claim cleared on import and job
# snapshot pruning only. No schema/crypto/restore journal/transfer-owner changes.
# Existing restore suite and new real SQLite rollback/cancel/config tests apply.
# +380 reviewed: valid-source SQL before caps, shared prompt admission, automatic
# memory permit versions on feature changes, and source-time guards for current
# revisions/lifecycle. No schema, export/import, restore or crypto changes.
# New actual SQLite/QQ/source/permit tests await CI; not claimed passed.
# +381 reviewed: additive isolated QQ tables/snapshot validation, source-bound App commits,
# source-order successor recall, fresh restore epoch and explicit QQ pause on restore.
# No signing/crypto/transfer ownership weakening. New SQLite, runtime and media regressions await CI.
# +385 reviewed DB delta: schema64 and isolated QQ work/receipt/style/SVG tables.
# Existing export/import iterates QqArchiveSchema.tables; source validation and
# restored work revocation remain in the QQ adapter. Crypto/transfer core unchanged.
# +387 reviewed DB delta: schema65 adds QQ context_meta with idempotent migration.
# Old backup defaults and provenance roundtrip have real SQLite/Flutter regressions;
# crypto, transfer ownership and restore-journal files remain byte-identical.
# +390 reviewed DB delta: schema66 creates isolated QQ outgoing-voice metadata.
# Only version and idempotent QqArchiveSchema.create upgrade call change here;
# portable table iteration/validation covers text transcripts and child cleanup.
# Crypto, restore journal and transfer ownership stay byte-identical; full restore CI required.
# +392 reviewed DB delta: schema67 adds isolated QQ attention/reply tasks, event media owners,
# and bounded web-share refresh state. Media GC/export/import and final source guards are
# covered by recovery tests; snapshot service adds the same owner validator.
# Snapshot crypto/transfer/restore journal remain unchanged.
# +397 reviewed DB delta: readiness queries require the exact active, unsnoozed web Thought.
# No schema, snapshot, crypto, transfer or restore-journal changes. Production SQLite
# queue tests cover missing/dormant/snoozed/active/expired binding boundaries.
# +398 reviewed: explicit legacy/new profile preference formats, absent-profile preservation,
# and rollback/recovery of the selected avatar. Native/Robolectric and restore tests cover
# this additive portable state change; crypto, DB, transfer and restore journal are unchanged.
# +412 reviewed DB delta: optional transaction fences for local memory maintenance,
# topic backfill and relationship assimilation, plus exact event snapshot/source-valid checks.
# Schema, crypto, transfer and restore journal remain unchanged; real restore regression required.
# +422 reviewed DB delta: fenced illustration admission and media ownership,
# same-thumbnail album reuse, and interrupted illustration backup status.
# Schema, restore coordinator, transfer ownership and crypto remain unchanged.
# Generated album entries also receive anime and optional self-image tags.
# +430 reviewed DB delta: a work reference protects its shared artwork bytes,
# and the completion transaction publishes the same blob to the album. The
# existing album deduplication and restore/session/crypto guards are preserved.
# +434 reviewed DB delta: in-memory recall timing and diagnostic export only;
# no schema, crypto, transfer or restore transaction changes. Existing restore tests pass.
# +436 reviewed DB delta: image vision selection is saved alongside the user
# turn in its existing transaction. Removed unused live-screen reservations
# and the corresponding diagnostic budget. No schema or restore-flow changes.
# +443 reviewed DB delta: diary illustration source admission accepts the
# transactionally persisted full-history owner index as well as the recent list.
# Existing job state, work fence, blob ownership and publication checks remain.
# No schema, crypto or restore-flow changes; history export/import regression added.
# +505: reviewed QQ local-consent resume after the restore consistency marker;
# process-kill restore regression and native opt-out/standby tests cover recovery.
# +444: restore coordinator only adds explicit snapshot_restore reason to existing QQ stop.
# +447: snapshot service injects its own DB into StickerPackStorage for the
# collection-only portable v3 adapter. Restore sequencing/crypto are unchanged;
# full collection backup/restore regression covers the new portable payload.
# +448: reviewed additive read-only sticker-tag pagination query; no schema,
# crypto, transfer or restore changes. Album pagination regressions added.
# +455: reviewed vision and translation transaction ownership, regeneration revision
# and illustration publication/album identity. Schema, portable snapshot, restore
# and crypto paths are unchanged. Real SQLite ownership regressions pass.
# +456: reviewed saveQqIllustration transaction records the exact original in the existing QQ task draft.
# No schema, crypto or restore changes. Unsent/sending recovery and portable restore apply.
# +459: isolated in-memory database factory and portable profile defaults/word-slice record reviewed.
# +467 reviewed separate collection ZIP, filtered caption and enable settings, legacy extraction;
# confirmed normal restore still uses the existing journal and validated archive path.
# +522: reviewed the optional wish source guard and atomic bookmark in proactive message delivery.
# +526: reviewed one additive boolean in the DeepSeek motion preference schema.
# DeepseekAppearanceRestoreTest covers avatar snapshots, old state and full backup.
# +529 reviewed: the import transaction sets a fresh video scope and broadcasts
# it after commit. Ordinary backup restore reports bounded timing between existing
# stages. The ZIP rollback, post-commit recovery and user cancellation tests verify
# when the video scope may change. Keep all retirement checks and pinned files.
# +530 reviewed: exclude volatile video state from export; instrument restore stages and
# collect only positively identified orphan media staging under the shared lock.
# +533: video response marker is consumed with the relevant chat commit; runtime-only invitations are excluded from settings exports.
# +536: video-thread and receipt markers commit with the chat message and are
# excluded from portable settings. The ZIP regression checks both the exclusion
# and the survival of the actual video records. Schema and restore ownership are unchanged.
# +538: establish the inspiration cursor in the already-atomic source-open and
# restore transactions, after source sequence assignment. No new schema or
# changes to signing, media ownership or transfer are part of this update.
# +540: a user-requested video reply bypasses ordinary calendar quiet time.
# Finishing an absent autonomous event is a no-op. The same transaction still
# checks the video source and active conversation before committing the reply.
# +545: reviewed atomic singing authority invalidation on freeze/standby, its local-only
# backup boundary, and the transactional wish-contact callback. Regression tests cover
# failed writes, two-engine revocation and subprocess restore. Keep all retirement pins.
# +546 adds the active QQ attention index when opening an existing schema-67 database.
# +549 keeps QQ song routing and one-time approvals local across archive restore.
# +550 atomically accepts a device-scoped song intent with its user turn and excludes it on export/import.
# +555: Only adds the default-on continuousSpeech boolean in deepseek_motion.
# Avatar and archive round trips cover old preferences. Transfer and journal unchanged.
# +556: Only adds speechIdlePercent in 0..100 to the same preference group.
# +557: Only adds expressiveSpeech to deepseek_motion. No transfer/journal changes.
# +564 reviewed: the optional island source guard runs only for an island share.
# Custom text, backup format, restore journal and transfer code retain their existing behavior.
# +570 reviewed: one optional, local pre-commit snapshot of active island
# memory sources. Restore activation, fencing and transfer retirement remain
# unchanged. Exercised in fishbowl_snapshot_v570_test.dart.
# +572 reviewed: apply per-fish memory visibility before lexical, successor,
# semantic and related recall. No app DB schema, transfer or restore changes.
# Disabled and rebound retrieval covered by fishbowl_event_memory_v570_test.dart.
# +573 reviewed: share the same per-request island visibility across
# extraction, inference, self-drive and history. No restore, schema or transfer changes.
# New multi-event cases in fishbowl_event_memory_v570_test.dart.
# +574 reviewed: optional external island binding check immediately before
# a private reply commits. No schema, ownership, restore or transfer changes.
# DSH host: stop the device-local generation inside the existing restore
# fence before activation. No change to activation, recovery or transfer.
# Covered by fishbowl_transport_a_test and snapshot_process_recovery_test.
# +584 reviewed. Only portable export maps island-only preview paths to
# the shared original. No schema, transfer, restore or activation code changed.
# See the real ZIP island/album/user-attachment tests in portable_snapshot_v04256.
# +589 reviewed both changes in commitProactiveMessageIfCurrent. Recheck the
# creative delivery date, idle interval, source and daily allowance at commit,
# then use the actual delivery time. Schema, snapshots and transfer are unchanged.
# Covered by creative_gift_v589_test and creative_autonomy_test.
# +590 reviewed default prompt migration ordering and rule seeding. The
# pre-v7 path now waits for trial tables, and normal reads batch exact-value
# checks. Rule and persona tests include custom edits, restore and interruption.
# Schema, encryption, backup format, transfer ownership and journal unchanged.
# +591 reviewed. SnapshotInstallPlan and IslandStories receive stage callbacks.
# Current-format native restore skips only identical groups. Legacy resource
# installation and recovery still write all fields. The journal, database commit
# marker, rollback path and ownership checks remain mandatory.
# +592 reviewed. Thread lifecycle updates require an active record. The
# relationship page uses the existing work fence and a single transaction.
# Filtering a daily snapshot for the current context is read-only. No changes
# to schema, import/export, restore, ownership, or connection handling.
# +594 reviewed against 90de355. Draft source metadata is committed or
# discarded with the owning generation. Export skips device-local subscription
# attempts. Restore keeps those rows and rejects imported attempts. See
# first_channel_generation_v594_test.dart and first_plan_storage_v594_test.dart.
# Schema 67, restore journal, transfer retirement and native ownership unchanged.
# +604 reviewed from +603. The additive island_keepsakes table joins an
# existing message, is written inside its fenced commit and travels through
# both ordered snapshot lists. Activation, generation, journal and transport
# authority are unchanged. Repeated imports and photo-only restore have tests.
# +605 reviewed thread mutation, retrieval and retirement only. No change to migration or restore.
# +606 reviewed unchanged completed pairs at job retention. No schema or restore edits.
# +607 Bound daily cares and transport-free presence reads, batch existing device overflow IDs. No schema or restore edits.
# +608 reviewed withdrawal, corrections, queries and transactional recall.
# Room art uses settings references to shared blobs. The island export optimization
# must preserve full originals shared with these references. Schema, transfer
# retirement, encrypted restore journal and device authority remain unchanged.
# +609 rechecks source-backed projections and excludes only unreferenced
# media from portable exports. Active references, pending media and local
# files remain protected. Transfer authority and restore protocol are unchanged.
# +610 reviewed: scoped task updates, bounded turn undo, fact change metadata
# and fenced job handoff only. Schema and transfer/restore authority unchanged.
# +612 R01–R03 reviewed from fc55fdb. Writer ownership, idle claim
# handoff, local media and installed-pack rollback, read-only model export,
# bounded archives, reminder mirroring and explicit offline takeover changed.
# The transport stays retired. Pin the new local decision paths as well.
# +613 R04 reviewed scoped notification commits, sanitized event copies
# and weather / model restore provenance. No change to Nearby retirement.
# +613 review: only this export's unclaimed ZIP and preparing reservation
# are cleared when native finish or media lease release fails.
# +614 reviewed four DB diff hunks: scoped inline replies snapshot the shared
# thinking setting at acceptance. Chat illustrations carry the original user id
# into admission and may omit only the extra album reference. No schema,
# restore, transfer ownership or Nearby changes.
# +614 R09 reviewed: gate image insertion, preserve draft provenance, and
# retire the old answer and derived data only on atomic replacement. Fence
# post-turn claims and settle the replacement form once. Restoring an old
# answer requires the same parked draft. No schema, transfer or restore edits.
# +614 R10 reviewed: typed first-channel rejection pauses failed jobs;
# scoped wake after first-channel correction respects brain ownership and
# the current user turn. No schema, archive or transfer edits.
# +615 R10.5 reviewed: retire the selected reply, its derived data and
# message-only media refs when reroll starts. Stop withdraws the user turn.
# Preserve +615 parked-draft revision checks and access-repair exclusions.
# No schema, snapshot, ownership transfer or Nearby changes.
# +615 R11 reviewed: evidence labels, independent relationship sources
# and scoped interaction undo use existing rows, settings and source links.
# No schema, transfer, archive or encryption changes.
# +615 R12: use the shared thinking setting when accepting a user turn.
# R12 also separates historical edits from new manual confirmations.
# Only existing fields change. No schema, snapshot or ownership changes.
# +617 R13 reviewed: preference selection, relationship assimilation,
# explicit retry for uncommitted post-turn work, scene ordering and diary
# projection. No schema, import/export, transfer or ownership changes.
# R14 updates thread delivery identity, source validation and wish reconciliation.
# R15 stores verified image observations before reply scheduling and pages the phone album.
# R16.6 reviewed: use the simulation clock for unfinished threads and repair
# only verified single-source exam timestamps. Schema, production clock,
# archive, transfer and restore authority are unchanged.
# R17 reviewed: two SELECTs in the historical web context now require a
# matching candidate URL and content digest. Refresh the existing appraisal
# reason alongside the page. No schema or transfer changes.
# R20 reviewed from 78cdb300. The selected event excerpt shares the guarded
# chat transaction and follows its bookmark in both ordered table lists.
# Existing bookmark rows and schema 67 remain readable without this optional
# receipt. Covered by island_share_quality_v595 and portable_snapshot_v04256.
# R23 reviewed from 394b5b82. Only the local legacy-rule check is now
# excluded from both export and import. Keep custom presets, repair missing
# defaults, and filter disabled device evidence. No ownership, transfer,
# encryption or schema-version changes. See r23_startup and r23_awareness.
# R27.1: derive a display-only album count from checked inventories and
# the existing preview index. No changes to ZIP data, file writes, restore
# confirmation, activation or ownership. See portable_snapshot_v04256_test.
# R28.5 reviewed against 1376d5f. Only chat thought lifecycle, proactive
# stale-reply guards and daily projections changed. No schema, encryption,
# archive, restore or ownership changes. See thought_closure_r285_test and
# thought_time_r285_test. Keep the complete database file pinned.
# R29.7 reviewed against d970966. Only read-side memory candidate
# filters and their import changed. No changes to the schema, ownership,
# snapshot, restore, export or encryption. See r297_valley_memory_test.
# R29.7 follow-up against a903672: recallExperienceSources only. Check
# each projected pair before adding it to chat evidence. No storage,
# transfer or restore changes. See r297_valley_memory_test.
# R29.7.11 reviewed against 8af10da. recentAutonomousBehaviors only
# projects the existing finished_at to match delivered shares. No schema,
# writes, archive, restore or ownership changes. See island_share_quality_v595_test.
# R29.7.14 reviewed against e821eeb. Perception periods and the latest
# reply's reversible expression state use existing settings/metadata. Only
# runtime guards, observation expiry, reply retirement and redacted diagnostics
# changed. No schema, export/import, transport or restore-owner edits. See
# r23_awareness, island_share_quality_v595 and moe_observation_source_v042104.
# R29.7.16 reviewed against 48a6c7c. The delivery transaction settles the
# selected action and verified web identity. Response timing, semantic claims
# and outbound checks use existing rows. No schema, transfer, restore or
# ownership edits. See proactive_source_fence_g3 and r14_feedback.
# R29.7.18 reviewed against e9baeef. Read the existing reason_tag in
# recentAutonomousBehaviors to distinguish game attempts from contact. No
# schema, write, backup or ownership changes. See proactive_selection_policy_v0403.
# R29.8.1 reviewed against ede0d0e7: only release the active local Valley
# service before the two non-simulation database imports. No archive, restore
# journal, nearby permissions, transfer ownership or schema changes.
# R29.8.2 reviewed against 317ed906: verify game contact spacing, local
# Valley grant and duplicate IDs in the existing proactive chat transaction.
# No new state, schema, migration, restore or transfer paths.
# R29.9.1 reviewed against d20149df: the only DB changes add a final
# Valley read check inside the existing reply transaction and repeat the
# cancellation check. See r2991_valley_read_guard_test.dart for rollback.
# No new schema, transfer, ownership, snapshot or restore paths.
# R29.9.5 reviewed against 460a6f67. The five added DB lines pass the
# active reply transaction to a final notebook source check, then check
# cancellation again. No schema, restore, migration or transfer changes.
# See r2995_valley_notebook_test.dart for rollback after a late deletion.
# R29.9.13.1 reviewed against 65b97a4. Store explicit original reads
# as unappraised visits. Exclude paid web consent from portable settings
# and preserve the device choice on restore. See web_user_turn_r299131_test.
# No schema, ownership, transfer protocol or activation changes.
# R30.2 reviewed against 9b4e9a9. Exclude thought references to declined
# memories, allow a test index and reuse the reply transaction callback
# for notebook and phone read validity. No schema, snapshot, migration,
# ownership or transfer changes. See r302_source_turn and r2995_valley_notebook.
PROTECTED = {'lib/core/database/app_database.dart': '7d6e7208e26c22364909e3c960db8242e665c03563ce409b9ef0c5c3996ed2a6', 'lib/core/sync/snapshot_service.dart': '90af99bfcda38c41ab110a19499f8ad90bff6c111a81ff69dfc53128704a388f', 'lib/core/sync/snapshot_restore_coordinator.dart': 'c96cc58d458de00a31319f1ae981e91d79203e3f4413503d1fe3b48675ff109a', 'lib/core/sync/snapshot_cache_janitor.dart': '43635dbca1f7828e5156b4fb5fe5faaed89801b1d35ff5c835fe130514fb5a3a', 'android/app/src/main/kotlin/com/aicompanion/localfirst/NativeEventStore.kt': '6cead2621c92ab42701dbe3e7081089e4a37648abb63fb2f96b1bad90f221002', 'android/app/src/main/kotlin/com/aicompanion/localfirst/ManualSnapshotCrypto.kt': '3497404b13f2c388a276545db6342d16a44d8c17e18e2318dabfb84248a5dc84', 'android/app/src/main/kotlin/com/aicompanion/localfirst/PortableCompanionState.kt': '0a70c9c0e1f214d4f111aadfcf39f4f403c0b5758c40923b0e5233bac4070eff'}
# +384 reviewed: additive QQ schema63 note source ranges and edit revision, with
# old-source token compatibility; no encryption/restore-journal/transfer-owner changes.
# QQ raw/note migration, cross-month cleanup and existing restore CI cover it.
PROTECTED['lib/core/fishbowl/island_keepsakes.dart'] = '943f5ee028632f2ea036966e39fcb0d06957ea7162ee1fdc652de6c8fbe362b2'
PROTECTED['lib/core/sync/device_takeover.dart'] = '503a8c5c8d0a59fa42c6506717a7530e253c9c531645b0f94d2ecbebb29fb0cd'
PROTECTED['lib/core/database/manual_transfer.dart'] = '1db72d439a00cf256dd98b16ae40ca76ae633396af3dd6a108d33baa6e32ca68'
# R16.7 review: v7 remains the default and sole takeover writer. Only a
# regular backup with verified preview substitutions uses v8. Pin both the
# coordinator and its external-original projection. The device registry,
# URI grants and deletion rights never become portable.
# R26.5.2 reviewed: exported counts are not persisted. Only verified album
# chat copies can become v8 previews. Existing v7/v9 thumbnail selection,
# schema, activation and device-only grants are unchanged.
PROTECTED['lib/core/storage/collected_chat_image.dart'] = 'a9e26638d77786f7883c1129ad91a9f4ad2c20e94ce39888dfcc155dc17c6390'
# Post-624 review: v8 may also substitute saved chat/web album originals
# under the +625 single device switch, with binding checks and verified copies.
# Other owners keep the original. Imports require no publish permission.
# v7, schema 67 and device takeover are unchanged. See portable_snapshot_v04256.
PROTECTED['lib/core/sync/generated_image_snapshot.dart'] = '125c2745b0f69e0a1d1bc7fa93f8a015127f0696f1516dab820aab5ec2725638'
# R26.5 reviewed: regular v9 bundles only, checked WAVs, per-take rollback.
# No takeover/authority changes. Older v7/v8 readers and restore journals
# retain their existing paths. Pin the new staging code as well.
PROTECTED['lib/core/sync/song_snapshot.dart'] = 'eb8891c97230fe8a786bef75923bae39858d112eb3de641dd8e5be9f854f7bc4'
PROTECTED['lib/core/storage/snapshot_song_install.dart'] = 'e956933c0777e5eadb4edc5a6b3ec18f783f4a39b65653fb8d1389936de9c327'
PROTECTED['lib/core/storage/snapshot_restore_journal.dart'] = '41ad354a9ff7e84722a5b84cc3cfe8c41524d7267ec8b58d98d759c46320fd61'
for path, digest in PROTECTED.items():
    assert hashlib.sha256((APP / path).read_bytes()).hexdigest() == digest, path
native = APP / 'android/app/src/main/kotlin/com/aicompanion/localfirst'
assert not (native / 'NearbyTransferManager.kt').exists()
for path in [native / 'SystemBridge.kt', APP / 'lib/core/platform/android_bridge.dart', APP / 'lib/features/transfer/transfer_page.dart']:
    text = path.read_text()
    for retired in ('startNearby', 'nearby_events', 'NearbyTransferManager', 'confirmNearbyTakeover'):
        assert retired not in text, (path, retired)
assert 'play-services-nearby' not in (APP / 'android/app/build.gradle.kts').read_text()
manifest = (APP / 'android/app/src/main/AndroidManifest.xml').read_text()
for permission in ('BLUETOOTH_SCAN', 'BLUETOOTH_CONNECT', 'BLUETOOTH_ADVERTISE', 'NEARBY_WIFI_DEVICES', 'ACCESS_FINE_LOCATION', 'ACCESS_COARSE_LOCATION'):
    assert 'android.permission.' + permission not in manifest
print('Nearby retired; +328 reminder commit guards reviewed; shared restore/ownership core preserved')
