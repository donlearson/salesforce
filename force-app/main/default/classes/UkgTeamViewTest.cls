/**
 * UkgTeamViewTest
 * Covers UkgBonusService, UkgBonusRefreshJob, UkgBonusRefreshScheduler and
 * UkgTeamViewController (including the rule that a non-director only ever sees their own team).
 */
@isTest
private class UkgTeamViewTest {

    private static final String PW2_PROFILE = 'Billable Recording Time - APL';
    private static final String HW2_PROFILE = '1099 Contractors and Hourly W-2s';

    // Serves the bonus report (125209627) as a flat CSV with the real header names.
    public class BonusReportMock implements HttpCalloutMock {
        public HttpResponse respond(HttpRequest req) {
            HttpResponse res = new HttpResponse();
            if (req.getEndpoint().contains('/login')) {
                res.setBody('{"token": "test_token"}');
                res.setStatusCode(200);
                return res;
            }
            res.setBody(reportCsv());
            res.setStatusCode(200);
            return res;
        }
    }

    public class ErrorMock implements HttpCalloutMock {
        public HttpResponse respond(HttpRequest req) {
            HttpResponse res = new HttpResponse();
            if (req.getEndpoint().contains('/login')) {
                res.setBody('{"token": "test_token"}');
                res.setStatusCode(200);
            } else {
                res.setStatusCode(503);
                res.setBody('Service Unavailable');
            }
            return res;
        }
    }

    private static String reportCsv() {
        return 'Employee Name,Employee Id,Timesheet Profile,Date Terminated,Total Work Hours,Direct Manager / TL / SCM Name,Direct Manager / TL / SCM Employee Id, Activity Codes\n' +
            '"Smith, Jane",ZZTV-001,' + PW2_PROFILE + ',,1000.50,"Boss, A (9)",9,110 - Project Meeting/Admin\n' +
            '"Smith, Jane",ZZTV-001,' + PW2_PROFILE + ',,500.25,"Boss, A (9)",9,217 - Strategic Projects\n' +
            '"Smith, Jane",ZZTV-001,' + PW2_PROFILE + ',,40.00,"Boss, A (9)",9,405 - All Purpose Leave\n' +
            '"Smith, Jane",ZZTV-001,' + PW2_PROFILE + ',,15.00,"Boss, A (9)",9,177-15 - 15 Hour On-Call Unit\n' +
            'Ray Gone,ZZTV-002,' + PW2_PROFILE + ',06/15/2026,200.00,"Boss, A (9)",9,160 - Maintenance\n' +
            'Contractor Con,ZZTV-003,' + HW2_PROFILE + ',,300.00,"Boss, A (9)",9,160 - Maintenance';
    }

    // ---------------------------------------------------------------------
    // Period math and report parsing
    // ---------------------------------------------------------------------

    @isTest
    static void testPeriodMath() {
        System.assertEquals(Date.newInstance(2025, 12, 1), UkgBonusService.periodStartFor(Date.newInstance(2026, 11, 23)), 'November is still in the period that started the previous December');
        System.assertEquals(Date.newInstance(2025, 12, 1), UkgBonusService.periodStartFor(Date.newInstance(2025, 12, 1)), 'December 1 starts a new period');
        System.assertEquals(Date.newInstance(2026, 12, 1), UkgBonusService.periodStartFor(Date.newInstance(2026, 12, 1)), 'December 1 of the next year starts the next period');
        System.assertEquals(Date.newInstance(2026, 11, 30), UkgBonusService.periodEndFor(Date.newInstance(2025, 12, 1)));
        System.assertEquals('BONUS_2025-12', UkgBonusService.datasetKey(Date.newInstance(2025, 12, 1)));
    }

    @isTest
    static void testParseReportSumsPerEmployeeAndSkipsExcludedCodes() {
        List<UkgBonusService.BonusEmployee> employees = UkgBonusService.parseReport(reportCsv());
        Map<String, UkgBonusService.BonusEmployee> byId = new Map<String, UkgBonusService.BonusEmployee>();
        for (UkgBonusService.BonusEmployee e : employees) {
            byId.put(e.employeeId, e);
        }

        System.assertEquals(3, byId.size(), 'Expected one entry per employee');
        System.assertEquals(1500.75, byId.get('ZZTV-001').hours, 'Expected billable + 217 only: APL (405) and on-call units (177-) must not count');
        System.assertEquals('Smith, Jane', byId.get('ZZTV-001').name, 'Expected a comma inside a quoted name to stay in the name');
        System.assertEquals(null, byId.get('ZZTV-001').terminationDate);
        System.assertEquals('2026-06-15', byId.get('ZZTV-002').terminationDate, 'Expected the UKG date to be stored as ISO');
        System.assertEquals(HW2_PROFILE, byId.get('ZZTV-003').profile);
    }

