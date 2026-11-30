import { LightningElement } from 'lwc';
import getTeamContext from '@salesforce/apex/UkgTeamViewController.getTeamContext';
import getTeamView from '@salesforce/apex/UkgTeamViewController.getTeamView';
import requestRefresh from '@salesforce/apex/UkgTeamViewController.requestRefresh';

const POLL_INTERVAL_MS = 10000;
const MAX_POLLS = 24;
const ALL_TEAMS = 'ALL';
const SCM_ROSTER = 'SCM';
const UNASSIGNED = 'Unassigned';

/**
 * ukgTeamView.js
 * A team's last 5 weeks (billable + bench), who needs attention, and discretionary bonus
 * hours. Reads stored snapshots only - no UKG calls. Apex scopes every request to the
 * caller's team (directors / SVP can pick any team); this component does the aggregation
 * and business math, same split as the Hours dashboards. The utilization / capacity math is
 * the same as ukgHoursDashboard (billable only, holiday-aware weekly capacity).
 */
export default class UkgTeamView extends LightningElement {
    isLoading = true;
    error;
    isDirector = false;
    teamOptions = [];
    selection;
    period = 'CURRENT';
    activeTab = 'weeks';

    data;
    weekEndDates = [];
    pw2Summaries = [];
    hw2Summaries = [];
    benchSummaries = [];

    isRefreshing = false;
    refreshMessage;
    _pollTimer = null;
    _polls = 0;

    connectedCallback() {
        this.init();
    }

    disconnectedCallback() {
        this.stopPolling();
    }

    async init() {
        try {
            const ctx = await getTeamContext();
            this.isDirector = ctx.isDirector;
            this.teamOptions = ctx.options;
            this.selection = ctx.defaultSelection;
            await this.loadData(true);
        } catch (e) {
            this.error = this.errorText(e);
            this.isLoading = false;
        }
    }

    // Background polls pass no flag so the page doesn't flash a spinner.
    async loadData(showSpinner = false) {
        this.isLoading = showSpinner;
        try {
            const d = await getTeamView({ selection: this.selection, period: this.period });
            this.applyData(d);
            this.error = undefined;
            return d;
        } catch (e) {
            this.error = this.errorText(e);
            return null;
        } finally {
            this.isLoading = false;
        }
    }

    applyData(d) {
        this.data = d;
        const billable = d.billableJson ? JSON.parse(d.billableJson) : {};
        const bench = d.benchJson ? JSON.parse(d.benchJson) : {};
        this.weekEndDates = billable.weekEndDates || bench.weekEndDates || [];
        this.pw2Summaries = billable.pw2Summaries || [];
        this.hw2Summaries = billable.hw2Summaries || [];
        this.benchSummaries = bench.summaries || [];
    }

    errorText(e) {
        return (e && e.body && e.body.message) || (e && e.message) || 'Unknown error';
    }

    // --- Header / controls ---

    handleTeamChange(event) {
        this.selection = event.detail.value;
        this.loadData(true);
    }

    // Remember the tab so switching teams (which re-renders the page) doesn't jump back to the first one.
    handleTabActive(event) {
        this.activeTab = event.target.value;
    }

    handlePeriodChange(event) {
        this.period = event.target.dataset.period;
        this.loadData();
    }

    get currentPeriodVariant() {
        return this.period === 'CURRENT' ? 'brand' : 'neutral';
    }

    get previousPeriodVariant() {
        return this.period === 'PREVIOUS' ? 'brand' : 'neutral';
    }

    get dataAsOfLabel() {
        if (!this.data || !this.data.dataAsOf) return null;
        return new Date(this.data.dataAsOf).toLocaleString(undefined, {
            month: 'short',
            day: 'numeric',
            hour: 'numeric',
            minute: '2-digit'
        });
    }

    get failedDatasetsMessage() {
        const failed = (this.data && this.data.failedDatasets) || [];
        return failed.length
            ? `The last refresh of ${failed.join(' and ')} failed - showing the last good data.`
            : null;
    }

    get hasWeeklyData() {
        return this.weekEndDates.length > 0;
    }

    get showView() {
        return !this.isLoading && !this.error && this.data;
    }

    get isAllTeams() {
        return this.selection === ALL_TEAMS;
    }

    // --- Refresh ---

    async handleRefresh() {
        this.refreshMessage = undefined;
        try {
            const result = await requestRefresh();
            this.refreshMessage = result.message;
            if (result.started) {
                this.isRefreshing = true;
                this.startPolling();
            }
        } catch (e) {
            this.refreshMessage = this.errorText(e);
        }
    }

