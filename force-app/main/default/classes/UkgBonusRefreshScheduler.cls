/**
 * UkgBonusRefreshScheduler
 * * Refreshes the discretionary bonus hours once a day. Bonus totals don't need the hourly
 * cadence of the weekly dashboards. Runs at 7:47am every day, in the scheduling user's
 * time zone, which is off the :17 weekly refresh and off the top of the hour.
 * To turn on (Execute Anonymous):   UkgBonusRefreshScheduler.scheduleDefault();
 * To turn off:                      UkgBonusRefreshScheduler.unschedule();
 */
public with sharing class UkgBonusRefreshScheduler implements Schedulable {

    private static final String JOB_NAME = 'UKG Bonus Refresh Daily';
    private static final String CRON = '0 47 7 ? * *';

    public void execute(SchedulableContext sc) {
        // Callouts aren't allowed in Schedulable.execute, so hand off to the Queueable.
        UkgBonusService.enqueueRefresh();
    }

    public static void scheduleDefault() {
        unschedule();
        System.schedule(JOB_NAME, CRON, new UkgBonusRefreshScheduler());
    }

    public static void unschedule() {
        for (CronTrigger ct : [SELECT Id FROM CronTrigger WHERE CronJobDetail.Name = :JOB_NAME]) {
            System.abortJob(ct.Id);
        }
    }
}