    @isTest
    static void testParseReportRequiresKeyColumns() {
        try {
            UkgBonusService.parseReport('Employee Name,Something Else\nA,B');
            System.assert(false, 'Expected an exception for a report without Employee Id / Total Work Hours');
        } catch (UkgBonusService.BonusException e) {
            System.assert(e.getMessage().contains('employee id'), 'Expected the missing column to be named');
        }
    }

    // ---------------------------------------------------------------------
    // Refresh job, scheduler
    // ---------------------------------------------------------------------

    @isTest
    static void testRefreshJobStoresPeriodAndReadsBack() {
        Date start = UkgBonusService.periodStartFor(Date.today());
        Test.setMock(HttpCalloutMock.class, new BonusReportMock());
        Test.startTest();
        System.enqueueJob(new UkgBonusRefreshJob(new List<String>{ String.valueOf(start) }));
        Test.stopTest();

        UkgBonusService.PeriodResult result = UkgBonusService.readPeriod(start);
        System.assertEquals(UkgSnapshotService.STATUS_SUCCESS, result.status);
        System.assertNotEquals(null, result.refreshedAt);
        System.assertEquals(3, result.employees.size(), 'Expected all three employees to round-trip');
    }

    @isTest
    static void testRefreshJobFailureIsRecorded() {
        Date start = UkgBonusService.periodStartFor(Date.today());
        Test.setMock(HttpCalloutMock.class, new ErrorMock());
        Test.startTest();
        System.enqueueJob(new UkgBonusRefreshJob(new List<String>{ String.valueOf(start) }));
        Test.stopTest();

        UkgBonusService.PeriodResult result = UkgBonusService.readPeriod(start);
        System.assertEquals(UkgSnapshotService.STATUS_ERROR, result.status);
        System.assert(String.isNotBlank(result.lastError), 'Expected the failure to be recorded');
    }

    @isTest
    static void testPeriodsToRefresh() {
        Date today = Date.newInstance(2026, 11, 23);
        List<Date> periods = UkgBonusService.periodsToRefresh(today);
        System.assertEquals(2, periods.size(), 'Expected the previous period to be captured when nothing is stored for it');
        System.assertEquals(Date.newInstance(2025, 12, 1), periods[0]);
        System.assertEquals(Date.newInstance(2024, 12, 1), periods[1]);

        UkgSnapshotService.writeSnapshot(UkgBonusService.datasetKey(Date.newInstance(2024, 12, 1)), '{"employees":[]}');
        System.assertEquals(1, UkgBonusService.periodsToRefresh(today).size(), 'Expected only the current period once the previous one is stored');

        // Just after rollover the period that ended is re-pulled even though it is stored,
        // so late corrections land - and left alone once the window has passed.
        UkgSnapshotService.writeSnapshot(UkgBonusService.datasetKey(Date.newInstance(2025, 12, 1)), '{"employees":[]}');
        System.assertEquals(2, UkgBonusService.periodsToRefresh(Date.newInstance(2026, 12, 5)).size());
        System.assertEquals(1, UkgBonusService.periodsToRefresh(Date.newInstance(2026, 12, 20)).size());
    }

    @isTest
    static void testBonusSchedulerSchedulesAndUnschedules() {
        Test.startTest();
        UkgBonusRefreshScheduler.scheduleDefault();
        UkgBonusRefreshScheduler.scheduleDefault(); // idempotent
        System.assertEquals(1, [SELECT COUNT() FROM CronTrigger WHERE CronJobDetail.Name = 'UKG Bonus Refresh Daily']);
        UkgBonusRefreshScheduler.unschedule();
        System.assertEquals(0, [SELECT COUNT() FROM CronTrigger WHERE CronJobDetail.Name = 'UKG Bonus Refresh Daily']);
        Test.stopTest();
    }

    @isTest
    static void testSchedulerExecuteQueuesRefresh() {
        Test.setMock(HttpCalloutMock.class, new BonusReportMock());
        Test.startTest();
        new UkgBonusRefreshScheduler().execute(null);
        Test.stopTest();
        System.assertEquals(UkgSnapshotService.STATUS_SUCCESS, UkgBonusService.readPeriod(UkgBonusService.periodStartFor(Date.today())).status);
    }