    startPolling() {
        this.stopPolling();
        this._polls = 0;
        this._pollTimer = setInterval(async () => {
            this._polls += 1;
            const d = await this.loadData();
            if ((d && !d.refreshInFlight) || this._polls >= MAX_POLLS) {
                this.stopPolling();
                this.isRefreshing = false;
                this.refreshMessage = undefined;
            }
        }, POLL_INTERVAL_MS);
    }

    stopPolling() {
        if (this._pollTimer) {
            clearInterval(this._pollTimer);
            this._pollTimer = null;
        }
    }

    // --- Holiday-aware weekly capacity (same rules as ukgHoursDashboard) ---

    mondayForWeekEnd(weekEndDateStr) {
        const [y, m, d] = weekEndDateStr.split('-').map((p) => parseInt(p, 10));
        const saturday = new Date(y, m - 1, d);
        const monday = new Date(saturday);
        monday.setDate(saturday.getDate() - 5);
        return monday;
    }

    nthWeekdayOfMonth(year, monthIndex, weekday, n) {
        const first = new Date(year, monthIndex, 1);
        const offset = (weekday - first.getDay() + 7) % 7;
        return new Date(year, monthIndex, 1 + offset + (n - 1) * 7);
    }

    lastWeekdayOfMonth(year, monthIndex, weekday) {
        const lastDay = new Date(year, monthIndex + 1, 0);
        lastDay.setDate(lastDay.getDate() - ((lastDay.getDay() - weekday + 7) % 7));
        return lastDay;
    }

    // Saturday holidays are observed the preceding Friday, Sunday the following Monday;
    // New Year's Day always shifts to the following Monday.
    observedHolidayDate(date, isNewYearsDay) {
        const dayOfWeek = date.getDay();
        if (dayOfWeek === 6) {
            const observed = new Date(date);
            observed.setDate(date.getDate() + (isNewYearsDay ? 2 : -1));
            return observed;
        }
        if (dayOfWeek === 0) {
            const observed = new Date(date);
            observed.setDate(date.getDate() + 1);
            return observed;
        }
        return date;
    }

    getMajorHolidays(year) {
        return [
            this.observedHolidayDate(new Date(year, 0, 1), true),
            this.lastWeekdayOfMonth(year, 4, 1),
            this.observedHolidayDate(new Date(year, 6, 4), false),
            this.nthWeekdayOfMonth(year, 8, 1, 1),
            this.nthWeekdayOfMonth(year, 10, 4, 4),
            this.observedHolidayDate(new Date(year, 11, 25), false)
        ];
    }

    capacityHoursForWeekEnd(weekEndDateStr) {
        const monday = this.mondayForWeekEnd(weekEndDateStr);
        const weekdays = [0, 1, 2, 3, 4].map((offset) => {
            const d = new Date(monday);
            d.setDate(monday.getDate() + offset);
            return d;
        });
        const holidays = [monday.getFullYear() - 1, monday.getFullYear(), monday.getFullYear() + 1].flatMap((y) =>
            this.getMajorHolidays(y)
        );
        const isHoliday = (d) =>
            holidays.some(
                (h) => h.getFullYear() === d.getFullYear() && h.getMonth() === d.getMonth() && h.getDate() === d.getDate()
            );
        return weekdays.filter((d) => !isHoliday(d)).length * 8;
    }

    get weekCapacities() {
        return this.weekEndDates.map((w) => this.capacityHoursForWeekEnd(w));
    }

    // Terminated associates stay in the tables but drop out of last week's utilization once
    // their termination date is before the Monday of the most recent week.
    isActiveForLastWeek(summary) {
        if (!summary.terminationDate || !this.weekEndDates.length) return true;
        const [y, m, d] = summary.terminationDate.split('-').map((p) => parseInt(p, 10));
        return new Date(y, m - 1, d) >= this.mondayForWeekEnd(this.weekEndDates[0]);
    }

    // --- Formatting ---

    fmt1(n) {
        return Number(n || 0).toFixed(1);
    }

    fmtPct(n) {
        return n === null || n === undefined || Number.isNaN(n) ? 'N/A' : `${n.toFixed(0)}%`;
    }

    fmtMonthDay(isoDate) {
        const [, m, d] = isoDate.split('-').map((p) => parseInt(p, 10));
        return `${m}/${d}`;
    }

    fmtLongDate(isoDate) {
        const [y, m, d] = String(isoDate).split('-').map((p) => parseInt(p, 10));
        return new Date(y, m - 1, d).toLocaleDateString(undefined, { month: 'short', day: 'numeric', year: 'numeric' });
    }

