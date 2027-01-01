"""Require evidence of the Android recovery cases in this Gradle invocation."""
from pathlib import Path
import xml.etree.ElementTree as ET


# A green Gradle task alone is insufficient if a suite was filtered out.
ISOLATED = {
    'ValleyDecisionPolicyTest': {
        'foregroundTransitionsDoNotStealBackgroundWork',
        'backgroundReadyCannotStealAnExistingForegroundSession',
        'losingOrReplacingTheEndpointInvalidatesIdentityEvenIfTheRoleIsUnchanged',
        'onlyTheAgreedLeaseExtendsBothPeers',
        'delayedPulseCanRecoverButCannotBackdateOrReviveAnExpiredSession',
        'stageRequiresTheExactEndpointRequestAndKnownCode',
        'diagnosticFieldsAreAllowlistedAndRawIdsAreDropped',
    },
    'R21InferenceTest': {'cancellationClosesEveryAcquiredHandleOnce'},
    'VerifiedRuntimeConfigTest': {'autoAffinityMatchesVerifiedV084Contract'},
    'MemoryGalaxyFilesTest': {'acceptsOnlyNonemptyNamedSnapshotsInsideItsPrivateDirectory'},
    'R21PlaybackSessionTest': {'recordingYieldsOnlyTheActiveReading'},
    'BgeTokenizerTest': {'specialTokensAndControlCharactersMatchBert'},
    'OverlayGalleryImageWriterTest': {'duplicateSavesPublishDistinctCompleteOriginals'},
    'OverlayHistoricalProcessExitsTest': {'childOnlyRecordsPreserveRolesAndNeverConsumeTraces'},
}

REQUIRED = {
    **ISOLATED,
    'CalendarReminderAlarmTest': {
        'grantAndRevokeRearmUnchangedMirror',
        'permissionBroadcastRearmsWithoutRestartingRing',
        'longTitleSurvivesMirrorAndRuntime',
    },
    'CalendarReminderScheduleTest': {'localTimeSurvivesAutumnOffsetChange'},
    'BackupRestoreTraceTest': {'leaseDiagnosticsKeepOnlyLatestValidEventPerKindAndClearIndependently'},
    'OverlayServiceRecoveryTest': {
        'openingOrFailedHistoryCannotConsumeAnUnreadMessage',
        'returningToTheVisibleTailAcknowledgesOnlyItsMessage',
        'acceptingAnOlderInlineReplyLeavesTheNewBadge',
        'openingWithoutALocalSendDiscoversAndTracksTheForegroundJob',
        'uncertainSubmissionOrReconnectProbesOnceWithoutResending',
        'olderPageSurvivesStreamingAndCompletionUntilExplicitFollow',
        'aSlowOpeningPageCannotEraseTheConfirmationSnapshot',
        'shortOrDisjointTailMustNotInheritPriorConversation',
        'slowMediaWaitAndRecoveryDoNotImplyReadinessOrDestroyAnActiveWriter',
        'missingHandshakeAndFailedRecoveryAllowBoundedRestartButSlowLockDoesNot',
    },
    'CaicaiProfileIsolationTest': {
        'exportUsesConfirmedProfileWithoutPromotingAnUnrenderedPackage',
        'inactiveCaicaiPendingImportDoesNotBlockExportOrLoseRollback',
    },
    'PortableBackupZipVerifierTest': {'manifestLimitMatchesDartAndStillRejectsOneByteOver'},
    'OverlayNotificationReplyTest': {
        'visibleReceiptSeparatesTheBannerFromANewerUnreadBadge',
        'legacyUnreadWithoutOwnerRequiresTheOriginalReplyScope',
        'disabledOrRevokedOverlayUsesMainButTransientHidingKeepsRunningService',
        'fifthFailureSurvivesReopeningButDoesNotReenterTheAutomaticQueue',
        'stoppedServiceHandsOffOnceAndAStaleCallbackCannotRecreateTheRow',
        'completingOneReplyCannotEraseASecondDurableInputOrExposeItsTextToTheOverlay',
        'disabledRemoteInputIsDurableBeforeHandoffAndCannotAcknowledgeANewerBanner',
        'anOpenRemoteInputCannotBeRetargetedByARepostedMessage',
        'serviceAndQueuePreserveOriginalIdSourceScopeAndRetryCount',
        'staleOrIncompleteEntriesCannotBeRebasedOnTheCurrentChat',
        'permanentRejectionStopsRetriesAndBusyResponsesRemainRetryable',
    },
    'PrivacyFilterTest': {'notificationMetadataDoesNotPreserveCustomTextOrHashIgnoredMessages'},
}


def verify(directory: Path, suites=REQUIRED):
    for suite, required in suites.items():
        passed = set()
        for report in directory.glob(f'TEST-*.{suite}.xml'):
            for case in ET.parse(report).iter('testcase'):
                if any(case.find(tag) is not None for tag in ('skipped', 'failure', 'error')):
                    continue
                # Robolectric can suffix the method with its Android SDK level.
                passed.add(case.attrib['name'].split('[')[0].removesuffix('()'))
        missing = required - passed
        if missing:
            raise SystemExit(f'{suite} missing successful results: {sorted(missing)}')
        print(f'{suite} passed {len(passed)} methods, including {len(required)} recovery checks')


if __name__ == '__main__':
    import argparse
    parser = argparse.ArgumentParser()
    parser.add_argument('--isolated', action='store_true')
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[1]
    if args.isolated:
        verify(root / 'tools/voice_export_tests/build/test-results/testDebugUnitTest', ISOLATED)
    else:
        verify(root / 'build/app/test-results/testDebugUnitTest')