    // ---------------------------------------------------------------------
    // Team view scoping
    // ---------------------------------------------------------------------

    private static User createUser(String key) {
        User u = new User(
            FirstName = 'Team',
            LastName = 'Lead' + key,
            Email = 'teamview' + key + '@example.com',
            Username = 'UkgTeamViewTest' + key + '@example.com',
            Alias = 'tv' + key,
            EmailEncodingKey = 'UTF-8',
            LanguageLocaleKey = 'en_US',
            LocaleSidKey = 'en_US',
            TimeZoneSidKey = 'America/Los_Angeles',
            ProfileId = [SELECT Id FROM Profile WHERE Name = 'Team Lead' LIMIT 1].Id,
            IsActive = true
        );
        System.runAs(new User(Id = UserInfo.getUserId())) {
            insert u;
        }
        return u;
    }

    private static User makeDirector(String key) {
        User u = createUser(key);
        PermissionSet ps = [SELECT Id FROM PermissionSet WHERE Name = 'Consulting_Dashboard_Directors' LIMIT 1];
        System.runAs(new User(Id = UserInfo.getUserId())) {
            insert new PermissionSetAssignment(AssigneeId = u.Id, PermissionSetId = ps.Id);
        }
        return u;
    }

    private static Contact createContact(Account acct, String last, String employeeId, Id teamLeadId, String title) {
        Contact c = new Contact(
            FirstName = 'Test',
            LastName = last,
            AccountId = acct.Id,
            UKG_Employee_ID__c = employeeId,
            Team_Lead__c = teamLeadId,
            HPG_Title__c = title
        );
        insert c;
        return c;
    }

    // Stores weekly billable + bench snapshots covering the given contacts, plus a bonus
    // snapshot for the current period.
    private static void storeSnapshots(Map<String, Contact> contactsByEmployeeId) {
        List<Object> pw2 = new List<Object>();
        List<Object> hw2 = new List<Object>();
        List<Object> bench = new List<Object>();
        List<UkgBonusService.BonusEmployee> bonus = new List<UkgBonusService.BonusEmployee>();

        for (String employeeId : contactsByEmployeeId.keySet()) {
            Contact c = contactsByEmployeeId.get(employeeId);
            Boolean isHw2 = employeeId == 'ZZTV-HW2';
            Map<String, Object> row = new Map<String, Object>{
                'userName' => c.LastName, 'contactId' => String.valueOf(c.Id), 'w1Hours' => 30.0
            };
            (isHw2 ? hw2 : pw2).add(row);
            bench.add(new Map<String, Object>{ 'userName' => c.LastName, 'contactId' => String.valueOf(c.Id), 'w1Hours' => 2.0 });

            UkgBonusService.BonusEmployee e = new UkgBonusService.BonusEmployee();
            e.employeeId = employeeId;
            e.name = c.LastName;
            e.profile = isHw2 ? HW2_PROFILE : PW2_PROFILE;
            e.hours = 1000;
            bonus.add(e);
        }
        // A person in the company data who isn't on any of these teams.
        pw2.add(new Map<String, Object>{ 'userName' => 'Stranger', 'contactId' => '003000000000000AAA', 'w1Hours' => 40.0 });

        UkgSnapshotService.writeSnapshot(UkgSnapshotService.DS_BILLABLE_WEEKLY, JSON.serialize(new Map<String, Object>{
            'weekEndDates' => new List<String>{ '2026-11-14', '2026-11-07', '2026-10-31', '2026-10-24', '2026-10-17' },
            'pw2Summaries' => pw2,
            'hw2Summaries' => hw2
        }));
        UkgSnapshotService.writeSnapshot(UkgSnapshotService.DS_BENCH_WEEKLY, JSON.serialize(new Map<String, Object>{
            'weekEndDates' => new List<String>{ '2026-11-14', '2026-11-07', '2026-10-31', '2026-10-24', '2026-10-17' },
            'summaries' => bench
        }));
        UkgSnapshotService.writeSnapshot(
            UkgBonusService.datasetKey(UkgBonusService.periodStartFor(Date.today())),
            JSON.serialize(new Map<String, Object>{ 'employees' => bonus })
        );
    }