    get weekHeaders() {
        return this.weekEndDates.map((w, i) => ({
            key: w,
            label: i === 0 ? `Last wk (${this.fmtMonthDay(w)})` : `Wk ending ${this.fmtMonthDay(w)}`
        }));
    }

    // --- Team table (PW2 + HW2/1099, last 5 weeks) ---

    get memberByContact() {
        const map = new Map();
        ((this.data && this.data.members) || []).forEach((m) => map.set(m.contactId, m));
        return map;
    }

    get benchByContact() {
        const map = new Map();
        this.benchSummaries.forEach((b) => map.set(b.contactId, b));
        return map;
    }

    daysSince(isoDate) {
        if (!isoDate) return null;
        const [y, m, d] = isoDate.split('-').map((p) => parseInt(p, 10));
        const then = new Date(y, m - 1, d);
        const today = new Date();
        today.setHours(0, 0, 0, 0);
        return Math.max(0, Math.round((today - then) / 86400000));
    }

    buildRow(summary, type) {
        const hours = [1, 2, 3, 4, 5].map((n) => Number(summary[`w${n}Hours`] || 0));
        const timeOff = [1, 2, 3, 4, 5].map((n) => Number(summary[`w${n}_aplHours`] || 0));
        const caps = this.weekCapacities;
        const member = this.memberByContact.get(summary.contactId) || {};
        const bench = this.benchByContact.get(summary.contactId);
        const benchHours = bench ? [1, 2, 3, 4, 5].map((n) => Number(bench[`w${n}Hours`] || 0)) : [0, 0, 0, 0, 0];
        const active = this.isActiveForLastWeek(summary);

        // Weeks in a row (counting back from last week) where billable + time off
        // fell short of that week's capacity.
        let streak = 0;
        for (let i = 0; i < 5; i++) {
            if (caps[i] && hours[i] + timeOff[i] < caps[i] - 0.001) streak += 1;
            else break;
        }

        return {
            key: summary.contactId || summary.userName,
            contactId: summary.contactId,
            // Contact name (the preferred name) rather than the UKG report's name
            name: member.name || summary.userName,
            type,
            isPw2: type === 'PW2',
            teamLeadName: member.teamLeadName || UNASSIGNED,
            isScm: !!member.isScm,
            commNotTracked: !!member.commNotTracked,
            terminated: !!summary.terminationDate,
            active,
            hours,
            hoursCells: hours.map((h, i) => ({ key: i, value: this.fmt1(h) })),
            total: this.fmt1(summary.total5WeekHours),
            lastWeekHours: hours[0],
            lastWeekUtil: caps[0] ? (hours[0] / caps[0]) * 100 : null,
            lastWeekUtilDisplay: type === 'PW2' && caps[0] ? this.fmtPct((hours[0] / caps[0]) * 100) : '',
            lastWeekTimeOff: timeOff[0],
            timeOffDisplay: timeOff[0] > 0 ? this.fmt1(timeOff[0]) : '',
            benchLastWeek: benchHours[0],
            bench5: this.fmt1(benchHours.reduce((a, b) => a + b, 0)),
            onCall15: Number(summary.total15hSegments || 0),
            onCall24: Number(summary.total24hSegments || 0),
            onCallDisplay: `${Number(summary.total15hSegments || 0)} / ${Number(summary.total24hSegments || 0)}`,
            streak,
            daysSinceComm: this.daysSince(member.lastCommunication),
            // SCMs and leadership aren't measured on this
            lastCommDisplay: member.commNotTracked ? '-' : this.lastCommDisplay(member.lastCommunication),
            rowClass: !active ? 'slds-text-color_weak' : ''
        };
    }

    lastCommDisplay(isoDate) {
        const days = this.daysSince(isoDate);
        if (days === null) return 'None logged';
        if (days === 0) return 'Today';
        return `${days} day${days === 1 ? '' : 's'} ago`;
    }

    get teamRows() {
        const rows = [
            ...this.pw2Summaries.map((s) => this.buildRow(s, 'PW2')),
            ...this.hw2Summaries.map((s) => this.buildRow(s, 'HW2/1099'))
        ];
        return rows.sort((a, b) => a.name.localeCompare(b.name));
    }

    get hasTeamRows() {
        return this.teamRows.length > 0;
    }

    get teamHeadcountLabel() {
        const rows = this.teamRows;
        const pw2 = rows.filter((r) => r.isPw2).length;
        return `${rows.length} associates (${pw2} PW2, ${rows.length - pw2} HW2/1099)`;
    }

