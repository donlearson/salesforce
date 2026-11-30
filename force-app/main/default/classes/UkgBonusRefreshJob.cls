/**
 * UkgBonusRefreshJob
 * * Refreshes one bonus period per job, then chains itself for the next (same pattern as
 * UkgSnapshotRefreshJob: one UKG report call per transaction, one failure doesn't stop
 * the rest). Periods are passed as ISO start dates, e.g. '2025-12-01'.
 */
public without sharing class UkgBonusRefreshJob implements Queueable, Database.AllowsCallouts {

    private List<String> remaining;

    public UkgBonusRefreshJob(List<String> periodStarts) {
        this.remaining = periodStarts;
    }

    public void execute(QueueableContext context) {
        if (remaining == null || remaining.isEmpty()) {
            return;
        }
        Date periodStart = Date.valueOf(remaining[0]);
        List<String> rest = remaining.clone();
        rest.remove(0);

        String key = UkgBonusService.datasetKey(periodStart);
        try {
            String payload = UkgBonusService.fetchPayload(periodStart);
            UkgSnapshotService.writeSnapshot(key, payload);
        } catch (Exception e) {
            System.debug('UKG bonus refresh failed for ' + key + ': ' + e.getTypeName() + ' - ' + e.getMessage() + ' ' + e.getStackTraceString());
            UkgSnapshotService.writeFailure(key, e.getTypeName() + ': ' + e.getMessage());
        }

        // Queueable chaining isn't allowed in tests.
        if (!rest.isEmpty() && !Test.isRunningTest()) {
            System.enqueueJob(new UkgBonusRefreshJob(rest));
        }
    }
}