    @isTest
    static void testNonDirectorOnlySeesOwnTeam() {
        User leadA = createUser('A');
        User leadB = createUser('B');
        Account acct = new Account(Name = 'Team View Test');
        insert acct;

        Contact scmA = createContact(acct, 'ScmA' + leadA.LastName, 'ZZTV-SCM', null, 'Senior Consulting Manager');
        scmA.FirstName = leadA.FirstName;
        scmA.LastName = leadA.LastName;
        update scmA;
        Contact a1 = createContact(acct, 'AssocA1', 'ZZTV-A1', leadA.Id, 'Senior Consultant');
        Contact b1 = createContact(acct, 'AssocB1', 'ZZTV-B1', leadB.Id, 'Senior Consultant');

        storeSnapshots(new Map<String, Contact>{ 'ZZTV-SCM' => scmA, 'ZZTV-A1' => a1, 'ZZTV-B1' => b1 });

        UkgTeamViewController.TeamViewData data;
        System.runAs(leadA) {
            // Asks for all teams and for B's team - must still get only A's.
            data = UkgTeamViewController.getTeamView(UkgTeamViewController.SEL_ALL, UkgTeamViewController.PERIOD_CURRENT);
            System.assertEquals(String.valueOf(leadA.Id), data.selection, 'Expected the selection to be forced to the caller');
            UkgTeamViewController.TeamViewData asB = UkgTeamViewController.getTeamView(String.valueOf(leadB.Id), UkgTeamViewController.PERIOD_CURRENT);
            System.assertEquals(String.valueOf(leadA.Id), asB.selection);
        }

        System.assertEquals(false, data.isDirector);
        Set<Id> memberIds = new Set<Id>();
        for (UkgTeamViewController.Member m : data.members) {
            memberIds.add(m.contactId);
        }
        System.assertEquals(new Set<Id>{ scmA.Id, a1.Id }, memberIds, 'Expected the team lead\'s own contact and their associate only');
        System.assert(data.billableJson.contains(String.valueOf(a1.Id)), 'Expected A\'s associate in the billable data');
        System.assert(!data.billableJson.contains(String.valueOf(b1.Id)), 'B\'s associate must not appear in the billable data');
        System.assert(!data.billableJson.contains('Stranger'), 'Anyone outside the team must not appear');
        System.assert(!data.benchJson.contains(String.valueOf(b1.Id)), 'B\'s associate must not appear in the bench data');

        // Bonus: only A's people, each with the right goal.
        Map<Id, UkgTeamViewController.BonusRow> bonus = new Map<Id, UkgTeamViewController.BonusRow>();
        for (UkgTeamViewController.BonusRow r : data.bonus.rows) {
            bonus.put(r.contactId, r);
        }
        System.assertEquals(2, bonus.size());
        System.assertEquals(UkgTeamViewController.GOAL_SCM, bonus.get(scmA.Id).goal, 'Expected the SCM goal for a Senior Consulting Manager');
        System.assertEquals(UkgTeamViewController.GOAL_PW2, bonus.get(a1.Id).goal, 'Expected the PW2 goal for everyone else');
        System.assertEquals(1000, bonus.get(a1.Id).hours);

        // The company figure is not limited to the team: 3 team/other PW2 rows + the stranger.
        System.assertEquals(4, data.companyPw2Headcount, 'Expected company headcount to include everyone in PW2');
    }