    // --- Summary cards ---

    get pw2Rows() {
        return this.teamRows.filter((r) => r.isPw2);
    }

    get utilizationCard() {
        const caps = this.weekCapacities;
        const active = this.pw2Rows.filter((r) => r.active);
        const denom = active.length * (caps[0] || 0);
        const teamUtil = denom ? (active.reduce((a, r) => a + r.hours[0], 0) / denom) * 100 : null;

        const d = this.data || {};
        const companyDenom = (d.companyPw2Headcount || 0) * (caps[0] || 0);
        const companyUtil = companyDenom ? ((d.companyPw2LastWeekHours || 0) / companyDenom) * 100 : null;

        let versus = '';
        if (teamUtil !== null && companyUtil !== null) {
            const diff = teamUtil - companyUtil;
            versus = `${diff >= 0 ? '+' : ''}${diff.toFixed(1)} pts vs company`;
        }

        const all = this.pw2Rows;
        const trend = this.weekEndDates.map((w, i) => {
            const dn = all.length * (caps[i] || 0);
            const value = dn ? (all.reduce((a, r) => a + r.hours[i], 0) / dn) * 100 : null;
            return { key: w, label: this.fmtMonthDay(w), value: this.fmtPct(value) };
        });

        return {
            team: this.fmtPct(teamUtil),
            company: this.fmtPct(companyUtil),
            versus,
            versusClass: versus.startsWith('+') ? 'slds-text-color_success' : 'slds-text-color_error',
            hasVersus: !!versus,
            headcount: active.length,
            trend
        };
    }

    // PW2 associates who fell short of capacity (billable + time off) two or more weeks
    // running, or logged bench time last week. Time off counts toward capacity, so someone
    // on approved leave isn't flagged.
    get attentionRows() {
        return this.pw2Rows
            .filter((r) => r.active)
            .map((r) => {
                const reasons = [];
                if (r.streak >= 2) {
                    reasons.push(`Under capacity ${r.streak} weeks running (last week ${this.fmtPct(r.lastWeekUtil)})`);
                }
                if (r.benchLastWeek > 0) {
                    reasons.push(`${this.fmt1(r.benchLastWeek)} bench hrs last week`);
                }
                return { ...r, reasons, reasonText: reasons.join('; ') };
            })
            .filter((r) => r.reasons.length)
            .sort((a, b) => b.streak - a.streak || a.name.localeCompare(b.name));
    }

    get hasAttention() {
        return this.attentionRows.length > 0;
    }

    get onCallRows() {
        return this.teamRows
            .filter((r) => r.onCall15 > 0 || r.onCall24 > 0)
            .sort((a, b) => b.onCall15 + b.onCall24 - (a.onCall15 + a.onCall24) || a.name.localeCompare(b.name));
    }

    get hasOnCall() {
        return this.onCallRows.length > 0;
    }

    get onCallTotals() {
        const rows = this.onCallRows;
        return `${rows.reduce((a, r) => a + r.onCall15, 0)} x 15-hr, ${rows.reduce((a, r) => a + r.onCall24, 0)} x 24-hr`;
    }

    // Longest since a communication was logged, oldest first. People with none logged in the
    // last 13 months come first. PW2 associates only - HW2 / 1099 are not part of this.
    get communicationRows() {
        return this.teamRows
            .filter((r) => r.active && r.contactId && r.isPw2 && !r.commNotTracked)
            .sort((a, b) => {
                const da = a.daysSinceComm === null ? Number.MAX_SAFE_INTEGER : a.daysSinceComm;
                const db = b.daysSinceComm === null ? Number.MAX_SAFE_INTEGER : b.daysSinceComm;
                return db - da || a.name.localeCompare(b.name);
            })
            .slice(0, 5);
    }

    // --- Bench by week (small table) ---

    get benchRows() {
        return this.benchSummaries
            .map((b) => ({
                key: b.contactId || b.userName,
                name: (this.memberByContact.get(b.contactId) || {}).name || b.userName,
                cells: [1, 2, 3, 4, 5].map((n) => ({ key: n, value: this.fmt1(b[`w${n}Hours`]) })),
                total: this.fmt1(b.total5WeekHours),
                totalNumber: Number(b.total5WeekHours || 0)
            }))
            .filter((r) => r.totalNumber > 0)
            .sort((a, b) => b.totalNumber - a.totalNumber);
    }

    get hasBenchRows() {
        return this.benchRows.length > 0;
    }

