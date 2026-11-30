/**
 * UkgBonusService
 * * Discretionary bonus hours per associate for the 12/1 - 11/30 bonus period, from the
 * UKG saved report 125209627 ("Total Work Hours" per employee per activity code). The
 * report is the definition of bonus hours (billable + code 217); this class sums it per
 * employee and stores the result as one snapshot per period so the Team view never
 * calls UKG itself.
 *
 * The period is named by the 12/1 it starts on: BONUS_2025-12 covers 12/1/2025 -
 * 11/30/2026. Reuses UKG_Snapshot__c via UkgSnapshotService for storage.
 */
public without sharing class UkgBonusService {

    public static final String REPORT_ID = '125209627';
    public static final String DATASET_PREFIX = 'BONUS_';
    public static final Integer REFRESH_COOLDOWN_MINUTES = 15;
    // After the period rolls over, keep re-pulling the one that just ended so late
    // timesheet corrections for it still land.
    @TestVisible private static final Integer PREVIOUS_PERIOD_REFRESH_DAYS = 14;

    // Time off and on-call unit codes are never bonus hours. The report already leaves
    // them out; this keeps them out if it is ever widened.
    private static final List<String> EXCLUDED_CODE_PREFIXES = new List<String>{ '177-', '404', '405', '406' };

    public class BonusEmployee {
        public String employeeId;
        public String name;
        public String profile;
        public String terminationDate; // ISO yyyy-MM-dd, null for active associates
        public Decimal hours;
        public String managerName;
    }

    public class PeriodResult {
        public Date periodStart;
        public Date periodEnd;
        public String status;
        public Datetime refreshedAt;
        public String lastError;
        public List<BonusEmployee> employees = new List<BonusEmployee>();
    }

    public class BonusException extends Exception {}

    // ---------------------------------------------------------------------
    // Period math
    // ---------------------------------------------------------------------

    // The bonus period in progress on the given date: 12/1 of this year if we are
    // already in December, otherwise 12/1 of last year.
    public static Date periodStartFor(Date ref) {
        return ref.month() == 12 ? Date.newInstance(ref.year(), 12, 1) : Date.newInstance(ref.year() - 1, 12, 1);
    }

    public static Date periodEndFor(Date periodStart) {
        return periodStart.addYears(1).addDays(-1);
    }

    public static String datasetKey(Date periodStart) {
        return DATASET_PREFIX + periodStart.year() + '-12';
    }

    // ---------------------------------------------------------------------
    // Fetch + parse (one UKG login and one report call)
    // ---------------------------------------------------------------------

    public static String fetchPayload(Date periodStart) {
        List<UKG_Integration_Settings__mdt> settingsList = [
            SELECT Api_Key__c, Login_Username__c, Login_Password__c, Company_Short_Name__c
            FROM UKG_Integration_Settings__mdt
            WHERE DeveloperName = 'ukgLogin'
            LIMIT 1
        ];
        if (settingsList.isEmpty()) {
            throw new BonusException('UKG Integration Settings CMDT record "ukgLogin" not found.');
        }
        UKG_Integration_Settings__mdt settings = settingsList[0];

        String token = login(settings);
        String csv = runReport(token, settings.Company_Short_Name__c, periodStart, periodEndFor(periodStart));
        List<BonusEmployee> employees = parseReport(csv);

        return JSON.serialize(new Map<String, Object>{
            'periodStart' => String.valueOf(periodStart),
            'periodEnd' => String.valueOf(periodEndFor(periodStart)),
            'employees' => employees
        }, true);
    }

    private static String login(UKG_Integration_Settings__mdt settings) {
        HttpRequest request = new HttpRequest();
        request.setEndpoint('callout:UKG_BASE_API/ta/rest/v1/login');
        request.setMethod('POST');
        request.setHeader('Content-Type', 'application/json');
        request.setHeader('Accept', 'application/json');
        request.setHeader('api-key', settings.Api_Key__c);
        request.setBody(JSON.serialize(new Map<String, Object>{
            'credentials' => new Map<String, String>{
                'username' => settings.Login_Username__c,
                'password' => settings.Login_Password__c,
                'company' => settings.Company_Short_Name__c
            }
        }));
        request.setTimeout(60000);

        HttpResponse response = new Http().send(request);
        if (response.getStatusCode() != 200) {
            throw new BonusException('UKG login failed with status ' + response.getStatusCode());
        }
        Map<String, Object> body = (Map<String, Object>) JSON.deserializeUntyped(response.getBody());
        String token = (String) body.get('token');
        if (String.isBlank(token)) {
            throw new BonusException('UKG login response had no token.');
        }
        return token;
    }

    private static String runReport(String token, String companyShortName, Date fromDate, Date toDate) {
        HttpRequest request = new HttpRequest();
        request.setEndpoint('callout:UKG_BASE_API/ta/rest/v1/report/saved/' + REPORT_ID + '/');
        request.setMethod('POST');
        request.setHeader('Content-Type', 'application/json');
        request.setHeader('Accept', 'text/csv');
        request.setHeader('Authorization', 'Bearer ' + token);
        request.setBody(JSON.serialize(new Map<String, Object>{
            'company' => new Map<String, String>{ 'short_name' => companyShortName },
            'selectors' => new List<Object>{
                new Map<String, Object>{
                    'type' => 'Date',
                    'name' => 'EntryDate',
                    'parameters' => new Map<String, String>{
                        'RangeType' => '2',
                        'FromDate' => String.valueOf(fromDate),
                        'ToDate' => String.valueOf(toDate)
                    }
                }
            }
        }));
        request.setTimeout(120000);

        HttpResponse response = new Http().send(request);
        if (response.getStatusCode() != 200) {
            throw new BonusException('UKG bonus report failed with status ' + response.getStatusCode() + ': ' + response.getBody().left(200));
        }
        return response.getBody();
    }

    // Columns are found by header name so the report can be reordered without breaking
    // this. One row per employee per activity code; hours are summed per employee.
    @TestVisible
    private static List<BonusEmployee> parseReport(String csv) {
        List<String> lines = splitLines(csv);
        if (lines.isEmpty()) {
            return new List<BonusEmployee>();
        }

        Map<String, Integer> col = new Map<String, Integer>();
        List<String> header = splitCsvLine(lines[0]);
        for (Integer i = 0; i < header.size(); i++) {
            col.put(header[i].trim().toLowerCase(), i);
        }
        for (String required : new List<String>{ 'employee id', 'total work hours' }) {
            if (!col.containsKey(required)) {
                throw new BonusException('Bonus report is missing the "' + required + '" column.');
            }
        }

        Map<String, BonusEmployee> byEmployee = new Map<String, BonusEmployee>();
        for (Integer i = 1; i < lines.size(); i++) {
            if (String.isBlank(lines[i])) {
                continue;
            }
            List<String> v = splitCsvLine(lines[i]);
            String employeeId = cell(v, col, 'employee id');
            if (String.isBlank(employeeId)) {
                continue;
            }
            String code = cell(v, col, 'activity codes');
            if (isExcludedCode(code)) {
                continue;
            }

            BonusEmployee e = byEmployee.get(employeeId);
            if (e == null) {
                e = new BonusEmployee();
                e.employeeId = employeeId;
                e.name = cell(v, col, 'employee name');
                e.profile = cell(v, col, 'timesheet profile');
                e.terminationDate = parseIsoDate(cell(v, col, 'date terminated'));
                e.managerName = cell(v, col, 'direct manager / tl / scm name');
                e.hours = 0;
                byEmployee.put(employeeId, e);
            }
            e.hours += parseDecimal(cell(v, col, 'total work hours'));
        }
        return byEmployee.values();
    }

    private static Boolean isExcludedCode(String code) {
        if (String.isBlank(code)) {
            return false;
        }
        for (String prefix : EXCLUDED_CODE_PREFIXES) {
            if (code.startsWith(prefix)) {
                return true;
            }
        }
        return false;
    }

    private static String cell(List<String> values, Map<String, Integer> col, String name) {
        Integer idx = col.get(name);
        return (idx != null && idx < values.size()) ? values[idx].trim() : '';
    }

    private static Decimal parseDecimal(String raw) {
        if (String.isBlank(raw) || raw == '-') {
            return 0;
        }
        try {
            return Decimal.valueOf(raw.replace(',', ''));
        } catch (Exception e) {
            return 0;
        }
    }

    // UKG dates arrive as MM/dd/yyyy; the snapshot stores ISO so the LWC can parse them
    // the same way it does the billable report's termination dates.
    private static String parseIsoDate(String raw) {
        if (String.isBlank(raw) || raw == '-') {
            return null;
        }
        try {
            if (raw.contains('/')) {
                List<String> p = raw.split('/');
                return String.valueOf(Date.newInstance(Integer.valueOf(p[2]), Integer.valueOf(p[0]), Integer.valueOf(p[1])));
            }
            return String.valueOf(Date.valueOf(raw));
        } catch (Exception e) {
            return null;
        }
    }

    private static List<String> splitLines(String data) {
        List<String> lines = new List<String>();
        Integer start = 0;
        Integer idx = data.indexOf('\n');
        while (idx != -1) {
            lines.add(data.substring(start, idx));
            start = idx + 1;
            idx = data.indexOf('\n', start);
        }
        if (start < data.length()) {
            lines.add(data.substring(start));
        }
        return lines;
    }

    // Quote-aware: a comma inside "..." does not split the cell.
    @TestVisible
    private static List<String> splitCsvLine(String line) {
        List<String> cells = new List<String>();
        String current = '';
        Boolean inQuotes = false;
        for (Integer i = 0; i < line.length(); i++) {
            String c = line.substring(i, i + 1);
            if (c == '"') {
                if (inQuotes && i + 1 < line.length() && line.substring(i + 1, i + 2) == '"') {
                    current += '"';
                    i++;
                } else {
                    inQuotes = !inQuotes;
                }
            } else if (c == ',' && !inQuotes) {
                cells.add(current);
                current = '';
            } else if (c != '\r') {
                current += c;
            }
        }
        cells.add(current);
        return cells;
    }

    // ---------------------------------------------------------------------
    // Read
    // ---------------------------------------------------------------------

    public static PeriodResult readPeriod(Date periodStart) {
        PeriodResult result = new PeriodResult();
        result.periodStart = periodStart;
        result.periodEnd = periodEndFor(periodStart);
        result.status = UkgSnapshotService.STATUS_MISSING;

        String payload = '';
        Boolean found = false;
        for (UKG_Snapshot__c chunk : [
            SELECT Chunk_Index__c, Status__c, Refreshed_At__c, Last_Error__c, Payload__c
            FROM UKG_Snapshot__c
            WHERE Dataset__c = :datasetKey(periodStart)
            ORDER BY Chunk_Index__c
        ]) {
            if (chunk.Chunk_Index__c == 0) {
                found = true;
                result.status = chunk.Status__c;
                result.refreshedAt = chunk.Refreshed_At__c;
                result.lastError = chunk.Last_Error__c;
            }
            payload += chunk.Payload__c == null ? '' : chunk.Payload__c;
        }

        if (found && String.isNotBlank(payload)) {
            Map<String, Object> parsed = (Map<String, Object>) JSON.deserializeUntyped(payload);
            List<Object> raw = (List<Object>) parsed.get('employees');
            if (raw != null) {
                for (Object o : raw) {
                    Map<String, Object> m = (Map<String, Object>) o;
                    BonusEmployee e = new BonusEmployee();
                    e.employeeId = (String) m.get('employeeId');
                    e.name = (String) m.get('name');
                    e.profile = (String) m.get('profile');
                    e.terminationDate = (String) m.get('terminationDate');
                    e.managerName = (String) m.get('managerName');
                    e.hours = m.get('hours') == null ? 0 : Decimal.valueOf(String.valueOf(m.get('hours')));
                    result.employees.add(e);
                }
            }
        }
        return result;
    }

    // ---------------------------------------------------------------------
    // Refresh
    // ---------------------------------------------------------------------

    // The current period always; the previous one only until it has a stored snapshot,
    // and for a couple of weeks after rollover so its final numbers settle.
    public static List<Date> periodsToRefresh(Date today) {
        Date current = periodStartFor(today);
        Date previous = current.addYears(-1);
        List<Date> periods = new List<Date>{ current };

        Boolean previousStored = [
            SELECT COUNT() FROM UKG_Snapshot__c
            WHERE Dataset__c = :datasetKey(previous) AND Chunk_Index__c = 0 AND Status__c = :UkgSnapshotService.STATUS_SUCCESS
        ] > 0;
        if (!previousStored || today <= current.addDays(PREVIOUS_PERIOD_REFRESH_DAYS)) {
            periods.add(previous);
        }
        return periods;
    }

    public static Boolean isRefreshInFlight() {
        return [
            SELECT COUNT() FROM AsyncApexJob
            WHERE ApexClass.Name = 'UkgBonusRefreshJob'
            AND Status IN ('Holding', 'Queued', 'Preparing', 'Processing')
        ] > 0;
    }

    public static Datetime lastAttemptAt() {
        List<AggregateResult> rows = [
            SELECT MAX(Last_Attempt_At__c) latest FROM UKG_Snapshot__c
            WHERE Dataset__c LIKE :(DATASET_PREFIX + '%')
        ];
        return rows.isEmpty() ? null : (Datetime) rows[0].get('latest');
    }

    public static Id enqueueRefresh() {
        List<String> periods = new List<String>();
        for (Date d : periodsToRefresh(Date.today())) {
            periods.add(String.valueOf(d));
        }
        return System.enqueueJob(new UkgBonusRefreshJob(periods));
    }

    // Manual refresh: skipped if one is already running or one ran in the last
    // REFRESH_COOLDOWN_MINUTES. Returns true when a refresh was started.
    public static Boolean requestRefresh() {
        if (isRefreshInFlight()) {
            return false;
        }
        Datetime last = lastAttemptAt();
        if (last != null && last > Datetime.now().addMinutes(-REFRESH_COOLDOWN_MINUTES)) {
            return false;
        }
        enqueueRefresh();
        return true;
    }
}