    @isTest
    static void testLastCommunicationIsFromTheAssociatesOwnScm() {
        User leadA = createUser('CA');
        User leadB = createUser('CB');
        Account acct = new Account(Name = 'Team View Test');
        insert acct;

        Contact scm = createContact(acct, 'ScmA' + leadA.LastName, 'ZZTV-CSCM', leadB.Id, 'Senior Consulting Manager');
        scm.FirstName = leadA.FirstName;
        scm.LastName = leadA.LastName;
        update scm;
        Contact a1 = createContact(acct, 'AssocCA1', 'ZZTV-CA1', leadA.Id, 'Senior Consultant');
        Contact a2 = createContact(acct, 'AssocCA2', 'ZZTV-CA2', leadA.Id, 'Senior Consultant');
        Contact exec = createContact(acct, 'ExecCA', 'ZZTV-CEXEC', leadA.Id, 'Director, Consulting Services');

        Id recordTypeId = [SELECT Id FROM RecordType WHERE SObjectType = 'Task' AND DeveloperName = 'Associate_Communication' LIMIT 1].Id;
        Date today = Date.today();
        insert new List<Task>{
            // a1: the SCM reached out 20 days ago and again 12 days ago; someone else 3 days ago
            new Task(Subject = 'Check-in', WhoId = a1.Id, OwnerId = leadA.Id, RecordTypeId = recordTypeId, ActivityDate = today.addDays(-20)),
            // logged without the Associate Communication record type - still counts
            new Task(Subject = 'Check-in', WhoId = a1.Id, OwnerId = leadA.Id, ActivityDate = today.addDays(-12)),
            new Task(Subject = 'Not the SCM', WhoId = a1.Id, OwnerId = leadB.Id, RecordTypeId = recordTypeId, ActivityDate = today.addDays(-3)),
            // a2: only someone else has logged anything
            new Task(Subject = 'Not the SCM', WhoId = a2.Id, OwnerId = leadB.Id, RecordTypeId = recordTypeId, ActivityDate = today.addDays(-2)),
            new Task(Subject = 'Exec check-in', WhoId = exec.Id, OwnerId = leadA.Id, ActivityDate = today.addDays(-1)),
            // the SCM's own manager logged one for the SCM - not measured
            new Task(Subject = 'Manager check-in', WhoId = scm.Id, OwnerId = leadB.Id, RecordTypeId = recordTypeId, ActivityDate = today.addDays(-1))
        };

        storeSnapshots(new Map<String, Contact>{ 'ZZTV-CSCM' => scm, 'ZZTV-CA1' => a1, 'ZZTV-CA2' => a2, 'ZZTV-CEXEC' => exec });

        UkgTeamViewController.TeamViewData data;
        System.runAs(leadA) {
            data = UkgTeamViewController.getTeamView(UkgTeamViewController.SEL_ALL, UkgTeamViewController.PERIOD_CURRENT);
        }
        Map<Id, UkgTeamViewController.Member> members = new Map<Id, UkgTeamViewController.Member>();
        for (UkgTeamViewController.Member m : data.members) {
            members.put(m.contactId, m);
        }
        System.assertEquals(today.addDays(-12), members.get(a1.Id).lastCommunication, 'Expected the most recent task owned by the associate\'s own SCM');
        System.assertEquals(null, members.get(a2.Id).lastCommunication, 'Someone else\'s task must not count');
        System.assertEquals(null, members.get(scm.Id).lastCommunication, 'An SCM is not measured on communication');
        System.assertEquals(null, members.get(exec.Id).lastCommunication, 'Leadership is not measured on communication');
        System.assertEquals(true, members.get(exec.Id).commNotTracked);
        System.assertEquals(false, members.get(a1.Id).commNotTracked);
    }

    @isTest
    static void testConsultingDirectorHasScmGoal() {
        User lead = createUser('G');
        Account acct = new Account(Name = 'Team View Test');
        insert acct;
        Contact director = createContact(acct, 'Director', 'ZZTV-DIR', lead.Id, 'Director, Consulting Services');
        Contact assoc = createContact(acct, 'Assoc', 'ZZTV-ASC', lead.Id, 'Senior Consultant');
        storeSnapshots(new Map<String, Contact>{ 'ZZTV-DIR' => director, 'ZZTV-ASC' => assoc });

        UkgTeamViewController.TeamViewData data;
        System.runAs(lead) {
            data = UkgTeamViewController.getTeamView(UkgTeamViewController.SEL_ALL, UkgTeamViewController.PERIOD_CURRENT);
        }
        Map<Id, UkgTeamViewController.BonusRow> bonus = new Map<Id, UkgTeamViewController.BonusRow>();
        for (UkgTeamViewController.BonusRow r : data.bonus.rows) {
            bonus.put(r.contactId, r);
        }
        System.assertEquals(UkgTeamViewController.GOAL_SCM, bonus.get(director.Id).goal, 'Expected the Consulting Director to have the 1,800 goal');
        System.assertEquals(UkgTeamViewController.GOAL_PW2, bonus.get(assoc.Id).goal);
    }

    @isTest
    static void testTerminatedAssociatesAreLeftOffBonusView() {
        User lead = createUser('T');
        Account acct = new Account(Name = 'Team View Test');
        insert acct;

        Contact active = createContact(acct, 'Active', 'ZZTV-ACT', lead.Id, 'Senior Consultant');
        Contact gone = createContact(acct, 'Gone', 'ZZTV-GONE', lead.Id, 'Senior Consultant');
        Contact leaving = createContact(acct, 'Leaving', 'ZZTV-LEAVE', lead.Id, 'Senior Consultant');
        gone.Separation_Date__c = Date.today().addDays(-10);
        leaving.Separation_Date__c = Date.today().addDays(14);
        update new List<Contact>{ gone, leaving };

        storeSnapshots(new Map<String, Contact>{ 'ZZTV-ACT' => active, 'ZZTV-GONE' => gone, 'ZZTV-LEAVE' => leaving });

        UkgTeamViewController.TeamViewData data;
        System.runAs(lead) {
            data = UkgTeamViewController.getTeamView(UkgTeamViewController.SEL_ALL, UkgTeamViewController.PERIOD_CURRENT);
        }
        Set<Id> shown = new Set<Id>();
        for (UkgTeamViewController.BonusRow r : data.bonus.rows) {
            shown.add(r.contactId);
        }
        System.assertEquals(new Set<Id>{ active.Id, leaving.Id }, shown,
            'Expected the associate who already separated to be left off, and one with a future separation date to stay');
    }