    // --- All-teams rollup (directors) ---

    // The team leads on the picker (Team Lead / Support Center Manager roles). The roll-up
    // lists these teams only, so directors and unassigned people don't get a row of their own.
    get teamLeadNames() {
        return new Set(
            (this.teamOptions || [])
                .filter((o) => o.value !== ALL_TEAMS && o.value !== SCM_ROSTER)
                .map((o) => o.label)
        );
    }

    get rollupRows() {
        const teams = new Map();
        const ensure = (name) => {
            if (!teams.has(name)) {
                teams.set(name, { name, pw2: [], other: 0, bench5: 0, bonusHours: 0, bonusGoal: 0 });
            }
            return teams.get(name);
        };
        // A Senior Consulting Manager counts in their own team, not under whoever manages them.
        this.teamRows.forEach((r) => {
            const t = ensure(r.isScm ? r.name : r.teamLeadName);
            if (r.isPw2) t.pw2.push(r);
            else t.other += 1;
            t.bench5 += Number(r.bench5);
        });
        const bonus = (this.data && this.data.bonus && this.data.bonus.rows) || [];
        bonus.forEach((b) => {
            const t = ensure(b.isScm ? b.name : b.teamLeadName || UNASSIGNED);
            t.bonusHours += Number(b.hours || 0);
            t.bonusGoal += Number(b.goal || 0);
        });

        const cap = this.weekCapacities[0] || 0;
        const leads = this.teamLeadNames;
        return Array.from(teams.values())
            .filter((t) => !leads.size || leads.has(t.name))
            .map((t) => {
                const active = t.pw2.filter((r) => r.active);
                const util = active.length && cap ? (active.reduce((a, r) => a + r.hours[0], 0) / (active.length * cap)) * 100 : null;
                return {
                    key: t.name,
                    name: t.name,
                    headcount: t.pw2.length + t.other,
                    utilization: this.fmtPct(util),
                    total5: this.fmt1(t.pw2.reduce((a, r) => a + Number(r.total), 0)),
                    bench5: this.fmt1(t.bench5),
                    bonusHours: this.fmt1(t.bonusHours),
                    bonusPct: t.bonusGoal ? this.fmtPct((t.bonusHours / t.bonusGoal) * 100) : 'N/A'
                };
            })
            .sort((a, b) => a.name.localeCompare(b.name));
    }

    // --- Bonus ---

    get bonus() {
        return (this.data && this.data.bonus) || null;
    }

    get bonusPeriodLabel() {
        const b = this.bonus;
        return b && b.periodStart ? `${this.fmtLongDate(b.periodStart)} - ${this.fmtLongDate(b.periodEnd)}` : '';
    }

    get bonusRefreshedLabel() {
        const b = this.bonus;
        if (!b || !b.refreshedAt) return null;
        return new Date(b.refreshedAt).toLocaleString(undefined, { month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit' });
    }

    get bonusMissing() {
        return !!this.bonus && this.bonus.status === 'MISSING';
    }

    get bonusFailed() {
        return !!this.bonus && this.bonus.status === 'ERROR';
    }

    get bonusRows() {
        const rows = (this.bonus && this.bonus.rows) || [];
        return rows
            .map((r) => {
                const pct = r.goal ? (r.hours / r.goal) * 100 : 0;
                return {
                    key: r.contactId,
                    name: r.name,
                    title: r.title || '',
                    teamLeadName: r.teamLeadName || UNASSIGNED,
                    hours: this.fmt1(r.hours),
                    hoursNumber: Number(r.hours || 0),
                    goal: this.fmt1(r.goal),
                    goalNumber: Number(r.goal || 0),
                    pctDisplay: this.fmtPct(pct),
                    barStyle: `width: ${Math.min(100, pct).toFixed(0)}%`,
                    barClass: pct >= 100 ? 'bonus-bar bonus-bar_met' : 'bonus-bar'
                };
            })
            .sort((a, b) => b.hoursNumber - a.hoursNumber || a.name.localeCompare(b.name));
    }

    get hasBonusRows() {
        return this.bonusRows.length > 0;
    }

    get bonusTotals() {
        const rows = this.bonusRows;
        const hours = rows.reduce((a, r) => a + r.hoursNumber, 0);
        const goal = rows.reduce((a, r) => a + r.goalNumber, 0);
        return {
            count: rows.length,
            hours: this.fmt1(hours),
            goal: this.fmt1(goal),
            pct: goal ? this.fmtPct((hours / goal) * 100) : 'N/A'
        };
    }
}
