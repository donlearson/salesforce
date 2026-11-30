/**
 * UkgTeamViewController
 * * Backs the ukgTeamView LWC: a per-team view of the last 5 weeks (billable + bench) and
 * discretionary bonus hours. Everything is served from stored snapshots - no UKG calls.
 *
 * Access is enforced here, not in the browser. A user holding the View_All_Consulting_Teams
 * custom permission (directors / SVP) may view any team; everyone else is always scoped to
 * their own team (Contacts whose Team_Lead__c is the running user, plus their own SCM
 * Contact), whatever selection the page sends.
 *
 * Runs without sharing because Contact visibility for team leads varies; the scoping
 * above is the security boundary.
 */
public without sharing class UkgTeamViewController {

    public static final String SEL_ALL = 'ALL';
    public static final String PERIOD_CURRENT = 'CURRENT';
    public static final String PERIOD_PREVIOUS = 'PREVIOUS';
    public static final Decimal GOAL_PW2 = 1900;
    public static final Decimal GOAL_SCM = 1800;
    // The Consulting Director has the same 1,800-hour goal as the Senior Consulting Managers.
    private static final String TITLE_CONSULTING_DIRECTOR = 'Director, Consulting Services';

    private static final Set<String> SCM_TITLES = new Set<String>{
        'Senior Consulting Manager',
        'Senior Team Lead, Consulting Services'
    };

    // Leadership isn't measured on communication (nobody logs check-ins to them), the same as
    // the SCMs themselves.
    private static final Set<String> LEADERSHIP_TITLES = new Set<String>{
        'Sr. Vice President, Consulting Services',
        'Director, Consulting Services',
        'Application Services Director and CTO'
    };

    // ---------------------------------------------------------------------
    // Wrapper types
    // ---------------------------------------------------------------------

    public class TeamOption {
        @AuraEnabled public String label;
        @AuraEnabled public String value;
        public TeamOption(String label, String value) {
            this.label = label;
            this.value = value;
        }
    }

    public class TeamViewContext {
        @AuraEnabled public Boolean isDirector;
        @AuraEnabled public String defaultSelection;
        @AuraEnabled public List<TeamOption> options;
    }

    public class Member {
        @AuraEnabled public Id contactId;
        @AuraEnabled public String name;
        @AuraEnabled public String title;
        @AuraEnabled public String employeeId;
        @AuraEnabled public String teamLeadName;
        @AuraEnabled public Boolean isScm;
        @AuraEnabled public Boolean commNotTracked; // SCMs and leadership: no last-communication value
        @AuraEnabled public Date lastCommunication;
    }

    public class BonusRow {
        @AuraEnabled public Id contactId;
        @AuraEnabled public String name;
        @AuraEnabled public String title;
        @AuraEnabled public String teamLeadName;
        @AuraEnabled public Boolean isScm;
        @AuraEnabled public Decimal hours;
        @AuraEnabled public Decimal goal;
        @AuraEnabled public String terminationDate;
    }

    public class BonusView {
        @AuraEnabled public Date periodStart;
        @AuraEnabled public Date periodEnd;
        @AuraEnabled public String status;
        @AuraEnabled public Datetime refreshedAt;
        @AuraEnabled public String lastError;
        @AuraEnabled public List<BonusRow> rows = new List<BonusRow>();
    }

    public class TeamViewData {
        @AuraEnabled public Boolean isDirector;
        @AuraEnabled public String selection;
        @AuraEnabled public List<Member> members = new List<Member>();
        @AuraEnabled public String billableJson;
        @AuraEnabled public String benchJson;
        @AuraEnabled public Datetime dataAsOf;
        @AuraEnabled public List<String> failedDatasets = new List<String>();
        @AuraEnabled public Integer companyPw2Headcount = 0;
        @AuraEnabled public Decimal companyPw2LastWeekHours = 0;
        @AuraEnabled public BonusView bonus;
        @AuraEnabled public Boolean refreshInFlight;
    }

    public class RefreshResult {
        @AuraEnabled public Boolean started;
        @AuraEnabled public String message;
        public RefreshResult(Boolean started, String message) {
            this.started = started;
            this.message = message;
        }
    }

    // ---------------------------------------------------------------------
    // Context (who am I, which teams can I pick)
    // ---------------------------------------------------------------------

    @AuraEnabled
    public static TeamViewContext getTeamContext() {
        TeamViewContext ctx = new TeamViewContext();
        ctx.isDirector = isDirector();
        ctx.options = new List<TeamOption>();

        if (ctx.isDirector) {
            ctx.options.add(new TeamOption('All teams', SEL_ALL));
            // Same picker the Communication tab uses: SCM roster first, then each team lead.
            for (ConsultingDashboardController.TeamLeadOption o : ConsultingDashboardController.getDashboardContext().teamLeadOptions) {
                ctx.options.add(new TeamOption(o.label, o.value));
            }
            ctx.defaultSelection = SEL_ALL;
        } else {
            ctx.options.add(new TeamOption('My team', String.valueOf(UserInfo.getUserId())));
            ctx.defaultSelection = String.valueOf(UserInfo.getUserId());
        }
        return ctx;
    }

    private static Boolean isDirector() {
        return FeatureManagement.checkPermission('View_All_Consulting_Teams');
    }

    // ---------------------------------------------------------------------
    // Team data
    // ---------------------------------------------------------------------

    @AuraEnabled
    public static TeamViewData getTeamView(String selection, String period) {
        TeamViewData data = new TeamViewData();
        data.isDirector = isDirector();
        // A non-director can only ever see their own team.
        data.selection = data.isDirector && String.isNotBlank(selection) ? selection : String.valueOf(UserInfo.getUserId());

        List<Contact> scope = scopeContacts(data.selection);
        Map<String, Contact> contactsById = new Map<String, Contact>();
        Map<String, Contact> contactsByEmployeeId = new Map<String, Contact>();
        for (Contact c : scope) {
            contactsById.put(String.valueOf(c.Id), c);
            contactsByEmployeeId.put(c.UKG_Employee_ID__c, c);
        }
        Set<String> scopeIds = contactsById.keySet();
        Set<String> foundIds = new Set<String>();

        Map<String, UkgSnapshotService.DatasetResult> snaps = UkgSnapshotService.readAll();
        UkgSnapshotService.DatasetResult billable = snaps.get(UkgSnapshotService.DS_BILLABLE_WEEKLY);
        UkgSnapshotService.DatasetResult bench = snaps.get(UkgSnapshotService.DS_BENCH_WEEKLY);

        data.billableJson = filterPayload(billable.payload, scopeIds, foundIds);
        data.benchJson = filterPayload(bench.payload, scopeIds, foundIds);
        computeCompanyTotals(billable.payload, data);

        for (UkgSnapshotService.DatasetResult r : new List<UkgSnapshotService.DatasetResult>{ billable, bench }) {
            if (r.status == UkgSnapshotService.STATUS_ERROR) {
                data.failedDatasets.add(r == billable ? 'billable hours' : 'bench time');
            }
            if (r.refreshedAt != null && (data.dataAsOf == null || r.refreshedAt < data.dataAsOf)) {
                data.dataAsOf = r.refreshedAt;
            }
        }

        data.bonus = buildBonus(period, contactsByEmployeeId, foundIds);

        data.members = buildMembers(contactsById, foundIds);
        data.refreshInFlight = UkgSnapshotService.isRefreshInFlight() || UkgBonusService.isRefreshInFlight();
        return data;
    }

    // Contacts the caller is allowed to see for this selection.
    private static List<Contact> scopeContacts(String selection) {
        if (selection == SEL_ALL) {
            return [
                SELECT Id, Name, HPG_Title__c, UKG_Employee_ID__c, Separation_Date__c, Team_Lead__c, Team_Lead__r.Name
                FROM Contact
                WHERE UKG_Employee_ID__c != null
                LIMIT 5000
            ];
        }
        if (selection == ConsultingDashboardController.SCM_ROSTER_VALUE) {
            return [
                SELECT Id, Name, HPG_Title__c, UKG_Employee_ID__c, Separation_Date__c, Team_Lead__c, Team_Lead__r.Name
                FROM Contact
                WHERE UKG_Employee_ID__c != null AND HPG_Title__c IN :SCM_TITLES
                LIMIT 5000
            ];
        }

        Id leadId;
        try {
            leadId = Id.valueOf(selection);
        } catch (Exception e) {
            throw new AuraHandledException('Unknown team selection.');
        }
        List<User> leads = [SELECT Name FROM User WHERE Id = :leadId LIMIT 1];
        String leadName = leads.isEmpty() ? '' : leads[0].Name;

        // The team lead's own Contact (title = SCM) belongs with their team: they have a
        // bonus goal of their own.
        return [
            SELECT Id, Name, HPG_Title__c, UKG_Employee_ID__c, Separation_Date__c, Team_Lead__c, Team_Lead__r.Name
            FROM Contact
            WHERE UKG_Employee_ID__c != null
            AND (Team_Lead__c = :leadId OR (Name = :leadName AND HPG_Title__c IN :SCM_TITLES))
            LIMIT 5000
        ];
    }

    // Keeps only the rows for the caller's team. Works on the snapshot JSON generically
    // (every list of objects that carries a userName, e.g. pw2Summaries, hw2Summaries,
    // summaries) so it doesn't depend on the exact wrapper shape of each dataset.
    @TestVisible
    private static String filterPayload(String payload, Set<String> allowedContactIds, Set<String> foundIds) {
        if (String.isBlank(payload)) {
            return null;
        }
        Map<String, Object> parsed = (Map<String, Object>) JSON.deserializeUntyped(payload);
        for (String key : new List<String>(parsed.keySet())) {
            Object value = parsed.get(key);
            if (!(value instanceof List<Object>)) {
                continue;
            }
            List<Object> source = (List<Object>) value;
            if (source.isEmpty() || !(source[0] instanceof Map<String, Object>)
                || !((Map<String, Object>) source[0]).containsKey('userName')) {
                continue;
            }
            List<Object> kept = new List<Object>();
            for (Object o : source) {
                Map<String, Object> row = (Map<String, Object>) o;
                String contactId = (String) row.get('contactId');
                if (contactId != null && allowedContactIds.contains(contactId)) {
                    kept.add(o);
                    foundIds.add(contactId);
                }
            }
            parsed.put(key, kept);
        }
        return JSON.serialize(parsed);
    }

    // Company-wide PW2 figures, for "team vs. company". Terminated associates are left out
    // of last week's utilization the same way the dashboards do: not counted once their
    // termination date is before the Monday of the most recent week.
    private static void computeCompanyTotals(String payload, TeamViewData data) {
        if (String.isBlank(payload)) {
            return;
        }
        Map<String, Object> parsed = (Map<String, Object>) JSON.deserializeUntyped(payload);
        List<Object> weeks = (List<Object>) parsed.get('weekEndDates');
        List<Object> pw2 = (List<Object>) parsed.get('pw2Summaries');
        if (weeks == null || weeks.isEmpty() || pw2 == null) {
            return;
        }
        Date mondayOfLastWeek = Date.valueOf((String) weeks[0]).addDays(-5);
        for (Object o : pw2) {
            Map<String, Object> s = (Map<String, Object>) o;
            String term = (String) s.get('terminationDate');
            if (term != null && Date.valueOf(term) < mondayOfLastWeek) {
                continue;
            }
            data.companyPw2Headcount++;
            data.companyPw2LastWeekHours += s.get('w1Hours') == null ? 0 : Decimal.valueOf(String.valueOf(s.get('w1Hours')));
        }
    }

    private static BonusView buildBonus(String period, Map<String, Contact> contactsByEmployeeId, Set<String> foundIds) {
        Date start = UkgBonusService.periodStartFor(Date.today());
        if (period == PERIOD_PREVIOUS) {
            start = start.addYears(-1);
        }
        UkgBonusService.PeriodResult result = UkgBonusService.readPeriod(start);

        BonusView view = new BonusView();
        view.periodStart = result.periodStart;
        view.periodEnd = result.periodEnd;
        view.status = result.status;
        view.refreshedAt = result.refreshedAt;
        view.lastError = result.lastError;

        for (UkgBonusService.BonusEmployee e : result.employees) {
            // Bonus view covers PW2 consultants only (1099 / hourly W-2s are not on it).
            if (e.profile == null || !e.profile.startsWith('Billable Recording Time')) {
                continue;
            }
            Contact c = contactsByEmployeeId.get(e.employeeId);
            if (c == null) {
                continue;
            }
            // Terminated associates are not on the bonus view. Salesforce's Separation Date is
            // the source (the bonus report's own termination column comes back blank); a
            // future-dated separation is someone still working, so they stay.
            if (e.terminationDate != null || (c.Separation_Date__c != null && c.Separation_Date__c <= Date.today())) {
                continue;
            }
            BonusRow row = new BonusRow();
            row.contactId = c.Id;
            row.name = c.Name;
            row.title = c.HPG_Title__c;
            row.teamLeadName = c.Team_Lead__r == null ? null : c.Team_Lead__r.Name;
            row.isScm = isScm(c);
            row.hours = e.hours;
            row.goal = (row.isScm || c.HPG_Title__c == TITLE_CONSULTING_DIRECTOR) ? GOAL_SCM : GOAL_PW2;
            row.terminationDate = e.terminationDate;
            view.rows.add(row);
            foundIds.add(String.valueOf(c.Id));
        }
        return view;
    }

    private static List<Member> buildMembers(Map<String, Contact> contactsById, Set<String> foundIds) {
        Map<Id, Date> lastCommunication = lastCommunicationByContact(contactsById, foundIds);

        List<Member> members = new List<Member>();
        for (String id : foundIds) {
            Contact c = contactsById.get(id);
            if (c == null) {
                continue;
            }
            Member m = new Member();
            m.contactId = c.Id;
            m.name = c.Name;
            m.title = c.HPG_Title__c;
            m.employeeId = c.UKG_Employee_ID__c;
            m.teamLeadName = c.Team_Lead__r == null ? 'Unassigned' : c.Team_Lead__r.Name;
            m.isScm = isScm(c);
            m.commNotTracked = commNotTracked(c);
            m.lastCommunication = lastCommunication.get(c.Id);
            members.add(m);
        }
        return members;
    }

    private static Boolean commNotTracked(Contact c) {
        return isScm(c) || (c.HPG_Title__c != null && LEADERSHIP_TITLES.contains(c.HPG_Title__c));
    }

    private static Boolean isScm(Contact c) {
        return c.HPG_Title__c != null && SCM_TITLES.contains(c.HPG_Title__c);
    }

    // Most recent task logged to each associate by their own Senior Consulting Manager (the
    // Team Lead on their Contact). However it was logged - Associate Communication, Sales Plan,
    // or any other record type - a task owned by the SCM and documented to the associate counts.
    // Senior Consulting Managers themselves are left out: their own manager's contact isn't
    // what this measures.
    private static Map<Id, Date> lastCommunicationByContact(Map<String, Contact> contactsById, Set<String> contactIds) {
        Map<Id, Date> result = new Map<Id, Date>();
        Map<Id, Id> scmByContact = new Map<Id, Id>();
        for (String id : contactIds) {
            Contact c = contactsById.get(id);
            if (c != null && c.Team_Lead__c != null && !commNotTracked(c)) {
                scmByContact.put(c.Id, c.Team_Lead__c);
            }
        }
        if (scmByContact.isEmpty()) {
            return result;
        }
        // Same 13-month window as the Communication tab; a task with no due date counts on the
        // day it was created, as it does there.
        Set<Id> associateIds = scmByContact.keySet();
        Date windowStart = Date.today().addMonths(-13).toStartOfMonth();
        for (Task t : [
            SELECT WhoId, OwnerId, ActivityDate, CreatedDate
            FROM Task
            WHERE WhoId IN :associateIds
            AND OwnerId IN :new Set<Id>(scmByContact.values())
            AND (
                (ActivityDate >= :windowStart AND ActivityDate <= TODAY)
                OR (ActivityDate = null AND CreatedDate >= :windowStart AND CreatedDate <= TODAY)
            )
            LIMIT 20000
        ]) {
            if (scmByContact.get(t.WhoId) != t.OwnerId) {
                continue;
            }
            Date loggedOn = t.ActivityDate != null ? t.ActivityDate : t.CreatedDate.date();
            Date seen = result.get(t.WhoId);
            if (seen == null || loggedOn > seen) {
                result.put(t.WhoId, loggedOn);
            }
        }
        return result;
    }

    // ---------------------------------------------------------------------
    // Refresh
    // ---------------------------------------------------------------------

    @AuraEnabled
    public static RefreshResult requestRefresh() {
        UkgSnapshotController.RefreshResult weekly = UkgSnapshotController.requestRefresh();
        Boolean bonusStarted = UkgBonusService.requestRefresh();

        if (weekly.started) {
            return new RefreshResult(true, weekly.message);
        }
        if (bonusStarted) {
            return new RefreshResult(true, 'Bonus hours refresh started - this takes a minute or two.');
        }
        return new RefreshResult(false, weekly.message);
    }
}