    @isTest
    static void testDirectorSeesAllTeamsAndCanPickOne() {
        User leadA = createUser('A');
        User leadB = createUser('B');
        User director = makeDirector('D');
        Account acct = new Account(Name = 'Team View Test');
        insert acct;
        Contact a1 = createContact(acct, 'AssocA1', 'ZZTV-A1', leadA.Id, 'Senior Consultant');
        Contact b1 = createContact(acct, 'AssocB1', 'ZZTV-B1', leadB.Id, 'Senior Consultant');
        Contact hw = createContact(acct, 'Contractor', 'ZZTV-HW2', leadB.Id, 'Consultant');
        storeSnapshots(new Map<String, Contact>{ 'ZZTV-A1' => a1, 'ZZTV-B1' => b1, 'ZZTV-HW2' => hw });

        UkgTeamViewController.TeamViewContext ctx;
        UkgTeamViewController.TeamViewData all;
        UkgTeamViewController.TeamViewData onlyB;
        UkgTeamViewController.TeamViewData previous;
        System.runAs(director) {
            ctx = UkgTeamViewController.getTeamContext();
            all = UkgTeamViewController.getTeamView(UkgTeamViewController.SEL_ALL, UkgTeamViewController.PERIOD_CURRENT);
            onlyB = UkgTeamViewController.getTeamView(String.valueOf(leadB.Id), UkgTeamViewController.PERIOD_CURRENT);
            previous = UkgTeamViewController.getTeamView(UkgTeamViewController.SEL_ALL, UkgTeamViewController.PERIOD_PREVIOUS);
        }

        System.assertEquals(true, ctx.isDirector);
        System.assertEquals(UkgTeamViewController.SEL_ALL, ctx.defaultSelection);
        System.assertEquals('All teams', ctx.options[0].label, 'Expected "All teams" first in the director\'s picker');

        System.assertEquals(3, all.members.size(), 'Expected every team for "All teams"');
        System.assertEquals(2, onlyB.members.size(), 'Expected only B\'s team when B is picked');
        System.assertEquals(2, all.bonus.rows.size(), 'Expected the 1099 contractor to be left off the bonus view (PW2 only)');
        System.assertEquals(UkgSnapshotService.STATUS_MISSING, previous.bonus.status, 'Expected nothing stored for the previous period');
        System.assertEquals(0, previous.bonus.rows.size());
        System.assertEquals(UkgBonusService.periodStartFor(Date.today()).addYears(-1), previous.bonus.periodStart);
    }

    @isTest
    static void testNonDirectorContextHasOnlyOwnTeam() {
        User lead = createUser('A');
        UkgTeamViewController.TeamViewContext ctx;
        System.runAs(lead) {
            ctx = UkgTeamViewController.getTeamContext();
        }
        System.assertEquals(false, ctx.isDirector);
        System.assertEquals(1, ctx.options.size());
        System.assertEquals(String.valueOf(lead.Id), ctx.options[0].value);
    }

    @isTest
    static void testBadSelectionIsRejectedForDirector() {
        User director = makeDirector('D');
        System.runAs(director) {
            try {
                UkgTeamViewController.getTeamView('not-an-id', UkgTeamViewController.PERIOD_CURRENT);
                System.assert(false, 'Expected a bad selection to be rejected');
            } catch (AuraHandledException e) {
                System.assert(true);
            }
        }
    }

    @isTest
    static void testRequestRefreshStarts() {
        Test.setMock(HttpCalloutMock.class, new BonusReportMock());
        Test.startTest();
        UkgTeamViewController.RefreshResult result = UkgTeamViewController.requestRefresh();
        Test.stopTest();
        System.assertEquals(true, result.started, 'Expected a refresh to start: ' + result.message);
    }
}
