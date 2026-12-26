"""Require evidence of the Android recovery cases in this Gradle invocation."""
from pathlib import Path
import xml.etree.ElementTree as ET


REQUIRED = {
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


def verify(directory: Path):
    for suite, required in REQUIRED.items():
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
    verify(Path(__file__).resolve().parents[1] / 'build/app/test-results/testDebugUnitTest')
